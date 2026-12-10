//
//  StudioShellChrome.swift
//  PlayCover
//
//  Window-level behaviors for the MacOver 1.1 Studio shell: IPA drop/import, toasts,
//  signing & KeyCover sheets, alert host, integrity and startup alerts, deferred startup.
//

import Darwin
import SwiftUI

enum LaunchBreadcrumbCleaner {
    /// Unlinks `.launching_in_progress` only after verifying `containerRoot` and every
    /// container subdirectory (`Data/Library/Caches/app.makedie.PlayTools`) are real
    /// non-symlink directories at the kernel descriptor level.
    static func removeLaunchingBreadcrumb(atPath path: String) {
        let url = URL(fileURLWithPath: path).standardizedFileURL
        let fileName = url.lastPathComponent
        guard fileName == ".launching_in_progress" else { return }

        let expectedSuffix = ["Data", "Library", "Caches", "app.makedie.PlayTools", ".launching_in_progress"]
        let components = url.pathComponents
        guard components.count > expectedSuffix.count,
              Array(components.suffix(expectedSuffix.count)) == expectedSuffix else {
            return
        }

        let containerRootURL = url
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()

        var currentFD = open(containerRootURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard currentFD >= 0 else { return }
        defer {
            if currentFD >= 0 {
                close(currentFD)
            }
        }

        for dirName in ["Data", "Library", "Caches", "app.makedie.PlayTools"] {
            let nextFD = openat(currentFD, dirName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            close(currentFD)
            currentFD = nextFD
            guard currentFD >= 0 else { return }
        }

        _ = unlinkat(currentFD, fileName, 0)
    }
}

enum StudioIPAInstaller {
    static func canStartInstall(_ dependencies: PlayCoverDependencies) -> Bool {
        guard !dependencies.installVM.inProgress else {
            PlayCoverDiagnostics.reportError(PlayCoverError.waitInstallation)
            return false
        }
        guard !dependencies.downloadVM.inProgress else {
            PlayCoverDiagnostics.reportError(PlayCoverError.waitDownload)
            return false
        }
        return true
    }

    static func selectAndInstall(_ dependencies: PlayCoverDependencies) {
        guard canStartInstall(dependencies) else { return }
        NSOpenPanel.selectIPA { result in
            if case .success(let url) = result {
                install(url, dependencies: dependencies)
            }
        }
    }

    static func handleDrop(_ urls: [URL], dependencies: PlayCoverDependencies) -> Bool {
        guard let url = urls.first, canStartInstall(dependencies) else { return false }
        guard url.pathExtension.lowercased() == "ipa" else {
            PlayCoverDiagnostics.showToast(
                toastType: .error,
                toastDetails: NSLocalizedString("alert.wrongFileType.subtitle", comment: "")
            )
            return false
        }
        install(url, dependencies: dependencies)
        return true
    }

    static func install(_ url: URL, dependencies: PlayCoverDependencies) {
        Installer.install(ipaUrl: url, export: false, dependencies: dependencies) { finalURL in
            Task { @MainActor in
                dependencies.appsVM.fetchApps()
                if finalURL != nil {
                    dependencies.notifyService.notify(
                        NSLocalizedString("notification.appInstalled", comment: ""),
                        NSLocalizedString("notification.appInstalled.message", comment: "")
                    )
                }
            }
        }
    }
}

struct StudioShellChrome: ViewModifier {
    @Environment(PlayCoverDependencies.self) private var dependencies
    @Environment(AppsVM.self) private var appsVM
    @Environment(AppIntegrity.self) private var integrity
    @Environment(AlertPresenter.self) private var alertPresenter
    @Environment(KeyCoverObservable.self) private var keyCoverObserved
    @Environment(StartupAlertCenter.self) private var startupAlerts
    @Environment(URLObservable.self) private var urlObserved
    @Environment(AppNavigationState.self) private var navState
    @Environment(UpdaterViewModel.self) private var updaterViewModel: UpdaterViewModel?

    let shell: StudioShellState
    let autoFetchOnAppear: Bool

    @State private var dropTargeted = false

    func body(content: Content) -> some View {
        @Bindable var navState = navState
        @Bindable var integrity = integrity
        @Bindable var keyCoverObserved = keyCoverObserved
        @Bindable var startupAlerts = startupAlerts
        content
            .overlay(alignment: .bottom) { GlassToastStack() }
            .overlay {
                if dropTargeted { StudioDropTargetOverlay() }
            }
            .dropDestination(for: URL.self) { urls, _ in
                StudioIPAInstaller.handleDrop(urls, dependencies: dependencies)
            } isTargeted: { targeted in
                dropTargeted = targeted
            }
            .onAppear {
                shell.adopt(from: navState)
                if urlObserved.type == .source {
                    shell.navigate(to: .store(nil), navState: navState)
                }
                consumeOpenSettingsIfNeeded()
                if autoFetchOnAppear { appsVM.fetchAppsIfNeeded() }
            }
            .task {
                guard autoFetchOnAppear else { return }
                await dependencies.performDeferredStartupTasks()
            }
            .onChange(of: urlObserved.action) {
                if urlObserved.type == .source {
                    shell.navigate(to: .store(nil), navState: navState)
                }
            }
            .onChange(of: navState.pendingImportIPATrigger) { _, trigger in
                guard trigger != nil else { return }
                StudioIPAInstaller.selectAndInstall(dependencies)
            }
            .onChange(of: navState.pendingOpenSettingsTrigger) { _, _ in
                consumeOpenSettingsIfNeeded()
            }
            .background(runtimeSetupSheetHost)
            .background(installContainerSheetHost)
            .background(keyCoverSheetHost)
            .background(updateSheetHost)
            .background(alertSheetHost)
            .alert("alert.moveAppToApplications.title", isPresented: $integrity.integrityOff) {
                Button("alert.moveAppToApplications.move", role: .cancel) {
                    integrity.moveToApps()
                }
                .keyboardShortcut(.defaultAction)
            } message: {
                Text("alert.moveAppToApplications.subtitle")
            }
            .alert(item: $startupAlerts.activeAlert) { alertItem in
                StudioStartupAlertFactory(dependencies: dependencies, startupAlerts: startupAlerts)
                    .alert(for: alertItem)
            }
    }

    private func consumeOpenSettingsIfNeeded() {
        guard navState.pendingOpenSettingsTrigger != nil else { return }
        navState.pendingOpenSettingsTrigger = nil
        if let rawCategory = navState.pendingSettingsCategory,
           let parsed = StudioSettingsCategory(rawValue: rawCategory) {
            shell.settingsCategory = parsed
        }
        navState.pendingSettingsCategory = nil
        shell.navigate(to: .settings, navState: navState)
    }

    private var installContainerSheetHost: some View {
        @Bindable var navState = navState
        return Color.clear.sheet(isPresented: $navState.isInstallContainerIPASheetShown) {
            MCInstallToContainerSheet(
                isPresented: $navState.isInstallContainerIPASheetShown,
                onOpenContainers: {
                    shell.navigate(to: .module(MCContainerRuntimeModule.moduleID), navState: navState)
                },
                onInstalled: {
                    shell.navigate(to: .library, navState: navState)
                }
            )
        }
    }

    private var runtimeSetupSheetHost: some View {
        @Bindable var navState = navState
        return Color.clear.sheet(isPresented: $navState.isRuntimeSetupShown) {
            MCHostPreflightView(isPresented: $navState.isRuntimeSetupShown)
        }
    }

    private var keyCoverSheetHost: some View {
        @Bindable var keyCoverObserved = keyCoverObserved
        return Color.clear.sheet(isPresented: $keyCoverObserved.isKeyCoverUnlockingPromptShown) {
            KeyCoverUnlockingPrompt()
                .environment(dependencies)
                .environment(keyCoverObserved)
        }
    }

    private var updateSheetHost: some View {
        let blocked = !(updaterViewModel?.isHomebrewUpdating ?? false) && (
            navState.isRuntimeSetupShown
                || navState.isInstallContainerIPASheetShown
                || keyCoverObserved.isKeyCoverUnlockingPromptShown
                || alertPresenter.activeRequest != nil
        )
        return Color.clear.sheet(
            isPresented: Binding(
                get: {
                    UpdaterViewModel.shouldPresentGitHubUpdateSheet(
                        showPrompt: updaterViewModel?.showGitHubUpdatePrompt ?? false,
                        target: updaterViewModel?.githubUpdatePresentationTarget ?? .mainWindow,
                        host: .mainWindow,
                        hasBlockingSheet: blocked
                    )
                },
                set: { newValue in
                    if !newValue {
                        updaterViewModel?.dismissGitHubUpdatePrompt()
                    }
                }
            )
        ) {
            if let updaterViewModel {
                GitHubUpdateSheet(updaterViewModel: updaterViewModel)
            }
        }
    }

    private var alertSheetHost: some View {
        Color.clear.sheet(
            item: Binding(
                get: { alertPresenter.activeRequest },
                set: { newValue in
                    if newValue == nil, let prev = alertPresenter.activeRequest {
                        alertPresenter.handleDismissed(requestID: prev.id)
                    }
                }
            )
        ) { request in
            PlayCoverAlertSheet(request: request) { response in
                alertPresenter.resolveActive(with: response)
            }
        }
    }
}

/// Mirrors Classic's startup alerts so both shells behave identically.
struct StudioStartupAlertFactory {
    let dependencies: PlayCoverDependencies
    let startupAlerts: StartupAlertCenter

    func alert(for item: StartupAlertItem) -> Alert {
        switch item {
        case .lowPowerMode:
            return Alert(
                title: Text("alert.power.title"),
                message: Text("alert.power.subtitle"),
                primaryButton: .default(Text("button.OK")) { startupAlerts.dismissCurrent() },
                secondaryButton: .cancel(Text("alert.supression")) {
                    UserDefaults.standard.set(false, forKey: "ShowLowPowerModeAlert")
                    startupAlerts.dismissCurrent()
                }
            )
        case let .audioSampleRate(deviceID, _):
            return Alert(
                title: Text("soundAlert.messageText"),
                message: Text("soundAlert.informativeText"),
                primaryButton: .default(Text("button.OK")) {
                    dependencies.soundDeviceService.applyDefaultSampleRate(for: deviceID)
                    startupAlerts.dismissCurrent()
                },
                secondaryButton: .cancel(Text("button.Cancel")) { startupAlerts.dismissCurrent() }
            )
        case let .safeModeActivated(appName, _, breadcrumbPath):
            return Alert(
                title: Text(String(format: NSLocalizedString("safeMode.alert.title", comment: ""), appName)),
                message: Text(String(format: NSLocalizedString("safeMode.alert.message", comment: ""), appName)),
                primaryButton: .default(Text("button.OK")) { startupAlerts.dismissCurrent() },
                secondaryButton: .destructive(Text("safeMode.alert.clear")) {
                    LaunchBreadcrumbCleaner.removeLaunchingBreadcrumb(atPath: breadcrumbPath)
                    startupAlerts.dismissCurrent()
                }
            )
        }
    }
}
