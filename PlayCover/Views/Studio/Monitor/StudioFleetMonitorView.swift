//
//  StudioFleetMonitorView.swift
//  PlayCover
//
//  Fleet monitor: aggregate live telemetry, per-session small multiples, health alerts
//  and stream control.
//

import PlayCoverTelemetry
import SwiftUI

enum StudioTelemetryMonitorModule: MCWorkspaceModuleProvider {
    static let moduleID = "telemetry.monitor"

    static func register(into registry: MCWorkspaceModuleRegistry) {
        registry.register(module: MCWorkspaceModuleDescriptor(
            id: moduleID,
            titleKey: "studio.module.monitor.title",
            subtitleKey: "studio.module.monitor.subtitle",
            systemImage: "waveform.path.ecg.rectangle",
            order: 5,
            availability: .available,
            badge: { deps in
                let alerts = deps.telemetryStore.alerts.filter { $0.severity != .info }.count
                return alerts > 0 ? alerts : nil
            },
            makeDetail: { context in AnyView(StudioFleetMonitorView(context: context)) }
        ))
    }
}

struct StudioFleetMonitorView: View {
    @Environment(PlayCoverDependencies.self) private var dependencies
    @Environment(AppsVM.self) private var appsVM

    let context: MCWorkspaceModuleContext

    var body: some View {
        let store = dependencies.telemetryStore
        let summary = store.aggregateSummary()
        let live = appsVM.apps.filter { store.snapshot(for: $0.info.bundleIdentifier)?.pid != nil }
        ScrollView {
            VStack(alignment: .leading, spacing: MCSpacing.section) {
                HStack {
                    MCSectionHeader(
                        titleKey: "studio.monitor.fleet",
                        subtitleKey: "studio.monitor.fleet.subtitle",
                        systemImage: "waveform.path.ecg"
                    )
                    Toggle(isOn: Binding(
                        get: { !store.isStreamingPaused },
                        set: { store.isStreamingPaused = !$0 }
                    )) {
                        Text("studio.monitor.streaming")
                    }
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .fixedSize()
                }
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 170), spacing: MCSpacing.medium)],
                    spacing: MCSpacing.medium
                ) {
                    ForEach(fleetMetrics(summary, gpu: store.hostGPU)) { MCTelemetryTile(metric: $0) }
                }
                alerts(store.alerts)
                if live.isEmpty {
                    MCEmptyState(
                        systemImage: "moon.zzz",
                        titleKey: "studio.monitor.empty.title",
                        messageKey: "studio.monitor.empty.message",
                        tone: .neutral
                    )
                    .frame(minHeight: 260)
                } else {
                    MCMasonryLayout(minColumnWidth: 340) {
                        ForEach(live) { app in
                            StudioSessionMultiple(app: app) {
                                context.openWorkbench(app, StudioStageTabID.performance)
                            }
                        }
                    }
                }
            }
            .padding(MCSpacing.canvas)
        }
        .scrollEdgeEffectStyle(.soft, for: .top)
        .background { MCCanvasBackdrop(tone: .positive) }
    }

    private func fleetMetrics(_ summary: TelemetryStore.AggregateSummary, gpu: HostGPUMetrics) -> [MCMetric] {
        [
            MCMetric(
                id: "sessions", titleKey: "studio.monitor.sessions", value: "\(summary.runningCount)",
                tone: summary.runningCount > 0 ? .positive : .neutral, systemImage: "play.circle"
            ),
            MCMetric(
                id: "fps", titleKey: "studio.metric.fps",
                value: summary.averageFPS > 0 ? String(format: "%.0f", summary.averageFPS) : "—",
                unit: summary.averageFPS > 0 ? "FPS" : nil, tone: .positive, systemImage: "speedometer"
            ),
            MCMetric(
                id: "cpu",
                titleKey: "studio.telemetry.cpu",
                value: String(format: "%.0f", summary.totalGuestCPUPercent),
                unit: "%", captionKey: "studio.perf.threads", captionValue: "\(summary.activeThreads)",
                tone: .accent, systemImage: "cpu"
            ),
            MCMetric(
                id: "memory", titleKey: "studio.telemetry.memory",
                value: MCTelemetryFormatter.bytes(summary.totalMemoryBytes),
                tone: .info, systemImage: "memorychip"
            ),
            MCMetric(
                id: "gpu", titleKey: "studio.telemetry.hostGPU", value: "\(gpu.deviceUtilizationPercent)",
                unit: "%", captionKey: "studio.perf.thermal", captionValue: gpu.hostThermalState,
                tone: .accent, systemImage: "cpu.fill", progress: Double(gpu.deviceUtilizationPercent) / 100
            ),
            MCMetric(
                id: "net", titleKey: "studio.network.metric.throughput",
                value: MCTelemetryFormatter.rate(summary.rxBytesPerSec + summary.txBytesPerSec),
                tone: .info, systemImage: "arrow.up.arrow.down.circle"
            ),
            MCMetric(
                id: "shield", titleKey: "studio.metric.shield",
                value: MCTelemetryFormatter.compactCount(summary.totalShieldHits),
                tone: .caution, systemImage: "shield.lefthalf.filled"
            )
        ]
    }

    @ViewBuilder
    private func alerts(_ alerts: [TelemetryHealthAlert]) -> some View {
        if !alerts.isEmpty {
            VStack(alignment: .leading, spacing: MCSpacing.xSmall) {
                MCSectionHeader(titleKey: "studio.monitor.alerts", systemImage: "bell.badge")
                ForEach(alerts.prefix(6)) { alert in
                    HStack(spacing: MCSpacing.small) {
                        MCStatusPill(
                            verbatim: alert.code,
                            tone: StudioFleetMonitorView.tone(alert.severity),
                            compact: true
                        )
                        Text(verbatim: alert.detail)
                            .font(MCTypography.caption)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        Text(verbatim: alert.timestamp.formatted(date: .omitted, time: .standard))
                            .font(MCTypography.captionMono)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, MCSpacing.medium)
                    .padding(.vertical, MCSpacing.xSmall)
                    .mcSurface(.raised, tone: StudioFleetMonitorView.tone(alert.severity), cornerRadius: MCRadius.tile)
                }
            }
        }
    }

    static func tone(_ severity: TelemetryHealthSeverity) -> MCTone {
        switch severity {
        case .info: return .info
        case .warning: return .caution
        case .critical: return .critical
        }
    }
}

/// Small-multiple card for one live session.
private struct StudioSessionMultiple: View {
    @Environment(PlayCoverDependencies.self) private var dependencies

    var app: PlayApp
    let onOpen: () -> Void

    var body: some View {
        let store = dependencies.telemetryStore
        let snapshot = store.snapshot(for: app.info.bundleIdentifier)
        let history = store.history(for: app.info.bundleIdentifier).suffix(60)
        VStack(alignment: .leading, spacing: MCSpacing.small) {
            HStack(spacing: MCSpacing.small) {
                AppIconView(app: app, size: 26, cornerRadius: 6)
                Text(app.name).font(.callout.weight(.semibold)).lineLimit(1)
                Spacer(minLength: 0)
                if let band = snapshot?.probeIntensity {
                    MCStatusPill(
                        StudioLiveStrip.intensityKey(band),
                        tone: StudioLiveStrip.intensityTone(band),
                        compact: true
                    )
                }
                Button(action: onOpen) {
                    Image(systemName: "arrow.up.right.square")
                }
                .buttonStyle(.borderless)
                .help("studio.drawer.openStage")
                .accessibilityLabel(Text("studio.drawer.openStage"))
            }
            MCLineChart(values: history.map(\.fps), tone: .positive, height: 80)
            HStack(spacing: MCSpacing.medium) {
                StudioMetricCell(
                    titleKey: "studio.telemetry.fps",
                    value: snapshot?.tier1.flatMap {
                        $0.presentedFps > 0 ? String(format: "%.0f", $0.presentedFps) : nil
                    }
                )
                StudioMetricCell(
                    titleKey: "studio.telemetry.cpu",
                    value: snapshot?.tier0.map { String(format: "%.0f%%", $0.cpuPercent) }
                )
                StudioMetricCell(
                    titleKey: "studio.telemetry.memory",
                    value: snapshot?.tier0.map { MCTelemetryFormatter.bytes($0.physFootprintBytes) }
                )
            }
        }
        .padding(MCSpacing.medium)
        .mcSurface(.raised, cornerRadius: MCRadius.card)
    }
}
