//
//  Sparkle.swift
//  PlayCover
//
//  Created by Andrew Glaze on 7/17/22.
//  Copied from https://sparkle-project.org/documentation/programmatic-setup/
//

import AppKit
import Observation
import PlayCoverCore
import Sparkle
import SwiftUI

enum GitHubUpdatePresentationTarget: Equatable, Sendable {
    case mainWindow
    case settingsWindow
}

nonisolated final class MacOverSparkleUpdaterDelegate: NSObject, SPUUpdaterDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var allowedChannelsStorage: Set<String>

    init(channel: MacOverReleaseChannel) {
        self.allowedChannelsStorage = channel.sparkleAllowedChannels
        super.init()
    }

    var currentAllowedChannels: Set<String> {
        lock.withLock { allowedChannelsStorage }
    }

    func updateChannel(_ channel: MacOverReleaseChannel) {
        lock.withLock {
            allowedChannelsStorage = channel.sparkleAllowedChannels
        }
    }

    func allowedChannels(for updater: SPUUpdater) -> Set<String> {
        _ = updater
        return currentAllowedChannels
    }
}

// Manages Sparkle updates (when EdDSA-configured) or GitHub Releases update checks for ad-hoc builds.
@MainActor
@Observable
final class UpdaterViewModel {
    private static let autoCheckGitHubKey = "autoCheckGitHubUpdates"
    private static let skippedGitHubTagKey = "skippedGitHubReleaseTag"
    private static let releaseChannelKey = "macover.updates.releaseChannel"
    private static let lastAutoResignStampKey = "macover.localSigning.lastAutoResignStamp"

    @ObservationIgnored private let updaterController: SPUStandardUpdaterController
    @ObservationIgnored private let sparkleDelegate: MacOverSparkleUpdaterDelegate
    @ObservationIgnored private let userDefaults: UserDefaults
    @ObservationIgnored private var canCheckForUpdatesObservation: NSKeyValueObservation?
    @ObservationIgnored private var automaticallyChecksObservation: NSKeyValueObservation?
    @ObservationIgnored private var automaticallyCheckStorage = false
    @ObservationIgnored private var currentCheckTask: Task<Void, Never>?

    let isUpdateVerificationConfigured: Bool
    let currentAppVersion: String
    var canCheckForUpdates = false

    // GitHub Releases fallback state for ad-hoc builds without SUPublicEDKey
    var availableGitHubRelease: GitHubReleaseInfo?
    var showGitHubUpdatePrompt = false
    var githubUpdatePresentationTarget: GitHubUpdatePresentationTarget = .mainWindow
    var isCheckingGitHubUpdates = false
    var githubUpdateStatusMessage: String?
    var githubUpdateStatusIsError = false
    var githubLastCheckedAt: Date?

    // In-app Homebrew updater state (for ad-hoc builds when Homebrew is available)
    var homebrewEnvironment: HomebrewEnvironmentSnapshot
    var homebrewUpdateStage: HomebrewUpdateStage = .idle
    var homebrewUpdateLogs: [String] = []
    var homebrewUpdateErrorMessage: String?
    var homebrewRequiresTapTrust = false
    var lastHomebrewFailureReport: HomebrewUpdateFailureReport?
    @ObservationIgnored var performUpdateTermination: (@MainActor () async -> Void)?
    @ObservationIgnored private var homebrewUpdateTask: Task<Void, Never>?
    @ObservationIgnored private var updateRunGeneration: Int = 0
    @ObservationIgnored private var pendingManualPresentationTarget: GitHubUpdatePresentationTarget?

    var isHomebrewUpdating: Bool {
        switch homebrewUpdateStage {
        case .trustingCask, .tappingRepository, .syncingTap, .checkingTapVersion,
             .downloadingPackage, .preparingRelaunch, .handingOffToInstaller:
            return true
        case .idle, .failed:
            return false
        }
    }

    var canUseHomebrewUpdate: Bool {
        homebrewEnvironment.canPerformInAppHomebrewUpdate && (availableGitHubRelease?.isPrerelease != true)
    }

    var releaseChannel: MacOverReleaseChannel {
        didSet {
            guard releaseChannel != oldValue else { return }
            userDefaults.set(releaseChannel.rawValue, forKey: Self.releaseChannelKey)
            sparkleDelegate.updateChannel(releaseChannel)
            if !isHomebrewUpdating {
                availableGitHubRelease = nil
                githubUpdateStatusMessage = nil
                githubUpdateStatusIsError = false
            }
        }
    }

    func currentSparkleAllowedChannels() -> Set<String> {
        sparkleDelegate.currentAllowedChannels
    }

    var shouldUseSparkleUpdater: Bool {
        isUpdateVerificationConfigured && !homebrewEnvironment.isManagedByHomebrew
    }

    // Plan C per-machine local code signing state (preserves TCC across updates)
    var localSigningStatus = LocalSigningStatusSnapshot(
        state: .notConfigured,
        identitySHA1: nil,
        appPath: LocalCodeSigningManager.defaultAppPath,
        appSignatureSummary: "ad-hoc",
        isAppSignedWithLocalCert: false,
        isAppWritable: false
    )
    var isUpdatingLocalSigning = false
    var localSigningMessage: String?
    var localSigningMessageIsError = false
    var localSigningRequiresRelaunch = false

    var hasHomebrewUpdateLogFile: Bool {
        FileManager.default.fileExists(atPath: HomebrewUpdaterConfig.defaultLogURL.path)
    }

    static func shouldPresentGitHubUpdateSheet(
        showPrompt: Bool,
        target: GitHubUpdatePresentationTarget,
        host: GitHubUpdatePresentationTarget,
        hasBlockingSheet: Bool
    ) -> Bool {
        showPrompt && target == host && !hasBlockingSheet
    }

    var automaticallyCheckForUpdates: Bool {
        get {
            access(keyPath: \.automaticallyCheckForUpdates)
            guard isUpdateVerificationConfigured else { return false }
            return automaticallyCheckStorage
        }
        set(newValue) {
            guard isUpdateVerificationConfigured else { return }
            withMutation(keyPath: \.automaticallyCheckForUpdates) {
                automaticallyCheckStorage = newValue
            }
            if updaterController.updater.automaticallyChecksForUpdates != newValue {
                updaterController.updater.automaticallyChecksForUpdates = newValue
            }
        }
    }

    var automaticallyCheckGitHubReleases: Bool {
        get {
            access(keyPath: \.automaticallyCheckGitHubReleases)
            if userDefaults.object(forKey: Self.autoCheckGitHubKey) == nil {
                return true
            }
            return userDefaults.bool(forKey: Self.autoCheckGitHubKey)
        }
        set(newValue) {
            withMutation(keyPath: \.automaticallyCheckGitHubReleases) {
                userDefaults.set(newValue, forKey: Self.autoCheckGitHubKey)
            }
        }
    }

    var canCheckGitHubReleases: Bool {
        !isCheckingGitHubUpdates && !isHomebrewUpdating && !ProcessInfo.isRunningUnitTests
    }

    var effectiveCanCheckForUpdates: Bool {
        shouldUseSparkleUpdater ? canCheckForUpdates : canCheckGitHubReleases
    }

    static func hasConfiguredPublicEDKey(in infoDictionary: [String: Any]?) -> Bool {
        guard let rawKey = infoDictionary?["SUPublicEDKey"] as? String else {
            return false
        }
        let trimmed = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let decoded = Data(base64Encoded: trimmed) else {
            return false
        }
        return decoded.count == 32
    }

    init(
        startUpdater: Bool = !ProcessInfo.isRunningUnitTests,
        bundle: Bundle = .main,
        infoDictionary: [String: Any]? = nil,
        userDefaults: UserDefaults = .standard
    ) {
        self.userDefaults = userDefaults
        let resolvedInfo = infoDictionary ?? bundle.infoDictionary
        let versionString = (resolvedInfo?["CFBundleShortVersionString"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let versionString, !versionString.isEmpty {
            self.currentAppVersion = versionString
        } else {
            self.currentAppVersion = "1.3.0-alpha2"
        }

        let hasPublicEDKey = Self.hasConfiguredPublicEDKey(in: resolvedInfo)
        self.isUpdateVerificationConfigured = hasPublicEDKey

        let resolvedChannel: MacOverReleaseChannel
        if let rawChannel = userDefaults.string(forKey: Self.releaseChannelKey),
           let parsedChannel = MacOverReleaseChannel(rawValue: rawChannel) {
            resolvedChannel = parsedChannel
        } else {
            resolvedChannel = MacOverReleaseChannel.defaultChannel(forVersion: self.currentAppVersion)
        }
        self.releaseChannel = resolvedChannel
        let delegate = MacOverSparkleUpdaterDelegate(channel: resolvedChannel)
        self.sparkleDelegate = delegate

        let detectedHomebrew = ProcessInfo.isRunningUnitTests
            ? HomebrewEnvironmentSnapshot(
                status: .brewUnavailable,
                isApplicationsWritable: false,
                isRunningOutsideApplications: false
            )
            : HomebrewEnvironmentDetector.detect()
        self.homebrewEnvironment = detectedHomebrew

        let useSparkle = hasPublicEDKey && !detectedHomebrew.isManagedByHomebrew
        let effectiveStartUpdater = startUpdater && useSparkle && !ProcessInfo.isRunningUnitTests

        // Keep Sparkle inactive when SUPublicEDKey is absent or when managed by Homebrew.
        updaterController = SPUStandardUpdaterController(
            startingUpdater: effectiveStartUpdater,
            updaterDelegate: delegate,
            userDriverDelegate: nil)

        if !ProcessInfo.isRunningUnitTests,
           let failureReport = HomebrewUpdateFailureStore.consumeLastFailure() {
            self.lastHomebrewFailureReport = failureReport
            let failureText = Self.formattedPreviousFailureMessage(failureReport)
            self.homebrewUpdateErrorMessage = failureText
            self.githubUpdateStatusIsError = true
            self.githubUpdateStatusMessage = failureText
            Task { @MainActor in
                PlayCoverDiagnostics.showToast(toastType: .error, toastDetails: failureText)
            }
        }

        if effectiveStartUpdater {
            automaticallyCheckStorage = updaterController.updater.automaticallyChecksForUpdates
            canCheckForUpdatesObservation = updaterController.updater.observe(
                \.canCheckForUpdates,
                options: [.initial, .new]
            ) { [weak self] _, change in
                guard let canCheck = change.newValue else { return }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.canCheckForUpdates = self.isUpdateVerificationConfigured && canCheck
                }
            }

            automaticallyChecksObservation = updaterController.updater.observe(
                \.automaticallyChecksForUpdates,
                options: [.initial, .new]
            ) { [weak self] _, change in
                guard let autoCheck = change.newValue else { return }
                Task { @MainActor [weak self] in
                    guard let self, self.automaticallyCheckStorage != autoCheck else { return }
                    self.withMutation(keyPath: \.automaticallyCheckForUpdates) {
                        self.automaticallyCheckStorage = autoCheck
                    }
                }
            }

            if automaticallyCheckForUpdates && shouldUseSparkleUpdater {
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(3))
                    guard let self, self.shouldUseSparkleUpdater, self.canCheckForUpdates else { return }
                    self.updaterController.updater.checkForUpdatesInBackground()
                }
            }
        } else {
            if !ProcessInfo.isRunningUnitTests && updaterController.updater.automaticallyChecksForUpdates {
                updaterController.updater.automaticallyChecksForUpdates = false
            }
            canCheckForUpdates = false
            let shouldAutoCheck = userDefaults.object(forKey: Self.autoCheckGitHubKey) == nil
                ? true
                : userDefaults.bool(forKey: Self.autoCheckGitHubKey)
            if startUpdater && !ProcessInfo.isRunningUnitTests && shouldAutoCheck {
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(2.5))
                    guard let self else { return }
                    self.checkForGitHubUpdates(userInitiated: false)
                }
            }
        }
        if !ProcessInfo.isRunningUnitTests {
            if startUpdater {
                attemptStartupAutoResignIfNeeded(bundle: bundle, infoDictionary: resolvedInfo)
            } else {
                refreshLocalSigningStatus()
            }
        }
    }

    static func shouldAutoResignOnStartup(
        status: LocalSigningStatusSnapshot,
        runningBundlePath: String,
        currentStamp: String,
        lastAttemptedStamp: String?
    ) -> Bool {
        guard case .certificateReadyNeedsResign = status.state,
              status.isAppWritable,
              !currentStamp.isEmpty,
              currentStamp != lastAttemptedStamp else {
            return false
        }
        let normalizedRunning = URL(fileURLWithPath: runningBundlePath).standardizedFileURL.path
        let normalizedTarget = URL(fileURLWithPath: status.appPath).standardizedFileURL.path
        return normalizedRunning == normalizedTarget && normalizedTarget.hasPrefix("/Applications/")
    }

    private func currentBundleAutoResignStamp(
        bundle: Bundle,
        infoDictionary: [String: Any]?
    ) -> String {
        let shortVer = (infoDictionary?["CFBundleShortVersionString"] as? String) ?? currentAppVersion
        let buildVer = (infoDictionary?["CFBundleVersion"] as? String) ?? "0"
        let exePath = bundle.bundleURL.appendingPathComponent("Contents/MacOS/MacOver").path
        let attrs = try? FileManager.default.attributesOfItem(atPath: exePath)
        let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        return "\(shortVer)-\(buildVer)-\(Int64(mtime))-\(size)"
    }

    private func attemptStartupAutoResignIfNeeded(
        bundle: Bundle,
        infoDictionary: [String: Any]?
    ) {
        let targetPath = resolvedLocalSigningTargetPath
        let runningPath = bundle.bundleURL.standardizedFileURL.path
        let stamp = currentBundleAutoResignStamp(bundle: bundle, infoDictionary: infoDictionary)
        let lastStamp = userDefaults.string(forKey: Self.lastAutoResignStampKey)

        Task { @MainActor [weak self] in
            guard let self else { return }
            let status = await Task.detached(priority: .utility) {
                LocalCodeSigningManager.inspectStatus(appPath: targetPath)
            }.value
            self.localSigningStatus = status

            guard Self.shouldAutoResignOnStartup(
                status: status,
                runningBundlePath: runningPath,
                currentStamp: stamp,
                lastAttemptedStamp: lastStamp
            ) else {
                return
            }

            // Record attempt stamp first so a failure or relaunch can never loop.
            self.userDefaults.set(stamp, forKey: Self.lastAutoResignStampKey)
            self.isUpdatingLocalSigning = true
            do {
                try await Task.detached(priority: .userInitiated) {
                    try LocalCodeSigningManager.resignApp(at: targetPath)
                }.value
                let updated = await Task.detached(priority: .utility) {
                    LocalCodeSigningManager.inspectStatus(appPath: targetPath)
                }.value
                self.localSigningStatus = updated
                self.isUpdatingLocalSigning = false
                if updated.isAppSignedWithLocalCert {
                    Self.launchDetachedRelaunchHelper(appPath: targetPath)
                    await self.performRelaunchTermination()
                }
            } catch {
                self.isUpdatingLocalSigning = false
                self.localSigningMessage = error.localizedDescription
                self.localSigningMessageIsError = true
            }
        }
    }

    private static func launchDetachedRelaunchHelper(appPath: String) {
        let pidString = String(getpid())
        let script = """
        OLD_PID="$1"
        APP_PATH="$2"
        WAITED=0
        while kill -0 "$OLD_PID" 2>/dev/null && [ "$WAITED" -lt 150 ]; do
          sleep 0.1
          WAITED=$((WAITED + 1))
        done
        /usr/bin/open -a "$APP_PATH" >/dev/null 2>&1 || true
        """
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = ["-c", script, "macover-resign-relaunch", pidString, appPath]
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try? proc.run()
    }

    private func performRelaunchTermination() async {
        if let performUpdateTermination {
            await performUpdateTermination()
        } else if let delegate = AppDelegate.shared ?? (NSApplication.shared.delegate as? AppDelegate) {
            await delegate.terminateForHomebrewUpdateHandoff()
        } else {
            AppDelegate.dismissAttachedSheets(in: NSApplication.shared)
            try? await Task.sleep(for: .milliseconds(200))
            NSApplication.shared.terminate(nil)
        }
    }

    func checkForUpdates() {
        checkForUpdates(presentationTarget: nil)
    }

    func checkForUpdates(presentationTarget: GitHubUpdatePresentationTarget?) {
        guard !ProcessInfo.isRunningUnitTests else { return }
        if shouldUseSparkleUpdater {
            guard canCheckForUpdates else { return }
            updaterController.checkForUpdates(nil)
        } else {
            checkForGitHubUpdates(userInitiated: true, presentationTarget: presentationTarget)
        }
    }

    func checkGitHubReleasesManual(presentationTarget: GitHubUpdatePresentationTarget? = .settingsWindow) {
        guard !ProcessInfo.isRunningUnitTests else { return }
        checkForGitHubUpdates(userInitiated: true, presentationTarget: presentationTarget)
    }

    var resolvedLocalSigningTargetPath: String {
        let currentBundlePath = Bundle.main.bundleURL.standardizedFileURL.path
        if currentBundlePath.hasPrefix("/Applications/") && currentBundlePath.hasSuffix(".app") {
            return currentBundlePath
        }
        return LocalCodeSigningManager.defaultAppPath
    }

    func refreshLocalSigningStatus() {
        guard !ProcessInfo.isRunningUnitTests else { return }
        let targetPath = resolvedLocalSigningTargetPath
        Task.detached(priority: .utility) {
            let snap = LocalCodeSigningManager.inspectStatus(appPath: targetPath)
            await MainActor.run { [weak self] in
                self?.localSigningStatus = snap
            }
        }
    }

    func enableLocalSigning() {
        runLocalSigningTask(resignCurrentApp: true, successKey: "updates.localSigning.msgEnabled") { targetPath in
            let identity = try LocalCodeSigningManager.setupLocalCertificate()
            if FileManager.default.fileExists(atPath: targetPath) {
                try LocalCodeSigningManager.resignApp(at: targetPath, identitySHA1: identity.sha1)
            }
        }
    }

    func resignInstalledApp() {
        runLocalSigningTask(resignCurrentApp: true, successKey: "updates.localSigning.msgResigned") { targetPath in
            try LocalCodeSigningManager.resignApp(at: targetPath)
        }
    }

    func removeLocalSigning() {
        runLocalSigningTask(resignCurrentApp: false, successKey: "updates.localSigning.msgRemoved") { _ in
            try LocalCodeSigningManager.removeLocalCertificate()
        }
    }

    private func runLocalSigningTask(
        resignCurrentApp: Bool,
        successKey: String,
        work: @escaping @Sendable (String) throws -> Void
    ) {
        guard !ProcessInfo.isRunningUnitTests, !isUpdatingLocalSigning else { return }
        isUpdatingLocalSigning = true
        localSigningMessage = nil
        localSigningMessageIsError = false
        let targetPath = resolvedLocalSigningTargetPath

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await Task.detached(priority: .userInitiated) {
                    try work(targetPath)
                }.value
                let updated = await Task.detached(priority: .utility) {
                    LocalCodeSigningManager.inspectStatus(appPath: targetPath)
                }.value
                self.localSigningStatus = updated
                self.localSigningMessage = NSLocalizedString(successKey, comment: "")
                self.localSigningMessageIsError = false
                if resignCurrentApp && updated.isAppSignedWithLocalCert {
                    self.localSigningRequiresRelaunch = true
                } else {
                    self.localSigningRequiresRelaunch = false
                }
            } catch {
                self.localSigningMessage = error.localizedDescription
                self.localSigningMessageIsError = true
            }
            self.isUpdatingLocalSigning = false
        }
    }

    private func resolvePresentationTarget(
        preferred: GitHubUpdatePresentationTarget?
    ) -> GitHubUpdatePresentationTarget {
        if let preferred {
            if preferred == .settingsWindow {
                return .settingsWindow
            }
            let app = NSApplication.shared
            let hasVisibleMain = app.windows.contains { win in
                let isSettings = win.identifier?.rawValue.localizedCaseInsensitiveContains("settings") == true
                return win.isVisible && !isSettings && win.canBecomeMain
            }
            if !hasVisibleMain {
                let hasVisibleSettings = app.windows.contains { win in
                    let isSettings = win.identifier?.rawValue.localizedCaseInsensitiveContains("settings") == true
                    return win.isVisible && isSettings
                }
                if hasVisibleSettings {
                    return .settingsWindow
                }
            }
            return .mainWindow
        }
        let app = NSApplication.shared
        if app.keyWindow?.identifier?.rawValue.localizedCaseInsensitiveContains("settings") == true {
            return .settingsWindow
        }
        let hasMainWindow = app.windows.contains { win in
            let isSettings = win.identifier?.rawValue.localizedCaseInsensitiveContains("settings") == true
            return win.isVisible && !isSettings && win.canBecomeMain
        }
        let hasVisibleSettings = app.windows.contains { win in
            let isSettings = win.identifier?.rawValue.localizedCaseInsensitiveContains("settings") == true
            return win.isVisible && isSettings
        }
        if !hasMainWindow && hasVisibleSettings {
            return .settingsWindow
        }
        return .mainWindow
    }

    func checkForGitHubUpdates(
        userInitiated: Bool,
        presentationTarget: GitHubUpdatePresentationTarget? = nil
    ) {
        guard !ProcessInfo.isRunningUnitTests else { return }
        guard !isHomebrewUpdating else {
            if userInitiated {
                githubUpdatePresentationTarget = resolvePresentationTarget(preferred: presentationTarget)
                showGitHubUpdatePrompt = true
            }
            return
        }
        guard currentCheckTask == nil else {
            if userInitiated {
                if availableGitHubRelease != nil {
                    githubUpdatePresentationTarget = resolvePresentationTarget(preferred: presentationTarget)
                    showGitHubUpdatePrompt = true
                } else {
                    pendingManualPresentationTarget = resolvePresentationTarget(preferred: presentationTarget)
                }
            }
            return
        }

        isCheckingGitHubUpdates = true
        pendingManualPresentationTarget = userInitiated ? resolvePresentationTarget(preferred: presentationTarget) : nil
        if userInitiated {
            githubUpdateStatusMessage = nil
            githubUpdateStatusIsError = false
        }

        currentCheckTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.isCheckingGitHubUpdates = false
                self.currentCheckTask = nil
                self.pendingManualPresentationTarget = nil
            }

            guard let releaseURL = GitHubReleaseUpdateParser.allReleasesAPIURL else { return }
            var request = URLRequest(
                url: releaseURL,
                cachePolicy: .reloadIgnoringLocalCacheData,
                timeoutInterval: 10
            )
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
            request.setValue("MacOver/\(self.currentAppVersion)", forHTTPHeaderField: "User-Agent")

            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                guard let http = response as? HTTPURLResponse else {
                    throw URLError(.badServerResponse)
                }
                guard (200..<300).contains(http.statusCode) else {
                    throw NSError(
                        domain: "GitHubReleaseUpdate",
                        code: http.statusCode,
                        userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"]
                    )
                }
                self.githubLastCheckedAt = Date()
                let wasManual = userInitiated || self.pendingManualPresentationTarget != nil
                let resolvedTarget = self.pendingManualPresentationTarget
                    ?? self.resolvePresentationTarget(preferred: presentationTarget)

                let parsedReleases = try GitHubReleaseUpdateParser.parseReleases(
                    from: data,
                    channel: self.releaseChannel
                )
                if let release = GitHubReleaseUpdateParser.selectBestUpdate(
                    from: parsedReleases,
                    channel: self.releaseChannel,
                    currentVersion: self.currentAppVersion
                ) {
                    self.availableGitHubRelease = release
                    self.githubUpdateStatusIsError = false
                    self.githubUpdateStatusMessage = String(
                        format: NSLocalizedString("updates.github.statusAvailable", comment: ""),
                        release.tagName
                    )
                    let skippedTag = self.userDefaults.string(forKey: Self.skippedGitHubTagKey)
                    if wasManual || skippedTag != release.tagName {
                        self.githubUpdatePresentationTarget = resolvedTarget
                        self.showGitHubUpdatePrompt = true
                    }
                } else {
                    self.availableGitHubRelease = nil
                    if wasManual || self.lastHomebrewFailureReport == nil {
                        self.githubUpdateStatusIsError = false
                        let upToDateText = String(
                            format: NSLocalizedString("updates.github.statusUpToDate", comment: ""),
                            self.currentAppVersion
                        )
                        self.githubUpdateStatusMessage = upToDateText
                        if wasManual {
                            PlayCoverDiagnostics.showToast(toastType: .notice, toastDetails: upToDateText)
                        }
                    }
                }
            } catch {
                let wasManual = userInitiated || self.pendingManualPresentationTarget != nil
                guard wasManual else { return }
                let failText = String(
                    format: NSLocalizedString("updates.github.statusFailed", comment: ""),
                    error.localizedDescription
                )
                self.githubUpdateStatusIsError = true
                self.githubUpdateStatusMessage = failText
                PlayCoverDiagnostics.showToast(toastType: .error, toastDetails: failText)
            }
        }
    }

    func presentGitHubUpdatePrompt(target: GitHubUpdatePresentationTarget = .mainWindow) {
        guard availableGitHubRelease != nil else { return }
        if !ProcessInfo.isRunningUnitTests {
            homebrewEnvironment = HomebrewEnvironmentDetector.detect()
        }
        githubUpdatePresentationTarget = target
        showGitHubUpdatePrompt = true
    }

    func dismissGitHubUpdatePrompt() {
        guard !isHomebrewUpdating else { return }
        homebrewRequiresTapTrust = false
        homebrewUpdateErrorMessage = nil
        showGitHubUpdatePrompt = false
    }

    func skipCurrentGitHubRelease() {
        guard !isHomebrewUpdating else { return }
        if let tag = availableGitHubRelease?.tagName {
            userDefaults.set(tag, forKey: Self.skippedGitHubTagKey)
        }
        homebrewRequiresTapTrust = false
        homebrewUpdateErrorMessage = nil
        showGitHubUpdatePrompt = false
    }

    func openGitHubDMGDownload() {
        guard !isHomebrewUpdating, let release = availableGitHubRelease else { return }
        NSWorkspace.shared.open(release.dmgDownloadURL ?? release.htmlURL)
        homebrewRequiresTapTrust = false
        homebrewUpdateErrorMessage = nil
        showGitHubUpdatePrompt = false
    }

    func openGitHubReleasePage() {
        guard !isHomebrewUpdating, let release = availableGitHubRelease else { return }
        NSWorkspace.shared.open(release.htmlURL)
        homebrewRequiresTapTrust = false
        homebrewUpdateErrorMessage = nil
        showGitHubUpdatePrompt = false
    }

    func refreshHomebrewEnvironment() {
        guard !ProcessInfo.isRunningUnitTests else { return }
        homebrewEnvironment = HomebrewEnvironmentDetector.detect()
    }

    func startInAppHomebrewUpdate() {
        runInAppHomebrewUpdate(requiresTrustFirst: false)
    }

    func trustHomebrewCaskAndContinueUpdate() {
        runInAppHomebrewUpdate(requiresTrustFirst: true)
    }

    func cancelHomebrewUpdate() {
        guard homebrewUpdateStage != .handingOffToInstaller else { return }
        updateRunGeneration &+= 1
        homebrewUpdateTask?.cancel()
        homebrewUpdateTask = nil
        homebrewRequiresTapTrust = false
        homebrewUpdateStage = .idle
    }

    func openHomebrewUpdateLog() {
        let logURL = HomebrewUpdaterConfig.defaultLogURL
        guard FileManager.default.fileExists(atPath: logURL.path) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([logURL])
    }

    func handOffToHomebrewInstaller() async {
        homebrewUpdateStage = .handingOffToInstaller
        showGitHubUpdatePrompt = false

        if let performUpdateTermination {
            await performUpdateTermination()
        } else if let delegate = AppDelegate.shared ?? (NSApplication.shared.delegate as? AppDelegate) {
            await delegate.terminateForHomebrewUpdateHandoff()
        } else {
            AppDelegate.dismissAttachedSheets(in: NSApplication.shared)
            try? await Task.sleep(for: .milliseconds(250))
            NSApplication.shared.terminate(nil)
        }

        if homebrewUpdateStage == .handingOffToInstaller {
            let reason = NSLocalizedString("updates.homebrew.errorHelperLaunchFailed", comment: "")
            let msg = String(format: reason, "MacOver could not terminate automatically")
            homebrewUpdateErrorMessage = msg
            homebrewUpdateStage = .failed(msg)
        }
    }

    func applyUpdateStage(_ stage: HomebrewUpdateStage, generation: Int) {
        guard updateRunGeneration == generation else { return }
        homebrewUpdateStage = stage
    }

    func appendHomebrewLogLine(_ line: String, generation: Int) {
        guard updateRunGeneration == generation else { return }
        appendHomebrewLogLine(line)
    }

    func beginGenerationForTesting() -> Int {
        updateRunGeneration &+= 1
        return updateRunGeneration
    }

    private func runInAppHomebrewUpdate(requiresTrustFirst: Bool) {
        guard !ProcessInfo.isRunningUnitTests,
              !isHomebrewUpdating,
              homebrewEnvironment.canPerformInAppHomebrewUpdate,
              let release = availableGitHubRelease else {
            return
        }

        updateRunGeneration &+= 1
        let generation = updateRunGeneration
        homebrewUpdateTask?.cancel()
        homebrewUpdateErrorMessage = nil
        homebrewRequiresTapTrust = false
        if !requiresTrustFirst {
            homebrewUpdateLogs = []
        }
        homebrewUpdateStage = requiresTrustFirst ? .trustingCask : .syncingTap
        let snapshot = homebrewEnvironment

        homebrewUpdateTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.updateRunGeneration == generation {
                    self.homebrewUpdateTask = nil
                }
            }

            do {
                if requiresTrustFirst {
                    try await HomebrewUpdateRunner.trustCask(
                        snapshot: snapshot,
                        onStageChange: { [weak self] stage in
                            Task { @MainActor [weak self] in
                                self?.applyUpdateStage(stage, generation: generation)
                            }
                        },
                        onLogLine: { [weak self] line in
                            Task { @MainActor [weak self] in
                                self?.appendHomebrewLogLine(line, generation: generation)
                            }
                        }
                    )
                }

                let prepared = try await HomebrewUpdateRunner.prepareUpdate(
                    snapshot: snapshot,
                    targetVersion: release.version,
                    onStageChange: { [weak self] stage in
                        Task { @MainActor [weak self] in
                            self?.applyUpdateStage(stage, generation: generation)
                        }
                    },
                    onLogLine: { [weak self] line in
                        Task { @MainActor [weak self] in
                            self?.appendHomebrewLogLine(line, generation: generation)
                        }
                    }
                )

                try Task.checkCancellation()
                guard self.updateRunGeneration == generation else { return }
                self.homebrewUpdateStage = .preparingRelaunch
                try HomebrewUpdateRunner.launchDetachedApplyHelper(prepared: prepared)
                await self.handOffToHomebrewInstaller()
            } catch HomebrewUpdateError.cancelled {
                if self.updateRunGeneration == generation {
                    self.homebrewUpdateStage = .idle
                }
            } catch is CancellationError {
                if self.updateRunGeneration == generation {
                    self.homebrewUpdateStage = .idle
                }
            } catch HomebrewUpdateError.tapTrustRequired {
                if self.updateRunGeneration == generation {
                    self.homebrewRequiresTapTrust = true
                    self.homebrewUpdateErrorMessage = nil
                    self.homebrewUpdateStage = .idle
                }
            } catch let error as HomebrewUpdateError {
                if self.updateRunGeneration == generation {
                    let message = Self.localizedHomebrewErrorMessage(for: error)
                    self.homebrewUpdateErrorMessage = message
                    self.homebrewUpdateStage = .failed(message)
                }
            } catch {
                if self.updateRunGeneration == generation {
                    let message = error.localizedDescription
                    self.homebrewUpdateErrorMessage = message
                    self.homebrewUpdateStage = .failed(message)
                }
            }
        }
    }

    private func appendHomebrewLogLine(_ line: String) {
        homebrewUpdateLogs.append(line)
        if homebrewUpdateLogs.count > 200 {
            homebrewUpdateLogs.removeFirst(homebrewUpdateLogs.count - 200)
        }
    }

    static func localizedHomebrewErrorMessage(for error: HomebrewUpdateError) -> String {
        switch error {
        case .brewUnavailable:
            return NSLocalizedString("updates.homebrew.errorUnavailable", comment: "")
        case .applicationsNotWritable:
            return NSLocalizedString("updates.homebrew.errorNotWritable", comment: "")
        case let .binaryPathConflict(path):
            return String(
                format: NSLocalizedString("updates.homebrew.errorBinaryConflict", comment: ""),
                path
            )
        case let .tapTrustRequired(caskName):
            return String(
                format: NSLocalizedString("updates.homebrew.errorTrustRequired", comment: ""),
                caskName
            )
        case let .tapVersionLagging(expected, found):
            let foundDisplay = found ?? "—"
            return String(
                format: NSLocalizedString("updates.homebrew.errorTapLagging", comment: ""),
                expected,
                foundDisplay
            )
        case let .commandFailed(step, exitCode, _):
            return String(
                format: NSLocalizedString("updates.homebrew.errorCommandFailed", comment: ""),
                step,
                String(exitCode)
            )
        case let .helperLaunchFailed(reason):
            return String(
                format: NSLocalizedString("updates.homebrew.errorHelperLaunchFailed", comment: ""),
                reason
            )
        case .cancelled:
            return ""
        }
    }

    static func formattedPreviousFailureMessage(_ report: HomebrewUpdateFailureReport) -> String {
        String(
            format: NSLocalizedString("updates.homebrew.errorPreviousApplyFailed", comment: ""),
            report.targetVersion,
            String(report.exitCode)
        )
    }
}

// This additional view is needed for the disabled state on the menu item to work properly before Monterey.
// See https://stackoverflow.com/questions/68553092/menu-not-updating-swiftui-bug for more information
struct CheckForUpdatesView: View {
    var updaterViewModel: UpdaterViewModel

    var body: some View {
        Button(NSLocalizedString("menubar.checkForUpdates", comment: ""),
               systemImage: "arrow.trianglehead.2.clockwise.rotate.90",
               action: updaterViewModel.checkForUpdates)
            .disabled(!updaterViewModel.effectiveCanCheckForUpdates)
    }
}
