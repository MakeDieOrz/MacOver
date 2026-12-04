//
//  StudioAppCard.swift
//  PlayCover
//
//  Library card: identity, live status, device profile and pixel-load telemetry.
//

import SwiftUI

/// Maps a PlayApp's live state into design-system status semantics.
struct StudioAppStatus {
    let titleKey: String
    let tone: MCTone
    let systemImage: String

    init(app: PlayApp) {
        switch app.runState {
        case .preparing(let stage):
            self.init(titleKey: stage.localizationKey, tone: .accent, systemImage: "hourglass")
        case .launching:
            self.init(titleKey: "app.state.launching", tone: .accent, systemImage: "hourglass")
        case .terminating:
            self.init(titleKey: "app.state.terminating", tone: .caution, systemImage: "hourglass")
        case .running(let isActive):
            self.init(
                titleKey: isActive ? "app.state.runningActive" : "sidebar.runningBadge",
                tone: .positive,
                systemImage: "circle.fill"
            )
        case .idle:
            if app.hasPlayToolsCached {
                self.init(titleKey: "library.status.ready", tone: .neutral, systemImage: "checkmark")
            } else {
                self.init(
                    titleKey: "library.status.noPlayTools",
                    tone: .caution,
                    systemImage: "exclamationmark.triangle.fill"
                )
            }
        }
    }

    private init(titleKey: String, tone: MCTone, systemImage: String) {
        self.titleKey = titleKey
        self.tone = tone
        self.systemImage = systemImage
    }

    static func loadTone(_ ratio: Double) -> MCTone {
        if ratio >= 1 { return .critical }
        if ratio >= 0.75 { return .caution }
        return .positive
    }
}

struct StudioAppCard: View {
    @Environment(\.appearsActive) private var appearsActive
    @Environment(AppNavigationState.self) private var navState

    var app: PlayApp
    let isSelected: Bool
    let shell: StudioShellState
    let onClearPreferences: (PlayApp) -> Void
    let onClearPlayChain: (PlayApp) -> Void

    @State private var isHovered = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let status = StudioAppStatus(app: app)
        VStack(alignment: .leading, spacing: MCSpacing.medium) {
            identityRow
            deviceRow
            loadRow
            HStack(spacing: MCSpacing.xSmall) {
                MCStatusPill(status.titleKey, tone: status.tone, systemImage: status.systemImage, compact: true)
                Spacer(minLength: MCSpacing.xxSmall)
                actionButtons
                    .opacity(isHovered || isSelected || app.isBusy ? 1 : 0)
                    .allowsHitTesting(isHovered || isSelected || app.isBusy)
            }
        }
        .padding(MCSpacing.medium)
        .frame(maxWidth: .infinity, alignment: .leading)
        .mcSurface(
            isHovered ? .floating : .raised,
            tone: app.isRunning ? .positive : nil,
            cornerRadius: MCRadius.card,
            isSelected: isSelected && appearsActive
        )
        .contentShape(RoundedRectangle(cornerRadius: MCRadius.card, style: .continuous))
        .focusable(isSelected)
        .focused($isFocused)
        .focusEffectDisabled()
        .onKeyPress(.return) {
            launchOrActivate()
            return .handled
        }
        .onHover { hovering in
            withAnimation(.snappy(duration: 0.14)) { isHovered = hovering }
        }
        .animation(.snappy(duration: 0.18), value: app.runState)
        .gesture(TapGesture(count: 2).onEnded {
            navState.selectedAppID = app.id
            launchOrActivate()
        })
        .simultaneousGesture(TapGesture().onEnded {
            navState.selectedAppID = app.id
            DispatchQueue.main.async { isFocused = true }
        })
        .contextMenu {
            StudioAppContextMenu(
                app: app,
                shell: shell,
                onClearPreferences: onClearPreferences,
                onClearPlayChain: onClearPlayChain
            )
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(app.name))
        .accessibilityValue(Text(LocalizedStringKey(status.titleKey)))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { navState.selectedAppID = app.id }
        .accessibilityAction(named: Text(app.isRunning ? "action.quit" : "action.launch")) {
            toggleRun()
        }
        .accessibilityAction(named: Text("action.configure")) {
            shell.openWorkbench(for: app, tabID: ConfigPane.overview.rawValue, navState: navState)
        }
    }

    private var identityRow: some View {
        HStack(spacing: MCSpacing.medium) {
            AppIconView(app: app, size: 52, cornerRadius: 12)
            VStack(alignment: .leading, spacing: 2) {
                Text(app.name)
                    .font(.headline)
                    .lineLimit(1)
                Text(verbatim: app.info.bundleIdentifier)
                    .font(MCTypography.tabular)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(verbatim: "v\(app.info.bundleVersion)")
                    .font(MCTypography.tabular)
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 0)
        }
    }

    private var deviceRow: some View {
        HStack(spacing: MCSpacing.xSmall) {
            Image(systemName: app.strictEmulationModeCached ? "lock.shield.fill" : "ipad.landscape")
                .font(.caption)
                .foregroundStyle(app.strictEmulationModeCached ? Color.accentColor : Color.secondary)
                .accessibilityHidden(true)
            Text(DeviceProfileOption.displayName(for: app.effectiveIOSDeviceModelCached))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    private var loadRow: some View {
        let ratio = app.pixelBudgetRatioCached
        return HStack(spacing: MCSpacing.small) {
            Text("library.table.pixelLoad")
                .font(MCTypography.eyebrow)
                .textCase(.uppercase)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize()
            MCMeterBar(value: ratio, tone: StudioAppStatus.loadTone(ratio))
            Text(verbatim: String(format: "%3.0f%%", ratio * 100))
                .font(MCTypography.tabularStrong)
                .foregroundStyle(.secondary)
                .fixedSize()
        }
    }

    private var actionButtons: some View {
        HStack(spacing: MCSpacing.xxSmall) {
            if app.isBusy {
                ProgressView().controlSize(.mini).frame(width: 24, height: 24)
            } else {
                cardButton(app.isRunning ? "stop.fill" : "play.fill",
                           help: app.isRunning ? "action.quit" : "action.launch",
                           tint: app.isRunning ? .red : .accentColor) {
                    toggleRun()
                }
            }
            cardButton("slider.horizontal.3", help: "action.configure", tint: .primary) {
                shell.openWorkbench(for: app, tabID: ConfigPane.overview.rawValue, navState: navState)
            }
        }
    }

    private func cardButton(
        _ systemImage: String,
        help: String,
        tint: Color,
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

    private func toggleRun() {
        Task(priority: .userInitiated) {
            if app.isRunning {
                await app.terminate()
            } else if !app.isBusy {
                await app.launch()
            }
        }
    }

    private func launchOrActivate() {
        if app.isRunning, app.activateRunningApplication() { return }
        Task(priority: .userInitiated) {
            if !app.isBusy { await app.launch() }
        }
    }
}
