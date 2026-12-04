//
//  StudioPluginCards.swift
//  PlayCover
//
//  PlayTools injection, custom plugins, automation bridge and safe mode.
//

import SwiftUI

struct StudioPluginCards: View {
    @Environment(AppsVM.self) private var appsVM

    var app: PlayApp
    @Binding var hasPlayTools: Bool
    @Binding var blockingTask: StudioBlockingTask

    @AppStorage("settings.customPluginsWarningShown") private var hasShownPluginWarning = false
    @State private var userDylibs: [URL] = []
    @State private var showPluginWarning = false
    @State private var showRemoveConfirm = false

    private var isActiveOrBusy: Bool { app.isRunning || app.isBusy }

    var body: some View {
        MCMasonryLayout(minColumnWidth: 320) {
            playToolsCard
            pluginsCard
            bridgeCard
            safeModeCard
        }
        .task(id: app.url) { reloadDylibs() }
        .alert("settings.customPlugins.warningTitle", isPresented: $showPluginWarning) {
            Button("button.Cancel", role: .cancel) {}
            Button("settings.customPlugins.warningConfirm", role: .destructive) {
                hasShownPluginWarning = true
                addDylib()
            }
        } message: {
            Text("settings.customPlugins.warningMessage")
        }
        .alert("confirm.removePlayTools.title", isPresented: $showRemoveConfirm) {
            Button("button.Cancel", role: .cancel) {}
            Button("settings.removePlayTools", role: .destructive) { togglePlayTools() }
        }
    }

    private var playToolsCard: some View {
        let isBusy = blockingTask == .playTools
        return MCSettingCard(
            titleKey: "studio.plugins.playTools",
            systemImage: "cpu",
            tone: hasPlayTools ? .positive : .caution
        ) {
            if isActiveOrBusy {
                runningLockNote
            }
            MCSettingRow("settings.info.playTools") {
                MCStatusPill(hasPlayTools ? "button.Yes" : "button.No", tone: hasPlayTools ? .positive : .caution)
            }
            MCRowDivider()
            HStack {
                Spacer(minLength: 0)
                Button {
                    if hasPlayTools {
                        showRemoveConfirm = true
                    } else {
                        togglePlayTools()
                    }
                } label: {
                    if isBusy {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(hasPlayTools ? "settings.removePlayTools" : "alert.install.injectPlayTools")
                    }
                }
                .buttonStyle(.mcProminent(tint: hasPlayTools ? .red : .accentColor))
                .disabled(isBusy || isActiveOrBusy)
            }
            .padding(.top, MCSpacing.small)
        }
    }

    private var pluginsCard: some View {
        MCSettingCard(titleKey: "settings.customPlugins.title", systemImage: "puzzlepiece.extension") {
            if userDylibs.isEmpty {
                MCNoteRow("settings.customPlugins.empty")
            } else {
                ForEach(userDylibs, id: \.self) { dylib in
                    HStack(spacing: MCSpacing.small) {
                        Image(systemName: "shippingbox")
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        Text(verbatim: dylib.lastPathComponent)
                            .font(MCTypography.captionMono)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        Button(role: .destructive) {
                            removeDylib(dylib)
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                        .disabled(isActiveOrBusy || blockingTask != .none)
                        .accessibilityLabel(Text(verbatim: dylib.lastPathComponent))
                    }
                    .padding(.vertical, MCSpacing.xSmall)
                    MCRowDivider()
                }
            }
            HStack {
                Spacer(minLength: 0)
                Button {
                    if hasShownPluginWarning {
                        addDylib()
                    } else {
                        showPluginWarning = true
                    }
                } label: {
                    Label("settings.customPlugins.add", systemImage: "plus")
                }
                .buttonStyle(.mcSecondary)
                .disabled(!hasPlayTools || isActiveOrBusy || blockingTask != .none)
            }
            .padding(.top, MCSpacing.small)
        }
    }

    private var bridgeCard: some View {
        MCSettingCard(
            titleKey: "settings.plugins.automationBridge",
            subtitleKey: "settings.plugins.automationBridgeNote",
            systemImage: "point.3.filled.connected.trianglepath.dotted"
        ) {
            MCToggleRow(
                titleKey: "settings.plugins.enableAutomationBridge",
                isOn: Binding(
                    get: { app.settings.settings.enableAutomationBridge },
                    set: { enabled in app.settings.update { $0.enableAutomationBridge = enabled } }
                ),
                requiresRestart: true,
                isLocked: !hasPlayTools
            )
        }
    }

    private var safeModeCard: some View {
        MCSettingCard(
            titleKey: "action.launchSafeMode",
            subtitleKey: "plugins.safeModeDesc",
            systemImage: "shield.lefthalf.filled"
        ) {
            HStack {
                Spacer(minLength: 0)
                Button {
                    Task {
                        if app.isRunning {
                            await app.restart(safeModeOneShot: true)
                        } else if !app.isBusy {
                            await app.launch(safeModeOneShot: true)
                        }
                    }
                } label: {
                    Label("action.launchSafeMode", systemImage: "shield.lefthalf.filled")
                }
                .buttonStyle(.mcSecondary)
                .disabled(app.isBusy)
            }
        }
    }

    private var runningLockNote: some View {
        MCNoteRow(text: Text("config.runningLock.pluginsNote"), tone: .caution) {
            if app.isRunning {
                Button("action.quit", role: .destructive) {
                    Task {
                        guard app.isRunning, !app.isBusy else { return }
                        await app.terminate()
                    }
                }
                .controlSize(.small)
            }
        }
    }

    private func reloadDylibs() {
        userDylibs = PlayTools.userDylibs(bundleIdentifier: app.info.bundleIdentifier)
    }

    private func addDylib() {
        guard !isActiveOrBusy, blockingTask == .none else { return }
        NSOpenPanel.selectDylib { result in
            guard case .success(let url) = result else { return }
            Task { @MainActor in
                guard !app.isRunning, !app.isBusy, blockingTask == .none else { return }
                let bundleID = app.info.bundleIdentifier
                let executable = app.executable
                await Task.detached(priority: .userInitiated) {
                    do {
                        try PlayTools.addUserDylib(at: url, bundleIdentifier: bundleID, appExecutable: executable)
                    } catch {
                        PlayCoverDiagnostics.reportError(error)
                    }
                }.value
                reloadDylibs()
            }
        }
    }

    private func removeDylib(_ url: URL) {
        guard !isActiveOrBusy, blockingTask == .none else { return }
        let name = url.lastPathComponent
        let bundleID = app.info.bundleIdentifier
        let executable = app.executable
        Task {
            await Task.detached(priority: .userInitiated) {
                do {
                    try PlayTools.removeUserDylib(named: name, bundleIdentifier: bundleID, appExecutable: executable)
                } catch {
                    PlayCoverDiagnostics.reportError(error)
                }
            }.value
            reloadDylibs()
        }
    }

    private func togglePlayTools() {
        guard !isActiveOrBusy, blockingTask == .none else { return }
        blockingTask = .playTools
        let executable = app.executable
        let bundleURL = app.url
        let bundleID = app.info.bundleIdentifier
        let manifestURL = bundleID.isEmpty ? nil : app.svcPatchManifestURL
        let installed = hasPlayTools
        Task {
            let updated = await Task.detached(priority: .userInitiated) { () -> Bool in
                if installed {
                    await PlayTools.removeFromApp(
                        executable,
                        appBundleURL: bundleURL,
                        bundleIdentifier: bundleID,
                        svcManifestURL: manifestURL
                    )
                } else {
                    do {
                        try await PlayTools.installInIPA(executable)
                    } catch {
                        PlayCoverDiagnostics.reportError(error)
                    }
                }
                return (try? PlayTools.installedInExec(atURL: executable)) ?? installed
            }.value
            app.hasPlayToolsCached = updated
            hasPlayTools = updated
            blockingTask = .none
            appsVM.fetchApps()
        }
    }
}
