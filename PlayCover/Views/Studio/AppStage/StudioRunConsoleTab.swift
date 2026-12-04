//
//  StudioRunConsoleTab.swift
//  PlayCover
//
//  Run console: session control, live digest, quick switches, presets and a summary of the
//  effective configuration — everything needed between launches, on one canvas.
//

import PlayCoverCore
import SwiftUI

struct StudioRunConsoleTab: View {
    @Environment(PlayCoverDependencies.self) private var dependencies
    @Environment(\.locale) private var locale

    let context: MCStageContext

    private var app: PlayApp { context.app }
    private var settings: AppSettings { context.settings }

    var body: some View {
        ScrollView {
            MCMasonryLayout(minColumnWidth: 320) {
                sessionCard
                MCSettingCard(
                    titleKey: "studio.inspector.telemetry.title",
                    systemImage: "waveform.path.ecg",
                    tone: .positive
                ) {
                    StudioLiveStrip(app: app)
                    Button {
                        context.selectTab(StudioStageTabID.performance, nil)
                    } label: {
                        Label("studio.run.openPerformance", systemImage: "chart.xyaxis.line")
                    }
                    .buttonStyle(.link)
                    .padding(.top, MCSpacing.small)
                }
                MCSettingCard(titleKey: "inspector.quickControls", systemImage: "switch.2") {
                    StudioQuickControls(app: app, settings: settings)
                }
                MCSettingCard(titleKey: "preset.section", systemImage: "sparkles.rectangle.stack") {
                    StudioPresetGrid(settings: settings)
                        .disabled(!context.hasPlayTools.wrappedValue)
                    if settings.settings.strictEmulationMode {
                        MCNoteRow(text: Text("strict.banner.overviewNote"), systemImage: "lock.fill") {
                            Button("strict.openAdvanced") {
                                context.selectTab(StudioStageTabID.configure, StudioConfigureSection.advanced.rawValue)
                            }
                            .buttonStyle(.link)
                            .font(.caption)
                        }
                    }
                }
                MCSettingCard(titleKey: "playapp.keymap", systemImage: "keyboard") {
                    StudioDefaultKeymapPicker(app: app)
                    MCRowDivider()
                    Button("action.manageKeymaps") {
                        context.selectTab(StudioStageTabID.configure, StudioConfigureSection.input.rawValue)
                    }
                    .buttonStyle(.link)
                    .padding(.top, MCSpacing.small)
                }
                summaryCard
                MCSettingCard(titleKey: "budget.title", systemImage: "gauge.with.needle") {
                    MCBudgetMeter(
                        budget: settings.settings.pixelBudget,
                        onFitToBudget: settings.settings.strictEmulationMode ? nil : { fitted in
                            settings.update { $0.customScaler = fitted }
                        }
                    )
                }
            }
            .padding(MCSpacing.xLarge)
        }
        .scrollEdgeEffectStyle(.soft, for: .top)
    }

    private var sessionCard: some View {
        MCSettingCard(
            titleKey: "studio.run.session",
            systemImage: "play.circle",
            tone: app.isRunning ? .positive : .accent
        ) {
            if app.isRunning && !app.restartRequiredChanges.isEmpty {
                StudioRestartPendingCard(app: app)
                    .padding(.bottom, MCSpacing.small)
            }
            MCSettingRow("studio.run.state") {
                let status = StudioAppStatus(app: app)
                MCStatusPill(status.titleKey, tone: status.tone, systemImage: status.systemImage)
            }
            let snapshot = dependencies.telemetryStore.snapshot(for: app.info.bundleIdentifier)
            if let launchMs = snapshot?.lastLaunchDurationMs {
                MCRowDivider()
                MCSettingRow("studio.telemetry.launch") {
                    Text(verbatim: String(format: "%.0f ms", launchMs))
                        .font(MCTypography.tabularStrong)
                }
            }
            MCRowDivider()
            HStack(spacing: MCSpacing.small) {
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
                if app.isRunning {
                    Button("action.bringToFront") { _ = app.activateRunningApplication() }
                        .buttonStyle(.mcSecondary)
                }
            }
            .padding(.top, MCSpacing.small)
        }
    }

    private var summaryCard: some View {
        let data = settings.settings
        return MCSettingCard(titleKey: "config.overview.summary", systemImage: "list.bullet.rectangle") {
            summaryRow(
                "settings.picker.iosDevice",
                value: DeviceProfileOption.displayName(for: data.effectiveIOSDeviceModel)
            )
            MCRowDivider()
            summaryRow(
                "settings.picker.adaptiveRes",
                value: "\(data.effectiveWindowWidth)×\(data.effectiveWindowHeight) · "
                    + String(format: "%.1f×", data.effectiveCustomScaler)
            )
            MCRowDivider()
            summaryRow(
                "display.frameRate.title",
                value: MCLocalizer.localized(
                    StudioDisplayController.frameRateKey(data.frameRateTargetMode),
                    locale: locale
                )
            )
            MCRowDivider()
            summaryRow("device.reportedIOS.title", value: MCLocalizer.localized(reportedKey(data), locale: locale))
            MCRowDivider()
            HStack(spacing: MCSpacing.small) {
                Button("playapp.openCache") { app.openAppCache() }
                    .buttonStyle(.mcSecondary)
                Button("playapp.showInFinder") { app.showInFinder() }
                    .buttonStyle(.mcSecondary)
                Spacer(minLength: 0)
                Button("settings.resetSettings", role: .destructive) { context.requestReset() }
                    .buttonStyle(.mcSecondary)
            }
            .padding(.top, MCSpacing.small)
        }
    }

    private func summaryRow(_ titleKey: String, value: String) -> some View {
        MCSettingRow(title: Text(verbatim: MCLocalizer.clean(titleKey, locale: locale))) {
            Text(verbatim: value)
                .font(MCTypography.captionMono)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
        }
    }

    private func reportedKey(_ data: AppSettingsData) -> String {
        switch data.reportedIOSVersionMode {
        case .automatic: return "device.reportedIOS.automatic"
        case .followHost: return "device.reportedIOS.followHost"
        case .compat18_3: return "device.reportedIOS.compat18_3"
        case .compat13_7: return "device.reportedIOS.compat13_7"
        }
    }
}
