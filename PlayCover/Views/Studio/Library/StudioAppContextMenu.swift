//
//  StudioAppContextMenu.swift
//  PlayCover
//
//  Native 1.1 context menu for app cards and telemetry rows. Routes directly into the
//  App Stage tabs instead of Classic configuration sheets while preserving every action.
//

import SwiftUI

struct StudioAppContextMenu: View {
    @Environment(PlayCoverDependencies.self) private var dependencies
    @Environment(AppNavigationState.self) private var navState

    var app: PlayApp
    let shell: StudioShellState
    let onClearPreferences: (PlayApp) -> Void
    let onClearPlayChain: (PlayApp) -> Void

    var body: some View {
        Button(
            app.isRunning ? "action.quit" : "action.launch",
            systemImage: app.isRunning ? "stop.fill" : "play.fill"
        ) {
            Task {
                if app.isRunning {
                    await app.terminate()
                } else if !app.isBusy {
                    await app.launch()
                }
            }
        }
        .disabled(app.isBusy)
        if app.isRunning {
            Button("action.bringToFront", systemImage: "arrow.up.forward.app") {
                _ = app.activateRunningApplication()
            }
        }
        Button("action.launchSafeMode", systemImage: "shield.lefthalf.filled") {
            Task {
                if app.isRunning {
                    await app.restart(safeModeOneShot: true)
                } else if !app.isBusy {
                    await app.launch(safeModeOneShot: true)
                }
            }
        }
        .disabled(app.isBusy)
        Divider()
        Button("studio.drawer.openStage", systemImage: "play.rectangle") {
            shell.openStage(for: app, tab: StudioStageTabID.run, navState: navState)
        }
        Button("studio.stage.tab.performance", systemImage: "gauge.with.dots.needle.67percent") {
            shell.openStage(for: app, tab: StudioStageTabID.performance, navState: navState)
        }
        Button("studio.stage.tab.network", systemImage: "network.badge.shield.half.filled") {
            shell.openStage(for: app, tab: StudioStageTabID.network, navState: navState)
        }
        Button("playapp.settings", systemImage: "slider.horizontal.3") {
            shell.openStage(for: app, tab: StudioStageTabID.configure, navState: navState)
        }
        Button("playapp.keymap", systemImage: "keyboard") {
            shell.openStage(
                for: app,
                tab: StudioStageTabID.configure,
                section: StudioConfigureSection.input.rawValue,
                navState: navState
            )
        }
        Divider()
        Button("playapp.openCache", systemImage: "folder") { app.openAppCache() }
        Button("playapp.showInFinder", systemImage: "finder") { app.showInFinder() }
        Divider()
        maintenanceActions
        Divider()
        Button("playapp.delete", systemImage: "trash", role: .destructive) {
            guard !app.isRunning, !app.isBusy else { return }
            Task {
                let didUninstall = await Uninstaller.uninstallPopup(app, dependencies: dependencies)
                if didUninstall && navState.selectedAppID == app.id {
                    navState.selectedAppID = nil
                }
            }
        }
        .disabled(app.isRunning || app.isBusy)
    }

    @ViewBuilder
    private var maintenanceActions: some View {
        Button("playapp.clearCache", systemImage: "clear") {
            guard !app.isRunning, !app.isBusy else { return }
            Task { await Uninstaller.clearCachePopup(app, dependencies: dependencies) }
        }
        .disabled(app.isRunning || app.isBusy)
        Button("playapp.clearPreferences", systemImage: "clear") {
            guard !app.isRunning, !app.isBusy else { return }
            onClearPreferences(app)
        }
        .disabled(app.isRunning || app.isBusy)
        Button("playapp.clearPlayChain", systemImage: "clear") {
            guard !app.isRunning, !app.isBusy else { return }
            onClearPlayChain(app)
        }
        .disabled(app.isRunning || app.isBusy)
    }
}
