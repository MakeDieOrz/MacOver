//
//  AppDelegate.swift
//  PlayCover
//

import AppKit
import Darwin
import Foundation

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private static let showLowPowerModeAlertKey = "ShowLowPowerModeAlert"
    static let stopContainersOnQuitKey = "stopContainersOnQuit"
    static weak var shared: AppDelegate?

    let dependencies: PlayCoverDependencies
    private var isStoppingContainersForTermination = false
    private var didEnterTerminationFlow = false
    private var didRunWillTerminateCleanup = false

    override convenience init() {
        let defaults: UserDefaults
        if ProcessInfo.isRunningUnitTests {
            defaults = UserDefaults(suiteName: "app.makedie.MacOver.UnitTests.\(UUID().uuidString)") ?? .standard
        } else {
            defaults = .standard
        }
        self.init(dependencies: PlayCoverDependencies(userDefaults: defaults))
    }

    init(dependencies: PlayCoverDependencies) {
        self.dependencies = dependencies
        super.init()
        if !ProcessInfo.isRunningUnitTests || Self.shared == nil {
            Self.shared = self
        }
    }

    var showLowPowerModeAlert: Bool {
        get {
            UserDefaults.standard.object(forKey: Self.showLowPowerModeAlertKey) as? Bool ?? true
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.showLowPowerModeAlertKey)
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard !ProcessInfo.isRunningUnitTests else { return }
        if let url = urls.first {
            dependencies.urlHandler.processURL(url: url)
            bringMainWindowToFront(in: application)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !ProcessInfo.isRunningUnitTests else { return }

        PlayApp.clearDebugAffectingEnvironmentOnMainActor()
        UpdateScheme.checkForUpdate()

        UserDefaults.standard.register(
            defaults: ["NSApplicationCrashOnExceptions": true]
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(powerStateChanged),
            name: Notification.Name.NSProcessInfoPowerStateDidChange,
            object: nil
        )
        if ProcessInfo.processInfo.isLowPowerModeEnabled {
            powerModal()
        }

        let launchedBefore = UserDefaults.standard.bool(forKey: "launchedBefore")
        if !launchedBefore {
            UserDefaults.standard.set(true, forKey: "launchedBefore")
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !ProcessInfo.isRunningUnitTests else { return false }
        if let mainWindow = dedicatedMainWindow(in: sender) {
            if !flag || !mainWindow.isVisible || mainWindow.isMiniaturized {
                activateWindow(mainWindow, in: sender)
                return false
            }
            return true
        }
        if !flag, bringMainWindowToFront(in: sender) {
            return false
        }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !ProcessInfo.isRunningUnitTests else { return .terminateNow }
        didEnterTerminationFlow = true
        if isStoppingContainersForTermination {
            return .terminateLater
        }
        let shouldStop = UserDefaults.standard.object(forKey: Self.stopContainersOnQuitKey) as? Bool ?? true
        guard shouldStop else { return .terminateNow }

        let active = (try? dependencies.containerRuntime.manager.listContainers(all: false)) ?? []
        guard !active.isEmpty else { return .terminateNow }

        isStoppingContainersForTermination = true
        let runtime = dependencies.containerRuntime
        Task { @MainActor in
            await runtime.stopAllRunningContainers(timeoutSeconds: 25)
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        guard !ProcessInfo.isRunningUnitTests else { return }
        performHostTerminationCleanup()
    }

    @MainActor
    func terminateForHomebrewUpdateHandoff() async {
        guard !ProcessInfo.isRunningUnitTests else { return }

        Self.dismissAttachedSheets(in: NSApplication.shared)
        try? await Task.sleep(for: .milliseconds(250))
        NSApplication.shared.terminate(nil)

        try? await Task.sleep(for: .milliseconds(1_500))
        if !didEnterTerminationFlow {
            if NSApplication.shared.modalWindow != nil {
                NSApplication.shared.abortModal()
            }
            Self.dismissAttachedSheets(in: NSApplication.shared)
            for window in NSApplication.shared.windows {
                window.orderOut(nil)
            }
            NSApplication.shared.terminate(nil)
        }

        try? await Task.sleep(for: .milliseconds(1_000))
        if !didEnterTerminationFlow {
            let shouldStop = UserDefaults.standard.object(forKey: Self.stopContainersOnQuitKey) as? Bool ?? true
            if shouldStop {
                let active = (try? dependencies.containerRuntime.manager.listContainers(all: false)) ?? []
                if !active.isEmpty {
                    await dependencies.containerRuntime.stopAllRunningContainers(timeoutSeconds: 25)
                }
            }
            performHostTerminationCleanup()
            Darwin.exit(0)
        }

        // Wait while applicationShouldTerminate asynchronously stops active VPhone containers.
        let deadline = ContinuousClock.now + .seconds(28)
        while isStoppingContainersForTermination && !didRunWillTerminateCleanup && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(200))
        }
        let finishDeadline = ContinuousClock.now + .seconds(2)
        while didEnterTerminationFlow && !didRunWillTerminateCleanup && ContinuousClock.now < finishDeadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    static func dismissAttachedSheets(in application: NSApplication) {
        for window in application.windows {
            if let attachedSheet = window.attachedSheet {
                window.endSheet(attachedSheet, returnCode: .cancel)
                attachedSheet.orderOut(nil)
            }
        }
    }

    private func performHostTerminationCleanup() {
        guard !didRunWillTerminateCleanup else { return }
        didRunWillTerminateCleanup = true

        let apps = dependencies.appsVM.apps
        let stillRunningBundleIDs = Set(
            NSWorkspace.shared.runningApplications
                .filter { !$0.isTerminated }
                .compactMap(\.bundleIdentifier)
        )
        dependencies.runningAppsMonitor.shutdown()
        dependencies.keyCover.lockAllChainsSynchronously(excluding: stillRunningBundleIDs)
        dependencies.mitmCoordinator.prepareForHostTermination(apps: apps)
        dependencies.mcpCoordinator.prepareForHostTermination()
        dependencies.lumineCoordinator.prepareForHostTermination()
        for app in apps {
            if app.sessionDisableKeychain {
                app.settings.update { $0.playChain = true }
                app.sessionDisableKeychain = false
            }
            app.settings.flush()
        }
        _ = AppLaunchFingerprintStore.shared.flushSynchronously()
    }

    @objc func powerStateChanged(_ notification: Notification) {
        guard !ProcessInfo.isRunningUnitTests else { return }
        if ProcessInfo.processInfo.isLowPowerModeEnabled {
            Task { @MainActor in
                self.powerModal()
            }
        }
    }

    func powerModal() {
        guard !ProcessInfo.isRunningUnitTests else { return }
        if showLowPowerModeAlert {
            let startupAlerts = dependencies.startupAlerts
            Task { @MainActor in
                startupAlerts.enqueue(.lowPowerMode)
            }
        }
    }

    private func dedicatedMainWindow(in application: NSApplication) -> NSWindow? {
        application.windows.first(where: { window in
            guard window.canBecomeMain && !(window is NSPanel) else { return false }
            let identifier = window.identifier?.rawValue ?? ""
            return identifier == "main" || identifier.hasPrefix("main")
        })
    }

    private func activateWindow(_ window: NSWindow, in application: NSApplication) {
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        window.makeKeyAndOrderFront(nil)
        application.activate()
    }

    @discardableResult
    private func bringMainWindowToFront(in application: NSApplication) -> Bool {
        let primaryWindow = dedicatedMainWindow(in: application) ?? application.windows.first(where: { window in
            window.canBecomeMain && !(window is NSPanel)
        })
        guard let mainWindow = primaryWindow else {
            return false
        }
        activateWindow(mainWindow, in: application)
        return true
    }
}
