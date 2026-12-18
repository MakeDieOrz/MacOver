//
//  StudioAppCard.swift
//  PlayCover
//
//  Library card: identity, live status, device profile and pixel-load telemetry.
//

import MacOverVPhone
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

enum StudioContainerAppStatus {
    static func resolve(
        container: MCContainerRecord?,
        isAppBusy: Bool,
        isVPhoneInstalled: Bool
    ) -> (titleKey: String, tone: MCTone, systemImage: String) {
        if isAppBusy {
            return ("app.state.launching", .accent, "hourglass")
        }
        if !isVPhoneInstalled {
            return ("runtime.preflight.bundleMissing", .caution, "exclamationmark.triangle.fill")
        }
        guard let state = container?.state else {
            return ("containers.empty.title", .caution, "exclamationmark.triangle.fill")
        }
        switch state {
        case .running:
            return ("sidebar.runningBadge", .positive, "circle.fill")
        case .booting:
            return ("app.state.launching", .accent, "hourglass")
        case .stopping:
            return ("app.state.terminating", .caution, "hourglass")
        case .paused:
            return ("containers.action.pause", .caution, "pause.circle")
        case .failed:
            return ("containers.state.failed", .critical, "exclamationmark.triangle.fill")
        case .created, .stopped:
            return ("library.status.ready", .neutral, "shippingbox.fill")
        }
    }
}

private struct StudioCardHeader<Icon: View>: View {
    let title: String
    let bundleID: String
    let versionText: String
    @ViewBuilder let icon: Icon

    var body: some View {
        HStack(spacing: MCSpacing.medium) {
            icon
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: title)
                    .font(.headline)
                    .lineLimit(1)
                Text(verbatim: bundleID)
                    .font(MCTypography.tabular)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(verbatim: versionText)
                    .font(MCTypography.tabular)
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 0)
        }
    }
}

private struct StudioCardFooter<Actions: View>: View {
    let status: (titleKey: String, tone: MCTone, systemImage: String)
    let showActions: Bool
    @ViewBuilder let actions: Actions

    var body: some View {
        HStack(spacing: MCSpacing.xSmall) {
            MCStatusPill(status.titleKey, tone: status.tone, systemImage: status.systemImage, compact: true)
            Spacer(minLength: MCSpacing.xxSmall)
            if showActions {
                actions
            }
        }
        .frame(minHeight: 24)
    }
}

private struct StudioCardCircleButton: View {
    let systemImage: String
    let helpKey: String
    let tint: Color
    var disabled = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 24, height: 24)
                .mcInteractiveGlass(in: Circle(), fallbackFill: Color.primary.opacity(0.10))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .help(LocalizedStringKey(helpKey))
        .accessibilityLabel(Text(LocalizedStringKey(helpKey)))
    }
}

struct StudioAppCard: View {
    @Environment(\.appearsActive) private var appearsActive
    @Environment(AppNavigationState.self) private var navState
    @Environment(MCContainerRuntimeCoordinator.self) private var containerRuntime: MCContainerRuntimeCoordinator?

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
            StudioCardFooter(
                status: (status.titleKey, status.tone, status.systemImage),
                showActions: isHovered || isSelected || app.isBusy
            ) {
                actionButtons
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
        StudioCardHeader(
            title: app.name,
            bundleID: app.info.bundleIdentifier,
            versionText: "v\(app.info.bundleVersion)"
        ) {
            AppIconView(app: app, size: 52, cornerRadius: 12)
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
            if (containerRuntime?.isVPhoneInstalled == true)
                || !(containerRuntime?.installedApps.isEmpty ?? true) {
                Spacer(minLength: MCSpacing.xxSmall)
                MCStatusPill("library.runtime.native", tone: .neutral, systemImage: "macwindow", compact: true)
            }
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
                StudioCardCircleButton(
                    systemImage: app.isRunning ? "stop.fill" : "play.fill",
                    helpKey: app.isRunning ? "action.quit" : "action.launch",
                    tint: app.isRunning ? .red : .accentColor
                ) {
                    toggleRun()
                }
            }
            StudioCardCircleButton(
                systemImage: "slider.horizontal.3",
                helpKey: "action.configure",
                tint: .primary
            ) {
                shell.openWorkbench(for: app, tabID: ConfigPane.overview.rawValue, navState: navState)
            }
        }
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

struct StudioContainerAppCard: View {
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.locale) private var locale
    @Environment(MCContainerRuntimeCoordinator.self) private var runtime
    @Environment(AppsVM.self) private var appsVM: AppsVM?
    @Environment(AppNavigationState.self) private var navState

    let app: MCInstalledContainerAppRecord
    let container: MCContainerRecord?
    let shell: StudioShellState

    @State private var isHovered = false
    @State private var pendingUninstallRemoveContainer: Bool?
    @State private var containerIcon: NSImage?

    private var isContainerLive: Bool {
        guard let state = container?.state else { return false }
        return state == .running || state == .booting
    }

    private var isAppBusy: Bool {
        runtime.activeAppOperationIDs.contains(app.id)
    }

    private var statusInfo: (titleKey: String, tone: MCTone, systemImage: String) {
        StudioContainerAppStatus.resolve(
            container: container,
            isAppBusy: isAppBusy,
            isVPhoneInstalled: runtime.isVPhoneInstalled
        )
    }

    var body: some View {
        let status = statusInfo
        VStack(alignment: .leading, spacing: MCSpacing.medium) {
            identityRow
            containerRow
            runtimeRow
            StudioCardFooter(status: status, showActions: isHovered || isAppBusy) {
                actionButtons
            }
        }
        .padding(MCSpacing.medium)
        .frame(maxWidth: .infinity, alignment: .leading)
        .mcSurface(
            isHovered ? .floating : .raised,
            tone: isContainerLive ? .positive : nil,
            cornerRadius: MCRadius.card
        )
        .contentShape(RoundedRectangle(cornerRadius: MCRadius.card, style: .continuous))
        .onHover { hovering in
            withAnimation(.snappy(duration: 0.14)) { isHovered = hovering }
        }
        .gesture(TapGesture(count: 2).onEnded {
            launchApp()
        })
        .contextMenu {
            Button("action.launch", systemImage: "play.fill") {
                launchApp()
            }
            .disabled(!runtime.isVPhoneInstalled || runtime.isBusy)
            if isContainerLive {
                Button("containers.action.stop", systemImage: "stop.fill") {
                    Task { await runtime.terminateLibraryContainerApp(app) }
                }
                .disabled(!runtime.isVPhoneInstalled || runtime.isBusy)
                if !app.isDedicatedContainer {
                    Button("containers.action.stopContainer", systemImage: "power") {
                        Task { await runtime.stopContainer(id: app.containerID) }
                    }
                    .disabled(!runtime.isVPhoneInstalled || runtime.isBusy)
                }
            }
            Divider()
            Button("containers.action.detail", systemImage: "slider.horizontal.3") {
                openContainerConsole()
            }
            Divider()
            Button("action.uninstall", systemImage: "trash", role: .destructive) {
                pendingUninstallRemoveContainer = false
            }
            .disabled(!runtime.isVPhoneInstalled || runtime.isBusy)
            if app.isDedicatedContainer {
                Button(
                    "studio.library.containerApp.uninstallAndRemoveContainer",
                    systemImage: "trash.slash",
                    role: .destructive
                ) {
                    pendingUninstallRemoveContainer = true
                }
                .disabled(!runtime.isVPhoneInstalled || runtime.isBusy)
            }
        }
        .alert(
            "playapp.deleteConfirm",
            isPresented: Binding(
                get: { pendingUninstallRemoveContainer != nil },
                set: { if !$0 { pendingUninstallRemoveContainer = nil } }
            )
        ) {
            Button("button.Cancel", role: .cancel) {
                pendingUninstallRemoveContainer = nil
            }
            Button("action.uninstall", role: .destructive) {
                if let removeContainer = pendingUninstallRemoveContainer {
                    pendingUninstallRemoveContainer = nil
                    Task {
                        await runtime.uninstallLibraryContainerApp(app, removeDedicatedContainer: removeContainer)
                    }
                }
            }
        } message: {
            let key = (pendingUninstallRemoveContainer == true)
                ? "containers.confirm.uninstallAppAndRemoveContainer.message"
                : "containers.confirm.uninstallApp.message"
            Text(String(format: MCLocalizer.localized(key, locale: locale), app.name))
        }
    }

    private var identityRow: some View {
        StudioCardHeader(
            title: app.name,
            bundleID: app.bundleIdentifier,
            versionText: "v\(app.version ?? "-")"
        ) {
            iconBadge
        }
    }

    @ViewBuilder
    private var iconBadge: some View {
        let resolvedIcon = containerIcon ?? runtime.cachedIconImage(for: app)
        Group {
            if let nsImage = resolvedIcon {
                Image(nsImage: nsImage)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 52, height: 52)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else if let nativeMatch = appsVM?.apps.first(where: {
                $0.info.bundleIdentifier == app.bundleIdentifier
            }) {
                AppIconView(app: nativeMatch, size: 52, cornerRadius: 12)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [Color.accentColor.opacity(0.24), Color.accentColor.opacity(0.10)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                    Image(systemName: "shippingbox.fill")
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                }
                .frame(width: 52, height: 52)
            }
        }
        .task(id: app.id) {
            containerIcon = await runtime.loadIconImageIfNeeded(for: app)
        }
    }

    private var containerRow: some View {
        HStack(spacing: MCSpacing.xSmall) {
            Image(systemName: app.isDedicatedContainer ? "lock.shield.fill" : "shippingbox")
                .font(.caption)
                .foregroundStyle(app.isDedicatedContainer ? Color.accentColor : Color.secondary)
                .accessibilityHidden(true)
            Text(verbatim: "vphone (\(app.containerName))")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    private var runtimeRow: some View {
        HStack(spacing: MCSpacing.xSmall) {
            Text(
                app.isDedicatedContainer
                    ? "studio.library.installToContainer.modeDedicated"
                    : "studio.library.installToContainer.modeShared"
            )
            .font(MCTypography.eyebrow)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            Spacer(minLength: 0)
        }
    }

    private var actionButtons: some View {
        HStack(spacing: MCSpacing.xxSmall) {
            if isAppBusy {
                ProgressView().controlSize(.mini).frame(width: 24, height: 24)
            } else {
                StudioCardCircleButton(
                    systemImage: "play.fill",
                    helpKey: "action.launch",
                    tint: Color.accentColor,
                    disabled: !runtime.isVPhoneInstalled || runtime.isBusy
                ) {
                    launchApp()
                }
            }

            StudioCardCircleButton(
                systemImage: "slider.horizontal.3",
                helpKey: "containers.action.detail",
                tint: .primary
            ) {
                openContainerConsole()
            }
        }
    }

    private func launchApp() {
        guard !isAppBusy, !runtime.isBusy, runtime.isVPhoneInstalled else { return }
        Task(priority: .userInitiated) {
            await runtime.launchLibraryContainerApp(app)
        }
    }

    private func openContainerConsole() {
        runtime.selectedContainerID = app.containerID
        shell.navigate(to: .module(MCContainerRuntimeModule.moduleID), navState: navState)
    }
}
