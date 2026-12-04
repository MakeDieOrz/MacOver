//
//  StudioTelemetryTable.swift
//  PlayCover
//
//  Surge-style dense telemetry table: sortable, tabular metrics, keyboard navigable.
//

import SwiftUI

struct StudioTelemetryTable: View {
    @Environment(AppNavigationState.self) private var navState
    @Environment(PlayCoverDependencies.self) private var dependencies

    let apps: [PlayApp]
    let shell: StudioShellState
    let onClearPreferences: (PlayApp) -> Void
    let onClearPlayChain: (PlayApp) -> Void

    @State private var sortOrder: [KeyPathComparator<PlayApp>] = [
        KeyPathComparator(\PlayApp.sortRunningRank),
        KeyPathComparator(\PlayApp.sortName)
    ]

    private var sortedApps: [PlayApp] {
        apps.sorted(using: sortOrder)
    }

    var body: some View {
        @Bindable var navState = navState
        let dependencies = dependencies
        let telemetryStore = dependencies.telemetryStore
        Table(sortedApps, selection: $navState.selectedAppID, sortOrder: $sortOrder) {
            TableColumn("library.table.app", value: \.sortName) { app in
                HStack(spacing: MCSpacing.small) {
                    AppIconView(app: app, size: 24, cornerRadius: 6)
                        .environment(dependencies)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(app.name)
                            .fontWeight(.medium)
                            .lineLimit(1)
                        Text(verbatim: app.info.bundleIdentifier)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
            }
            .width(min: 150, ideal: 210)

            TableColumn("library.table.status", value: \.sortRunningRank) { app in
                let status = StudioAppStatus(app: app)
                MCStatusPill(status.titleKey, tone: status.tone, systemImage: status.systemImage, compact: true)
            }
            .width(min: 84, ideal: 104, max: 140)

            TableColumn("library.table.version", value: \.sortVersion) { app in
                Text(verbatim: app.info.bundleVersion)
                    .font(MCTypography.tabular)
                    .foregroundStyle(.secondary)
            }
            .width(min: 52, ideal: 64, max: 90)

            TableColumn("library.table.pixelLoad", value: \.sortPixelRatio) { app in
                let ratio = app.pixelBudgetRatioCached
                HStack(spacing: MCSpacing.xSmall) {
                    MCMeterBar(value: ratio, tone: StudioAppStatus.loadTone(ratio), height: 4)
                        .frame(width: 44)
                    Text(verbatim: String(format: "%3.0f%%", ratio * 100))
                        .font(MCTypography.tabular)
                        .foregroundStyle(.secondary)
                }
            }
            .width(min: 90, ideal: 104, max: 130)

            TableColumn("library.table.device", value: \.sortDevice) { app in
                HStack(spacing: 4) {
                    if app.strictEmulationModeCached {
                        Image(systemName: "lock.shield.fill")
                            .font(.caption)
                            .foregroundStyle(Color.accentColor)
                            .help("strict.banner.title")
                            .accessibilityLabel(Text("strict.banner.title"))
                    }
                    Text(DeviceProfileOption.displayName(for: app.effectiveIOSDeviceModelCached))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .width(min: 110, ideal: 165)

            TableColumn("studio.table.live") { app in
                if let snap = telemetryStore.snapshot(for: app.info.bundleIdentifier),
                   let t0 = snap.tier0 {
                    let fps = (snap.tier1?.presentedFps ?? 0) > 0
                        ? String(format: "%.0f FPS · ", snap.tier1?.presentedFps ?? 0)
                        : ""
                    let cpuText = String(format: "%.0f%%", t0.cpuPercent)
                    let memText = MCTelemetryFormatter.bytes(t0.physFootprintBytes)
                    Text(verbatim: "\(fps)\(cpuText) · \(memText)")
                        .font(MCTypography.captionMono)
                        .lineLimit(1)
                } else {
                    Text(verbatim: "—")
                        .font(MCTypography.captionMono)
                        .foregroundStyle(.secondary)
                }
            }
            .width(min: 120, ideal: 155)

            TableColumn("studio.table.shieldNet") { app in
                if let snap = telemetryStore.snapshot(for: app.info.bundleIdentifier) {
                    let rate = (snap.network?.rxBytesPerSec ?? 0) + (snap.network?.txBytesPerSec ?? 0)
                    let shieldText = MCTelemetryFormatter.compactCount(snap.totalShieldHits)
                    Text(verbatim: "\(shieldText) · \(MCTelemetryFormatter.rate(rate))")
                        .font(MCTypography.captionMono)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    Text(verbatim: "—")
                        .font(MCTypography.captionMono)
                        .foregroundStyle(.secondary)
                }
            }
            .width(min: 100, ideal: 135)
        }
        .tableStyle(.inset(alternatesRowBackgrounds: true))
        .contextMenu(forSelectionType: PlayApp.ID.self) { selectedIDs in
            if let firstID = selectedIDs.first, let target = apps.first(where: { $0.id == firstID }) {
                StudioAppContextMenu(
                    app: target,
                    shell: shell,
                    onClearPreferences: onClearPreferences,
                    onClearPlayChain: onClearPlayChain
                )
                .environment(dependencies)
                .environment(navState)
            }
        } primaryAction: { selectedIDs in
            guard let firstID = selectedIDs.first,
                  let target = apps.first(where: { $0.id == firstID }) else { return }
            if target.isRunning, target.activateRunningApplication() { return }
            guard !target.isBusy else { return }
            Task(priority: .userInitiated) { await target.launch() }
        }
    }
}
