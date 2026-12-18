//
//  StudioRunningAppsRack.swift
//  PlayCover
//
//  Live rack of running apps (Overview + pinned row in the Library).
//

import SwiftUI

struct StudioRunningAppsRack: View {
    @Environment(AppsVM.self) private var appsVM

    let shell: StudioShellState
    var showsEmptyState = true

    private var runningApps: [PlayApp] {
        appsVM.apps.filter { $0.isRunning || $0.isBusy }
    }

    var body: some View {
        if runningApps.isEmpty {
            if showsEmptyState {
                HStack(spacing: MCSpacing.small) {
                    Image(systemName: "moon.zzz")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text("studio.running.empty")
                        .font(MCTypography.body)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
                .padding(MCSpacing.medium)
                .mcSurface(.sunken, cornerRadius: MCRadius.tile)
            }
        } else {
            ScrollView(.horizontal) {
                HStack(spacing: MCSpacing.small) {
                    ForEach(runningApps) { app in
                        StudioRunningAppChip(app: app, shell: shell)
                    }
                }
                .padding(.vertical, MCSpacing.xxSmall)
            }
            .scrollIndicators(.never)
        }
    }
}

struct StudioRunningAppChip: View {
    @Environment(AppNavigationState.self) private var navState
    @Environment(PlayCoverDependencies.self) private var dependencies

    var app: PlayApp
    let shell: StudioShellState

    private var statusKey: String {
        switch app.runState {
        case .preparing(let stage): return stage.localizationKey
        case .launching: return "app.state.launching"
        case .terminating: return "app.state.terminating"
        case .running(let isActive): return isActive ? "app.state.runningActive" : "sidebar.runningBadge"
        case .idle: return "library.status.ready"
        }
    }

    private var telemetryLine: String? {
        guard let snap = dependencies.telemetryStore.channel(for: app.info.bundleIdentifier).snapshot else {
            return nil
        }
        var parts: [String] = []
        if let fps = snap.tier1?.presentedFps, fps > 0 {
            parts.append(String(format: "%.0f FPS", fps))
        }
        if let t0 = snap.tier0 {
            parts.append(String(format: "%.0f%% CPU", t0.cpuPercent))
            parts.append(MCTelemetryFormatter.bytes(t0.physFootprintBytes))
        }
        if snap.totalShieldHits > 0 {
            parts.append("S:\(MCTelemetryFormatter.compactCount(snap.totalShieldHits))")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    var body: some View {
        HStack(spacing: MCSpacing.small) {
            AppIconView(app: app, size: 34, cornerRadius: 8)
            VStack(alignment: .leading, spacing: 2) {
                Text(app.name)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                MCStatusPill(statusKey, tone: app.isRunning ? .positive : .accent, compact: true)
                if let telemetryLine {
                    Text(verbatim: telemetryLine)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: 185, alignment: .leading)
            HStack(spacing: MCSpacing.xxSmall) {
                if app.isRunning {
                    rackButton("arrow.up.forward.app", help: "action.bringToFront") {
                        _ = app.activateRunningApplication()
                    }
                }
                rackButton("slider.horizontal.3", help: "action.configure") {
                    shell.openWorkbench(for: app, tabID: ConfigPane.overview.rawValue, navState: navState)
                }
                rackButton("stop.fill", help: "action.quit", tint: .red) {
                    Task { await app.terminate() }
                }
                .disabled(app.isTerminating)
            }
        }
        .padding(.horizontal, MCSpacing.medium)
        .padding(.vertical, MCSpacing.small)
        .mcSurface(.raised, tone: .positive, cornerRadius: MCRadius.tile)
        .contentShape(RoundedRectangle(cornerRadius: MCRadius.tile, style: .continuous))
        .onTapGesture {
            navState.selectedAppID = app.id
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(app.name))
    }

    private func rackButton(
        _ systemImage: String,
        help: String,
        tint: Color = .primary,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 24, height: 24)
                .mcInteractiveGlass(in: Circle(), fallbackFill: Color.primary.opacity(0.10))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(LocalizedStringKey(help))
        .accessibilityLabel(Text(LocalizedStringKey(help)))
    }
}
