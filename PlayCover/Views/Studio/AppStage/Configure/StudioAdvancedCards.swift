//
//  StudioAdvancedCards.swift
//  PlayCover
//
//  Strict emulation, bypasses, Discord activity, troubleshooting and runtime telemetry.
//

import AppKit
import PlayCoverCore
import SwiftUI

struct StudioAdvancedCards: View {
    @Environment(\.locale) private var locale

    var app: PlayApp
    @Bindable var settings: AppSettings
    let hasPlayTools: Bool
    @Binding var blockingTask: StudioBlockingTask

    @State private var hasIntrospection = false
    @State private var hasIosFrameworks = false

    private var isStrict: Bool { settings.settings.strictEmulationMode }
    private var isActiveOrBusy: Bool { app.isRunning || app.isBusy }

    var body: some View {
        MCMasonryLayout(minColumnWidth: 320) {
            strictCard
            bypassCard
            sandboxPermissionsCard
            discordCard
            StudioTroubleshootingCard(
                app: app,
                settings: settings,
                hasPlayTools: hasPlayTools,
                blockingTask: $blockingTask,
                dyld: StudioDyldState(introspection: $hasIntrospection, iosFrameworks: $hasIosFrameworks)
            )
        }
        .onAppear(perform: syncDyldStates)
        .onChange(of: app.url) { syncDyldStates() }
        .onChange(of: settings.settings.strictEmulationMode) { syncDyldStates() }
    }

    private func syncDyldStates() {
        let state = StudioDyldState.current(app: app, settings: settings)
        hasIntrospection = state.introspection
        hasIosFrameworks = state.iosFrameworks
    }

    private var strictCard: some View {
        MCSettingCard(
            titleKey: "strict.section.title",
            subtitleKey: "strict.mode.desc",
            systemImage: "lock.shield",
            tone: isStrict ? .accent : .neutral
        ) {
            MCToggleRow(
                titleKey: "strict.mode.toggle",
                isOn: $settings.settings.strictEmulationMode,
                requiresRestart: true,
                isLocked: !hasPlayTools && !isStrict
            )
            if isStrict {
                MCRowDivider()
                MCSettingRow("strict.orientation.title", requiresRestart: true) {
                    Picker("strict.orientation.title", selection: $settings.settings.strictViewportOrientation) {
                        Text("strict.orientation.landscape").tag(StrictViewportOrientation.landscape)
                        Text("strict.orientation.portrait").tag(StrictViewportOrientation.portrait)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                }
                .disabled(!hasPlayTools)
                MCRowDivider()
                MCSettingRow("strict.scaleMode.title", requiresRestart: true) {
                    Picker("strict.scaleMode.title", selection: $settings.settings.strictViewportScaleMode) {
                        Text("strict.scaleMode.fitScreen").tag(StrictViewportScaleMode.fitScreen)
                        Text("strict.scaleMode.native1x").tag(StrictViewportScaleMode.native1x)
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                .disabled(!hasPlayTools)
                MCRowDivider()
                strictDiagnostics
            }
        }
    }

    @ViewBuilder
    private var strictDiagnostics: some View {
        let data = settings.settings
        let spec = data.strictDeviceDisplaySpec
        let logical = data.effectiveLogicalWindowSize
        let pixels = spec.pixelSize(orientation: data.strictViewportOrientation)
        let visible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame.size ?? CGSize(width: 1440, height: 900)
        let usableWidth = max(1, Int(visible.width.rounded(.down)))
        let usableHeight = max(1, Int((visible.height - (data.hideTitleBar ? 0 : 28)).rounded(.down)))
        MCSettingRow(title: Text(verbatim: MCLocalizer.clean("strict.display.targetHardware", locale: locale))) {
            Text(verbatim: "\(spec.model) · \(logical.width)×\(logical.height) pt @ \(Int(spec.nativeScale))× "
                + "(\(pixels.width)×\(pixels.height) px · \(spec.maxFrameRateHz) Hz)")
                .font(MCTypography.captionMono)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
        }
        if logical.width <= usableWidth && logical.height <= usableHeight {
            MCNoteRow(
                verbatim: MCLocalizer.format(
                    "strict.fitStatus.fitsNative", locale: locale,
                    logical.width, logical.height, usableWidth, usableHeight
                ),
                tone: .positive
            )
        } else if data.strictViewportScaleMode == .fitScreen {
            let ratio = min(
                Double(usableWidth) / Double(max(logical.width, 1)),
                Double(usableHeight) / Double(max(logical.height, 1))
            )
            MCNoteRow(
                verbatim: MCLocalizer.format(
                    "strict.fitStatus.fitScreenActive", locale: locale,
                    logical.width, logical.height,
                    max(1, Int((Double(logical.width) * ratio).rounded())),
                    max(1, Int((Double(logical.height) * ratio).rounded())),
                    max(1, Int((ratio * 100).rounded())), usableWidth, usableHeight
                ),
                systemImage: "arrow.up.left.and.arrow.down.right.circle.fill"
            )
        } else {
            MCNoteRow(
                verbatim: MCLocalizer.format(
                    "strict.fitStatus.nativeExceeds", locale: locale,
                    logical.width, logical.height, usableWidth, usableHeight
                ),
                tone: .caution
            )
        }
    }

    private var bypassCard: some View {
        MCSettingCard(titleKey: "settings.tab.bypasses", systemImage: "key.horizontal") {
            MCToggleRow(
                titleKey: "settings.playChain.enable",
                isOn: $settings.settings.playChain,
                detailKey: "settings.playChain.help",
                isLocked: !hasPlayTools
            )
            MCRowDivider()
            MCToggleRow(
                titleKey: "settings.toggle.jbBypass",
                isOn: lockedBinding(effective: settings.settings.effectiveBypass, stored: $settings.settings.bypass),
                detailKey: "settings.toggle.jbBypass.help",
                isLocked: !hasPlayTools || isStrict
            )
            MCRowDivider()
            MCToggleRow(
                titleKey: "settings.toggle.interceptInlineSyscalls",
                isOn: lockedBinding(
                    effective: settings.settings.effectiveInterceptInlineSyscalls,
                    stored: $settings.settings.interceptInlineSyscalls
                ),
                detailKey: "settings.toggle.interceptInlineSyscalls.help",
                requiresRestart: true,
                isLocked: !hasPlayTools || isStrict
            )
            if settings.settings.effectiveInterceptInlineSyscalls {
                MCNoteRow("settings.toggle.interceptInlineSyscalls.warning", tone: .caution)
            }
            if isStrict {
                MCNoteRow("strict.lockedByMode.bypasses", systemImage: "lock.fill")
            }
        }
    }

    private var sandboxPermissionsCard: some View {
        MCSettingCard(
            titleKey: "settings.sandboxPermissions.section",
            subtitleKey: "settings.sandboxPermissions.desc",
            systemImage: "hand.raised.square.on.square"
        ) {
            MCToggleRow(
                titleKey: "settings.toggle.allowHostUserFolders",
                isOn: lockedBinding(
                    effective: settings.settings.effectiveAllowHostUserFolders,
                    stored: $settings.settings.allowHostUserFolders
                ),
                detailKey: "settings.toggle.allowHostUserFolders.help",
                requiresRestart: true,
                isLocked: !hasPlayTools || isStrict
            )
            MCRowDivider()
            MCToggleRow(
                titleKey: "settings.toggle.allowNetworkServer",
                isOn: $settings.settings.allowNetworkServerEntitlement,
                detailKey: "settings.toggle.allowNetworkServer.help",
                requiresRestart: true,
                isLocked: !hasPlayTools
            )
            MCRowDivider()
            MCToggleRow(
                titleKey: "settings.toggle.allowDeviceMedia",
                isOn: $settings.settings.allowDeviceMediaEntitlements,
                detailKey: "settings.toggle.allowDeviceMedia.help",
                requiresRestart: true,
                isLocked: !hasPlayTools
            )
            MCRowDivider()
            MCToggleRow(
                titleKey: "settings.toggle.allowPersonalInfo",
                isOn: $settings.settings.allowPersonalInfoEntitlements,
                detailKey: "settings.toggle.allowPersonalInfo.help",
                requiresRestart: true,
                isLocked: !hasPlayTools
            )
            MCRowDivider()
            MCToggleRow(
                titleKey: "settings.toggle.allowPlaySignTCC",
                isOn: lockedBinding(
                    effective: settings.settings.effectiveAllowPlaySignTCCBypass,
                    stored: $settings.settings.allowPlaySignTCCBypass
                ),
                detailKey: "settings.toggle.allowPlaySignTCC.help",
                requiresRestart: true,
                isLocked: !hasPlayTools || isStrict
            )
            if isStrict {
                MCNoteRow("strict.lockedByMode.sandboxPermissions", systemImage: "lock.fill")
            }
        }
    }

    private var discordCard: some View {
        MCSettingCard(titleKey: "settings.button.discord", systemImage: "bubble.left.and.text.bubble.right") {
            MCToggleRow(
                titleKey: "settings.toggle.discord",
                isOn: $settings.settings.discordActivity.enable,
                isLocked: !hasPlayTools
            )
            if settings.settings.discordActivity.enable {
                VStack(spacing: MCSpacing.small) {
                    TextField("settings.text.applicationID", text: $settings.settings.discordActivity.applicationID)
                    TextField("settings.text.details", text: $settings.settings.discordActivity.details)
                        .help("settings.text.details.help")
                    TextField("settings.text.state", text: $settings.settings.discordActivity.state)
                        .help("settings.text.state.help")
                    TextField("settings.text.image", text: $settings.settings.discordActivity.image)
                        .help("settings.text.image.help")
                    HStack {
                        Spacer(minLength: 0)
                        Button("settings.button.clearActivity") {
                            settings.update { $0.discordActivity = DiscordActivity() }
                        }
                        .buttonStyle(.mcSecondary)
                    }
                }
                .textFieldStyle(.roundedBorder)
                .padding(.top, MCSpacing.small)
            }
        }
    }

    private func lockedBinding(effective: Bool, stored: Binding<Bool>) -> Binding<Bool> {
        Binding(
            get: { isStrict ? effective : stored.wrappedValue },
            set: { newValue in
                guard !isStrict else { return }
                stored.wrappedValue = newValue
            }
        )
    }
}

/// Live DYLD_LIBRARY_PATH-derived toggles shared between the card and its async actions.
struct StudioDyldState {
    @Binding var introspection: Bool
    @Binding var iosFrameworks: Bool

    static func current(app: PlayApp, settings: AppSettings) -> (introspection: Bool, iosFrameworks: Bool) {
        let path = app.info.lsEnvironment["DYLD_LIBRARY_PATH"] ?? ""
        return (
            path.contains(PlayApp.introspection) || settings.settings.storedHasIntrospection,
            path.contains(PlayApp.iosFrameworks) || settings.settings.storedHasIosFrameworks
        )
    }
}

struct StudioTroubleshootingCard: View {
    @Environment(\.locale) private var locale

    var app: PlayApp
    @Bindable var settings: AppSettings
    let hasPlayTools: Bool
    @Binding var blockingTask: StudioBlockingTask
    let dyld: StudioDyldState

    @State private var isExpanded = false

    private var isStrict: Bool { settings.settings.strictEmulationMode }
    private var isActiveOrBusy: Bool { app.isRunning || app.isBusy }

    private var activeCount: Int {
        settings.settings.activeTroubleshootingCount(
            hasIntrospection: dyld.introspection,
            hasIosFrameworks: dyld.iosFrameworks,
            openWithLLDB: settings.openWithLLDB
        )
    }

    var body: some View {
        MCSettingCard(
            titleKey: "studio.advanced.troubleshooting",
            systemImage: "stethoscope",
            tone: activeCount > 0 ? .caution : .neutral
        ) {
            DisclosureGroup(isExpanded: $isExpanded) {
                rows
            } label: {
                Text(verbatim: activeCount > 0
                    ? MCLocalizer.format("advanced.troubleshooting", locale: locale, activeCount)
                    : MCLocalizer.localized("advanced.troubleshootingZero", locale: locale))
                .font(.callout.weight(.medium))
            }
        }
    }

    @ViewBuilder
    private var rows: some View {
        VStack(alignment: .leading, spacing: 0) {
            if isStrict {
                MCNoteRow("strict.lockedByMode.troubleshooting", systemImage: "lock.fill")
            }
            if isActiveOrBusy {
                MCNoteRow("config.runningLock.advancedNote", tone: .caution)
            }
            MCToggleRow(
                titleKey: "settings.playChain.debugging",
                isOn: locked(settings.settings.effectivePlayChainDebugging, $settings.settings.playChainDebugging),
                requiresRestart: true,
                isLocked: !settings.settings.playChain || !hasPlayTools || isStrict
            )
            MCRowDivider()
            asyncDyldRow("settings.toggle.introspection", task: .introspection, path: PlayApp.introspection)
            MCRowDivider()
            asyncDyldRow("settings.toggle.iosFrameworks", task: .iosFrameworks, path: PlayApp.iosFrameworks)
            MCRowDivider()
            MCToggleRow(
                titleKey: "settings.toggle.checkMicPermissionSync",
                isOn: $settings.settings.checkMicPermissionSync,
                isLocked: !hasPlayTools
            )
            MCRowDivider()
            MCToggleRow(
                titleKey: "settings.toggle.blockSleepSpamming",
                isOn: $settings.settings.blockSleepSpamming,
                requiresRestart: true,
                isLocked: !hasPlayTools
            )
            MCRowDivider()
            MCToggleRow(
                titleKey: "settings.toggle.rootWorkDir",
                isOn: locked(settings.settings.effectiveRootWorkDir, $settings.settings.rootWorkDir),
                requiresRestart: true,
                isLocked: !hasPlayTools || isStrict
            )
            MCRowDivider()
            MCToggleRow(
                titleKey: "settings.toggle.limitMotionUpdateFrequency",
                isOn: $settings.settings.limitMotionUpdateFrequency,
                isLocked: !hasPlayTools
            )
            MCRowDivider()
            MCToggleRow(
                titleKey: "settings.toggle.ignoreUnityKeyboardInitializationError",
                isOn: $settings.settings.ignoreUnityKeyboardInitializationError,
                requiresRestart: true,
                isLocked: !hasPlayTools
            )
            MCRowDivider()
            MCToggleRow(
                titleKey: "settings.toggle.hud",
                isOn: locked(settings.settings.effectiveMetalHUD, $settings.settings.metalHUD),
                requiresRestart: true,
                isLocked: isStrict
            )
            MCRowDivider()
            MCToggleRow(
                titleKey: "settings.toggle.lldb",
                isOn: Binding(
                    get: { settings.effectiveOpenWithLLDB },
                    set: { newValue in
                        guard !isStrict else { return }
                        settings.openWithLLDB = newValue
                    }
                ),
                detailKey: "config.advanced.lldbSessionOnly",
                isLocked: isStrict
            )
            MCRowDivider()
            MCToggleRow(
                titleKey: "settings.toggle.lldbWithTerminal",
                isOn: $settings.openLLDBWithTerminal,
                isLocked: !settings.effectiveOpenWithLLDB || isStrict
            )
        }
        .padding(.top, MCSpacing.small)
    }

    private func locked(_ effective: Bool, _ stored: Binding<Bool>) -> Binding<Bool> {
        Binding(
            get: { isStrict ? effective : stored.wrappedValue },
            set: { newValue in
                guard !isStrict else { return }
                stored.wrappedValue = newValue
            }
        )
    }

    private func asyncDyldRow(_ titleKey: String, task: StudioBlockingTask, path: String) -> some View {
        let isIntrospection = task == .introspection
        let current = isIntrospection
            ? settings.settings.effectiveHasIntrospection(dyld.introspection)
            : settings.settings.effectiveHasIosFrameworks(dyld.iosFrameworks)
        return MCSettingRow(titleKey, detailKey: "\(titleKey).help", requiresRestart: true) {
            if blockingTask == task {
                ProgressView().controlSize(.small)
            } else {
                Toggle("", isOn: Binding(get: { current }, set: { setDyld($0, task: task, path: path) }))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .accessibilityLabel(Text(LocalizedStringKey(titleKey)))
            }
        }
        .disabled(!hasPlayTools || isStrict || isActiveOrBusy)
    }

    private func setDyld(_ enabled: Bool, task: StudioBlockingTask, path: String) {
        let resync = {
            let state = StudioDyldState.current(app: app, settings: settings)
            dyld.introspection = state.introspection
            dyld.iosFrameworks = state.iosFrameworks
        }
        guard !isStrict, !isActiveOrBusy, blockingTask == .none else {
            resync()
            return
        }
        settings.update { data in
            if task == .introspection {
                data.storedHasIntrospection = enabled
            } else {
                data.storedHasIosFrameworks = enabled
            }
        }
        let inPlist = (app.info.lsEnvironment["DYLD_LIBRARY_PATH"] ?? "").contains(path)
        guard enabled != inPlist else {
            resync()
            return
        }
        if task == .introspection {
            dyld.introspection = enabled
        } else {
            dyld.iosFrameworks = enabled
        }
        blockingTask = task
        PlayApp.invalidateVerifiedBundleStamp(for: app.url)
        Task {
            if !app.isRunning && !app.isBusy {
                _ = await app.changeDyldLibraryPath(set: enabled, path: path)
                PlayApp.invalidateVerifiedBundleStamp(for: app.url)
            }
            resync()
            blockingTask = .none
        }
    }
}

struct StudioTelemetrySettingsCards: View {
    @Bindable var settings: AppSettings
    let hasPlayTools: Bool

    var body: some View {
        let isStrict = settings.settings.strictEmulationMode
        MCMasonryLayout(minColumnWidth: 320) {
            MCSettingCard(
                titleKey: "config.telemetry.section",
                subtitleKey: isStrict ? "config.telemetry.strictDesc" : "config.telemetry.desc",
                systemImage: "waveform.path.ecg",
                tone: .positive
            ) {
                MCToggleRow(
                    titleKey: "config.telemetry.enable",
                    isOn: $settings.settings.enableRuntimeTelemetry,
                    detailKey: "config.telemetry.enable.help",
                    requiresRestart: true,
                    isLocked: !hasPlayTools
                )
                if isStrict {
                    MCRowDivider()
                    MCToggleRow(
                        titleKey: "config.telemetry.strictAllow",
                        isOn: $settings.settings.allowStealthTelemetryInStrictMode,
                        detailKey: "config.telemetry.strictAllow.help",
                        requiresRestart: true,
                        isLocked: !hasPlayTools || !settings.settings.enableRuntimeTelemetry
                    )
                }
            }
        }
    }
}
