//
//  StudioAppControls.swift
//  PlayCover
//
//  Reusable 1.1 app controls shared by the drawer Quick Look and the App Stage:
//  launch control, live strip, restart list, quick toggles, presets, default keymap.
//

import PlayCoverCore
import PlayCoverTelemetry
import SwiftUI

/// Primary launch / quit control with live state and a secondary actions menu.
struct StudioLaunchControl: View {
    @Environment(PlayCoverDependencies.self) private var dependencies

    var app: PlayApp
    var isProminent = true

    var body: some View {
        HStack(spacing: MCSpacing.xSmall) {
            Button {
                Task(priority: .userInitiated) {
                    if app.isRunning {
                        await app.terminate()
                    } else if !app.isBusy {
                        await app.launch()
                    }
                }
            } label: {
                primaryLabel
                    .frame(maxWidth: isProminent ? .infinity : nil)
            }
            .buttonStyle(.mcProminent(tint: app.isRunning || app.isTerminating ? .red : .accentColor))
            .disabled(app.isBusy)
            .accessibilityIdentifier("app.launch")

            Menu {
                if app.isRunning {
                    Button("action.bringToFront", systemImage: "arrow.up.forward.app") {
                        _ = app.activateRunningApplication()
                    }
                    Button("action.restart", systemImage: "arrow.clockwise") {
                        Task { await app.restart() }
                    }
                }
                Button(
                    app.isRunning ? "action.restartSafeMode" : "action.launchSafeMode",
                    systemImage: "shield.lefthalf.filled"
                ) {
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
                Button("playapp.openCache", systemImage: "folder") { app.openAppCache() }
                Button("playapp.showInFinder", systemImage: "finder") { app.showInFinder() }
                Button("menubar.log.copy", systemImage: "doc.on.doc") {
                    dependencies.log.logdata.copyToClipBoard()
                    dependencies.toastVM.showToast(
                        toastType: .notice,
                        toastDetails: NSLocalizedString("toast.logsCopied", comment: "")
                    )
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.callout.weight(.semibold))
                    .frame(width: 34, height: 32)
                    .mcInteractiveGlass(in: Capsule(), fallbackFill: Color.primary.opacity(0.10))
                    .contentShape(Capsule())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("action.moreActions")
            .accessibilityLabel(Text("action.moreActions"))
        }
    }

    @ViewBuilder
    private var primaryLabel: some View {
        switch app.runState {
        case .preparing(let stage):
            HStack(spacing: MCSpacing.xSmall) {
                ProgressView().controlSize(.small)
                Text(LocalizedStringKey(stage.localizationKey))
            }
        case .launching:
            HStack(spacing: MCSpacing.xSmall) {
                ProgressView().controlSize(.small)
                Text("app.state.launching")
            }
        case .terminating:
            HStack(spacing: MCSpacing.xSmall) {
                ProgressView().controlSize(.small)
                Text("app.state.terminating")
            }
        case .running:
            Label("action.quit", systemImage: "stop.fill")
        case .idle:
            Label("action.launch", systemImage: "play.fill")
        }
    }
}

/// Status pills for run state, strict emulation and missing PlayTools.
struct StudioAppStatusPills: View {
    var app: PlayApp
    var settings: AppSettings

    var body: some View {
        let status = StudioAppStatus(app: app)
        HStack(spacing: MCSpacing.xxSmall) {
            MCStatusPill(status.titleKey, tone: status.tone, systemImage: status.systemImage, compact: true)
            if settings.settings.strictEmulationMode {
                MCStatusPill("strict.banner.title", tone: .accent, systemImage: "lock.shield.fill", compact: true)
            }
        }
    }
}

/// Live telemetry digest for one app (FPS, frame pacing, CPU, memory, shield).
struct StudioLiveStrip: View {
    @Environment(PlayCoverDependencies.self) private var dependencies
    @Environment(\.locale) private var locale

    var app: PlayApp

    private var bundleID: String { app.info.bundleIdentifier }

    var body: some View {
        let snapshot = dependencies.telemetryStore.snapshot(for: bundleID)
        VStack(alignment: .leading, spacing: MCSpacing.small) {
            HStack {
                Label("studio.inspector.telemetry.title", systemImage: "waveform.path.ecg")
                    .font(.caption.weight(.semibold))
                Spacer()
                if let pid = snapshot?.pid {
                    MCStatusPill("studio.inspector.traffic.live", tone: .positive, compact: true)
                    Text(verbatim: "\(pid)")
                        .font(MCTypography.captionMono)
                        .foregroundStyle(.secondary)
                        .help("studio.telemetry.pid")
                }
            }
            if let snapshot, snapshot.pid != nil {
                liveGrid(snapshot)
            } else {
                Text("studio.telemetry.idle")
                    .font(MCTypography.caption)
                    .foregroundStyle(.secondary)
                if let launchMs = snapshot?.lastLaunchDurationMs {
                    launchRow(launchMs, fastPath: snapshot?.usedFastPathLaunch == true)
                }
            }
        }
        .padding(MCSpacing.medium)
        .mcSurface(.raised, cornerRadius: MCRadius.tile)
    }

    private func liveGrid(_ snapshot: AppTelemetrySnapshot) -> some View {
        let history = dependencies.telemetryStore.history(for: bundleID)
        return VStack(alignment: .leading, spacing: MCSpacing.small) {
            HStack(alignment: .top, spacing: MCSpacing.medium) {
                cell(
                    "studio.telemetry.fps",
                    value: snapshot.tier1.flatMap {
                        $0.presentedFps > 0 ? String(format: "%.0f", $0.presentedFps) : nil
                    } ?? "—"
                )
                cell(
                    "studio.telemetry.frameP95",
                    value: snapshot.tier1.flatMap {
                        $0.frameTimeP95Us > 0
                            ? MCTelemetryFormatter.milliseconds(fromMicroseconds: $0.frameTimeP95Us)
                            : nil
                    } ?? "—"
                )
                cell(
                    "studio.telemetry.cpu",
                    value: snapshot.tier0.map { String(format: "%.0f%%", $0.cpuPercent) } ?? "—"
                )
            }
            let fpsSeries = history.suffix(40).map(\.fps).filter { $0 > 0 }
            if fpsSeries.count >= 2 {
                MCSparkline(values: Array(fpsSeries), tone: .positive)
                    .frame(height: 26)
            }
            if let tier0 = snapshot.tier0 {
                HStack(spacing: MCSpacing.small) {
                    Text(verbatim: MCTelemetryFormatter.bytes(tier0.physFootprintBytes))
                        .font(MCTypography.tabularStrong)
                    if tier0.spoofedRamBytes > 0 {
                        MCMeterBar(
                            value: tier0.jetsamUsageRatio,
                            tone: Self.jetsamTone(tier0.jetsamPressure),
                            height: 4
                        )
                        Text(verbatim: MCLocalizer.format(
                            "studio.telemetry.jetsamPercent",
                            locale: locale,
                            Int((tier0.jetsamUsageRatio * 100).rounded())
                        ))
                        .font(MCTypography.captionMono)
                        .foregroundStyle(.secondary)
                        .fixedSize()
                    }
                }
            }
            HStack(spacing: MCSpacing.xSmall) {
                Image(systemName: "shield.lefthalf.filled")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(verbatim: MCTelemetryFormatter.compactCount(snapshot.totalShieldHits))
                    .font(MCTypography.tabularStrong)
                MCStatusPill(
                    Self.intensityKey(snapshot.probeIntensity),
                    tone: Self.intensityTone(snapshot.probeIntensity),
                    compact: true
                )
                Spacer(minLength: 0)
            }
        }
    }

    private func cell(_ titleKey: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(LocalizedStringKey(titleKey))
                .font(MCTypography.eyebrow)
                .textCase(.uppercase)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(verbatim: value)
                .font(MCTypography.metricInline)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func launchRow(_ milliseconds: Double, fastPath: Bool) -> some View {
        HStack(spacing: MCSpacing.xSmall) {
            Text("studio.telemetry.launch")
                .font(MCTypography.caption)
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Text(verbatim: String(format: "%.0f ms", milliseconds))
                .font(MCTypography.tabularStrong)
            MCStatusPill(
                fastPath ? "studio.telemetry.launch.fast" : "studio.telemetry.launch.verified",
                tone: fastPath ? .positive : .neutral,
                compact: true
            )
        }
    }

    static func jetsamTone(_ band: JetsamPressureBand) -> MCTone {
        switch band {
        case .nominal: return .positive
        case .warning: return .caution
        case .critical: return .critical
        }
    }

    static func intensityKey(_ band: ProbeIntensityBand) -> String {
        switch band {
        case .quiet: return "studio.shield.intensity.quiet"
        case .standardSDK: return "studio.shield.intensity.sdk"
        case .activeAntiCheat: return "studio.shield.intensity.anticheat"
        }
    }

    static func intensityTone(_ band: ProbeIntensityBand) -> MCTone {
        switch band {
        case .quiet: return .neutral
        case .standardSDK: return .info
        case .activeAntiCheat: return .caution
        }
    }
}

/// Pending "restart to apply" changes with restart actions.
struct StudioRestartPendingCard: View {
    @Environment(\.locale) private var locale

    var app: PlayApp

    var body: some View {
        VStack(alignment: .leading, spacing: MCSpacing.small) {
            Label {
                Text(verbatim: MCLocalizer.format(
                    "restart.bannerTitle",
                    locale: locale,
                    app.restartRequiredChanges.count
                ))
                .font(.callout.weight(.semibold))
            } icon: {
                Image(systemName: "arrow.clockwise.circle.fill")
                    .foregroundStyle(.orange)
            }
            ForEach(app.restartRequiredChanges, id: \.self) { field in
                HStack(spacing: MCSpacing.xSmall) {
                    Circle().fill(Color.orange).frame(width: 4, height: 4)
                    Text(LocalizedStringKey(field.localizedKey))
                        .font(MCTypography.caption)
                }
            }
            HStack(spacing: MCSpacing.small) {
                Button("action.restartSafeMode") { Task { await app.restart(safeModeOneShot: true) } }
                    .buttonStyle(.bordered)
                Button("action.restart") { Task { await app.restart() } }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
            }
            .controlSize(.small)
        }
        .padding(MCSpacing.medium)
        .frame(maxWidth: .infinity, alignment: .leading)
        .mcSurface(.raised, tone: .caution, cornerRadius: MCRadius.tile)
    }
}

/// High-frequency switches shared by Quick Look and the Run console.
struct StudioQuickControls: View {
    var app: PlayApp
    @Bindable var settings: AppSettings

    private var isStrict: Bool { settings.settings.strictEmulationMode }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            MCToggleRow(titleKey: "settings.toggle.km", isOn: $settings.settings.keymapping)
            MCRowDivider()
            MCToggleRow(titleKey: "settings.playChain.enable", isOn: $settings.settings.playChain)
            MCRowDivider()
            MCToggleRow(
                titleKey: "settings.toggle.jbBypass",
                isOn: Binding(
                    get: { settings.settings.effectiveBypass },
                    set: { newValue in
                        guard !isStrict else { return }
                        settings.settings.bypass = newValue
                    }
                ),
                isLocked: isStrict
            )
            MCRowDivider()
            MCToggleRow(titleKey: "settings.network.enable", isOn: $settings.settings.enableNetworkRules)
            MCRowDivider()
            MCToggleRow(titleKey: "settings.toggle.disableDisplaySleep", isOn: $settings.settings.disableTimeout)
        }
        .disabled(!app.hasPlayToolsCached)
    }
}

/// Scenario presets as compact tiles.
struct StudioPresetGrid: View {
    @Bindable var settings: AppSettings
    var columns = 2

    var body: some View {
        let isStrict = settings.settings.strictEmulationMode
        LazyVGrid(
            columns: Array(repeating: GridItem(.flexible(), spacing: MCSpacing.small), count: columns),
            spacing: MCSpacing.small
        ) {
            ForEach(PlayAppSettingsPreset.allCases) { preset in
                let isActive = preset.matches(settings.settings)
                Button {
                    settings.update { preset.apply(to: &$0) }
                } label: {
                    HStack(spacing: MCSpacing.xSmall) {
                        Image(systemName: preset.systemImage)
                            .font(.caption.weight(.semibold))
                            .frame(width: 16)
                        Text(LocalizedStringKey(preset.titleKey))
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        if isActive {
                            Image(systemName: "checkmark")
                                .font(.caption2.weight(.bold))
                        }
                    }
                    .foregroundStyle(isActive ? Color.accentColor : Color.primary)
                    .padding(.horizontal, MCSpacing.small)
                    .padding(.vertical, MCSpacing.xSmall + 1)
                    .mcSurface(
                        .flat,
                        tone: isActive ? .accent : nil,
                        cornerRadius: MCRadius.control,
                        isSelected: isActive
                    )
                    .contentShape(RoundedRectangle(cornerRadius: MCRadius.control, style: .continuous))
                }
                .buttonStyle(.plain)
                .help(Text(LocalizedStringKey(preset.subtitleKey)))
                .accessibilityAddTraits(isActive ? [.isButton, .isSelected] : .isButton)
            }
        }
        .disabled(isStrict)
        .opacity(isStrict ? 0.55 : 1)
    }
}

/// Default keymap picker backed by the app's keymapping config.
struct StudioDefaultKeymapPicker: View {
    var app: PlayApp

    @State private var keymapURLs: [URL] = []
    @State private var defaultKeymapURL: URL?

    var body: some View {
        MCSettingRow("inspector.defaultKeymap") {
            if keymapURLs.isEmpty {
                Text("inspector.none")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Picker("inspector.defaultKeymap", selection: Binding(
                    get: { defaultKeymapURL ?? keymapURLs.first ?? app.keymapping.keymapConfig.defaultKm },
                    set: { nextURL in
                        defaultKeymapURL = nextURL
                        app.keymapping.keymapConfig.defaultKm = nextURL
                    }
                )) {
                    ForEach(keymapURLs, id: \.self) { url in
                        Text(verbatim: url.deletingPathExtension().lastPathComponent).tag(url)
                    }
                }
                .labelsHidden()
                .fixedSize()
            }
        }
        .task(id: app.url) {
            app.keymapping.reloadKeymapCache()
            keymapURLs = app.keymapping.keymapConfig.keymapOrder
            defaultKeymapURL = app.keymapping.keymapConfig.defaultKm
        }
    }
}
