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
    private let baseFeedURL: String?
    private var cacheBusterToken: String?

    init(channel: MacOverReleaseChannel, baseFeedURL: String? = nil) {
        self.allowedChannelsStorage = channel.sparkleAllowedChannels
        let trimmed = baseFeedURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.baseFeedURL = (trimmed?.isEmpty == false) ? trimmed : nil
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

    func armCacheBuster(timestamp: TimeInterval = Date().timeIntervalSince1970) {
        lock.withLock {
            cacheBusterToken = String(Int(timestamp))
        }
    }

    func currentFeedURLString() -> String? {
        let (feed, token) = lock.withLock { (baseFeedURL, cacheBusterToken) }
        guard let feed, !feed.isEmpty else { return nil }
        guard let token else { return feed }
        guard var components = URLComponents(string: feed) else { return feed }
        var items = (components.queryItems ?? []).filter { $0.name != "t" }
        items.append(URLQueryItem(name: "t", value: token))
        components.queryItems = items
        return components.string ?? feed
    }

    func allowedChannels(for updater: SPUUpdater) -> Set<String> {
        _ = updater
        return currentAllowedChannels
    }

    func feedURLString(for updater: SPUUpdater) -> String? {
        _ = updater
        return currentFeedURLString()
    }
}

// Manages Sparkle updates (when EdDSA-configured) or GitHub Releases update checks for ad-hoc builds.
@MainActor
@Observable
final class UpdaterViewModel {
    private static let autoCheckGitHubKey = "autoCheckGitHubUpdates"
    private static let skippedGitHubTagKey = "skippedGitHubReleaseTag"
    private static let releaseChannelKey = "macover.updates.releaseChannel"
    static var preLaunchLocalSigningError: String?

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
    @ObservationIgnored private var checkGeneration: Int = 0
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
            checkGeneration &+= 1
            currentCheckTask?.cancel()
            currentCheckTask = nil
            isCheckingGitHubUpdates = false
            pendingManualPresentationTarget = nil
            userDefaults.removeObject(forKey: Self.skippedGitHubTagKey)
            userDefaults.removeObject(forKey: "SUSkippedVersion")
            sparkleDelegate.updateChannel(releaseChannel)
            sparkleDelegate.armCacheBuster()
            if !isHomebrewUpdating {
                availableGitHubRelease = nil
                showGitHubUpdatePrompt = false
                githubUpdateStatusMessage = nil
                githubUpdateStatusIsError = false
            }
        }
    }

    func currentSparkleAllowedChannels() -> Set<String> {
        sparkleDelegate.currentAllowedChannels
    }

    func currentSparkleFeedURLString() -> String? {
        sparkleDelegate.currentFeedURLString()
    }

    func armSparkleCacheBuster(timestamp: TimeInterval = Date().timeIntervalSince1970) {
        sparkleDelegate.armCacheBuster(timestamp: timestamp)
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
            self.currentAppVersion = "1.3.0-rc3"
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
        let delegate = MacOverSparkleUpdaterDelegate(
            channel: resolvedChannel,
            baseFeedURL: resolvedInfo?["SUFeedURL"] as? String
        )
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
            refreshLocalSigningStatus()
            if let preLaunchErr = Self.preLaunchLocalSigningError, !preLaunchErr.isEmpty {
                self.localSigningMessage = preLaunchErr
                self.localSigningMessageIsError = true
            }
        }
    }

    static func shouldAutoResignOnStartup(
        status: LocalSigningStatusSnapshot,
        runningBundlePath: String,
        currentStamp: String,
        lastAttemptedStamp: String?
    ) -> Bool {
        LocalCodeSigningManager.shouldAutoResignOnStartup(
            status: status,
            runningBundlePath: runningBundlePath,
            currentStamp: currentStamp,
            lastAttemptedStamp: lastAttemptedStamp
        )
    }

    func checkForUpdates() {
        checkForUpdates(presentationTarget: nil)
    }

    func checkForUpdates(presentationTarget: GitHubUpdatePresentationTarget?) {
        guard !ProcessInfo.isRunningUnitTests else { return }
        if shouldUseSparkleUpdater {
            guard canCheckForUpdates else { return }
            sparkleDelegate.armCacheBuster()
            updaterController.checkForUpdates(nil)
        } else {
            checkForGitHubUpdates(userInitiated: true, presentationTarget: presentationTarget)
        }
    }

    func checkGitHubReleasesManual(presentationTarget: GitHubUpdatePresentationTarget? = .mainWindow) {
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
                self.localSigningRequiresRelaunch = resignCurrentApp && updated.isAppSignedWithLocalCert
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
        if preferred == .settingsWindow {
            return .settingsWindow
        }
        let app = NSApplication.shared
        let isSettingsWindow: (NSWindow) -> Bool = {
            $0.identifier?.rawValue.localizedCaseInsensitiveContains("settings") == true
        }
        if preferred == nil, let keyWin = app.keyWindow, isSettingsWindow(keyWin) {
            return .settingsWindow
        }
        let hasVisibleMain = app.windows.contains { win in
            win.isVisible && !isSettingsWindow(win) && win.canBecomeMain
        }
        let hasVisibleSettings = app.windows.contains { win in
            win.isVisible && isSettingsWindow(win)
        }
        return (!hasVisibleMain && hasVisibleSettings) ? .settingsWindow : .mainWindow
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

        checkGeneration &+= 1
        let gen = checkGeneration
        isCheckingGitHubUpdates = true
        pendingManualPresentationTarget = userInitiated ? resolvePresentationTarget(preferred: presentationTarget) : nil
        if userInitiated {
            githubUpdateStatusMessage = nil
            githubUpdateStatusIsError = false
        }

        let channel = self.releaseChannel
        let currentVer = self.currentAppVersion
        currentCheckTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.checkGeneration == gen {
                    self.isCheckingGitHubUpdates = false
                    self.currentCheckTask = nil
                    self.pendingManualPresentationTarget = nil
                }
            }

            do {
                let resolvedRelease = try await Self.fetchBestGitHubRelease(
                    channel: channel,
                    currentVersion: currentVer
                )
                guard !Task.isCancelled, self.checkGeneration == gen else { return }
                self.githubLastCheckedAt = Date()
                let wasManual = userInitiated || self.pendingManualPresentationTarget != nil
                let resolvedTarget = self.pendingManualPresentationTarget
                    ?? self.resolvePresentationTarget(preferred: presentationTarget)

                if let release = resolvedRelease {
                    let skippedTag = self.userDefaults.string(forKey: Self.skippedGitHubTagKey)
                    if !wasManual && skippedTag == release.tagName {
                        self.availableGitHubRelease = nil
                        self.githubUpdateStatusIsError = false
                        self.githubUpdateStatusMessage = nil
                        return
                    }
                    self.availableGitHubRelease = release
                    self.githubUpdateStatusIsError = false
                    self.githubUpdateStatusMessage = String(
                        format: NSLocalizedString("updates.github.statusAvailable", comment: ""),
                        release.tagName
                    )
                    self.githubUpdatePresentationTarget = resolvedTarget
                    self.showGitHubUpdatePrompt = true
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
            } catch is CancellationError {
                return
            } catch let urlError as URLError where urlError.code == .cancelled {
                return
            } catch {
                guard self.checkGeneration == gen else { return }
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

    private static func fetchGitHubJSON(from url: URL, userAgentVersion: String) async throws -> Data {
        var request = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 10
        )
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("MacOver/\(userAgentVersion)", forHTTPHeaderField: "User-Agent")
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
        return data
    }

    private static func fetchBestGitHubRelease(
        channel: MacOverReleaseChannel,
        currentVersion: String
    ) async throws -> GitHubReleaseInfo? {
        if channel == .stable, let latestURL = GitHubReleaseUpdateParser.latestReleaseAPIURL {
            if let latestData = try? await fetchGitHubJSON(from: latestURL, userAgentVersion: currentVersion),
               let latest = try? GitHubReleaseUpdateParser.parseLatestRelease(from: latestData) {
                return GitHubReleaseUpdateParser.selectBestUpdate(
                    from: [latest],
                    channel: .stable,
                    currentVersion: currentVersion
                )
            }
        }
        guard let allURL = GitHubReleaseUpdateParser.allReleasesAPIURL else { return nil }
        let data = try await fetchGitHubJSON(from: allURL, userAgentVersion: currentVersion)
        let parsed = try GitHubReleaseUpdateParser.parseReleases(from: data, channel: channel)
        return GitHubReleaseUpdateParser.selectBestUpdate(
            from: parsed,
            channel: channel,
            currentVersion: currentVersion
        )
    }

    func presentGitHubUpdatePrompt(target: GitHubUpdatePresentationTarget = .mainWindow) {
        guard availableGitHubRelease != nil else { return }
        if !ProcessInfo.isRunningUnitTests {
            homebrewEnvironment = HomebrewEnvironmentDetector.detect()
        }
        githubUpdatePresentationTarget = target
        showGitHubUpdatePrompt = true
    }

    private func closeGitHubUpdatePrompt() {
        homebrewRequiresTapTrust = false
        homebrewUpdateErrorMessage = nil
        showGitHubUpdatePrompt = false
    }

    func dismissGitHubUpdatePrompt() {
        guard !isHomebrewUpdating else { return }
        closeGitHubUpdatePrompt()
    }

    func skipCurrentGitHubRelease() {
        guard !isHomebrewUpdating else { return }
        if let tag = availableGitHubRelease?.tagName {
            userDefaults.set(tag, forKey: Self.skippedGitHubTagKey)
        }
        availableGitHubRelease = nil
        githubUpdateStatusMessage = nil
        githubUpdateStatusIsError = false
        closeGitHubUpdatePrompt()
    }

    func openGitHubDMGDownload() {
        guard !isHomebrewUpdating, let release = availableGitHubRelease else { return }
        NSWorkspace.shared.open(release.dmgDownloadURL ?? release.htmlURL)
        closeGitHubUpdatePrompt()
    }

    func openGitHubReleasePage() {
        guard !isHomebrewUpdating, let release = availableGitHubRelease else { return }
        NSWorkspace.shared.open(release.htmlURL)
        closeGitHubUpdatePrompt()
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

        let onStageChange: @Sendable (HomebrewUpdateStage) -> Void = { [weak self] stage in
            Task { @MainActor [weak self] in
                self?.applyUpdateStage(stage, generation: generation)
            }
        }
        let onLogLine: @Sendable (String) -> Void = { [weak self] line in
            Task { @MainActor [weak self] in
                self?.appendHomebrewLogLine(line, generation: generation)
            }
        }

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
                        onStageChange: onStageChange,
                        onLogLine: onLogLine
                    )
                }

                let prepared = try await HomebrewUpdateRunner.prepareUpdate(
                    snapshot: snapshot,
                    targetVersion: release.version,
                    onStageChange: onStageChange,
                    onLogLine: onLogLine
                )

                try Task.checkCancellation()
                guard self.updateRunGeneration == generation else { return }
                self.homebrewUpdateStage = .preparingRelaunch
                try HomebrewUpdateRunner.launchDetachedApplyHelper(prepared: prepared)
                await self.handOffToHomebrewInstaller()
            } catch {
                guard self.updateRunGeneration == generation else { return }
                switch error {
                case HomebrewUpdateError.cancelled, is CancellationError:
                    self.homebrewUpdateStage = .idle
                case HomebrewUpdateError.tapTrustRequired:
                    self.homebrewRequiresTapTrust = true
                    self.homebrewUpdateErrorMessage = nil
                    self.homebrewUpdateStage = .idle
                case let hbError as HomebrewUpdateError:
                    let message = Self.localizedHomebrewErrorMessage(for: hbError)
                    self.homebrewUpdateErrorMessage = message
                    self.homebrewUpdateStage = .failed(message)
                default:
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
