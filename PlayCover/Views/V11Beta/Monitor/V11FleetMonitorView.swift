//
//  V11FleetMonitorView.swift
//  PlayCover
//
//  Fleet monitor: aggregate live telemetry, per-session small multiples, health alerts
//  and stream control.
//

import PlayCoverTelemetry
import SwiftUI

enum V11TelemetryMonitorModule: MCWorkspaceModuleProvider {
    static let moduleID = "telemetry.monitor"

    static func register(into registry: MCWorkspaceModuleRegistry) {
        registry.register(module: MCWorkspaceModuleDescriptor(
            id: moduleID,
            titleKey: "v11.module.monitor.title",
            subtitleKey: "v11.module.monitor.subtitle",
            systemImage: "waveform.path.ecg.rectangle",
            order: 5,
            availability: .available,
            badge: { deps in
                let alerts = deps.telemetryStore.alerts.filter { $0.severity != .info }.count
                return alerts > 0 ? alerts : nil
            },
            makeDetail: { context in AnyView(V11FleetMonitorView(context: context)) }
        ))
    }
}

struct V11FleetMonitorView: View {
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
                        titleKey: "v11.monitor.fleet",
                        subtitleKey: "v11.monitor.fleet.subtitle",
                        systemImage: "waveform.path.ecg"
                    )
                    Toggle(isOn: Binding(
                        get: { !store.isStreamingPaused },
                        set: { store.isStreamingPaused = !$0 }
                    )) {
                        Text("v11.monitor.streaming")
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
                        titleKey: "v11.monitor.empty.title",
                        messageKey: "v11.monitor.empty.message",
                        tone: .neutral
                    )
                    .frame(minHeight: 260)
                } else {
                    MCMasonryLayout(minColumnWidth: 340) {
                        ForEach(live) { app in
                            V11SessionMultiple(app: app) {
                                context.openWorkbench(app, V11StageTabID.performance)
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
                id: "sessions", titleKey: "v11.monitor.sessions", value: "\(summary.runningCount)",
                tone: summary.runningCount > 0 ? .positive : .neutral, systemImage: "play.circle"
            ),
            MCMetric(
                id: "fps", titleKey: "v11.metric.fps",
                value: summary.averageFPS > 0 ? String(format: "%.0f", summary.averageFPS) : "—",
                unit: summary.averageFPS > 0 ? "FPS" : nil, tone: .positive, systemImage: "speedometer"
            ),
            MCMetric(
                id: "cpu", titleKey: "v11.telemetry.cpu", value: String(format: "%.0f", summary.totalGuestCPUPercent),
                unit: "%", captionKey: "v11.perf.threads", captionValue: "\(summary.activeThreads)",
                tone: .accent, systemImage: "cpu"
            ),
            MCMetric(
                id: "memory", titleKey: "v11.telemetry.memory",
                value: MCTelemetryFormatter.bytes(summary.totalMemoryBytes),
                tone: .info, systemImage: "memorychip"
            ),
            MCMetric(
                id: "gpu", titleKey: "v11.telemetry.hostGPU", value: "\(gpu.deviceUtilizationPercent)",
                unit: "%", captionKey: "v11.perf.thermal", captionValue: gpu.hostThermalState,
                tone: .accent, systemImage: "cpu.fill", progress: Double(gpu.deviceUtilizationPercent) / 100
            ),
            MCMetric(
                id: "net", titleKey: "v11.network.metric.throughput",
                value: MCTelemetryFormatter.rate(summary.rxBytesPerSec + summary.txBytesPerSec),
                tone: .info, systemImage: "arrow.up.arrow.down.circle"
            ),
            MCMetric(
                id: "shield", titleKey: "v11.metric.shield",
                value: MCTelemetryFormatter.compactCount(summary.totalShieldHits),
                tone: .caution, systemImage: "shield.lefthalf.filled"
            )
        ]
    }

    @ViewBuilder
    private func alerts(_ alerts: [TelemetryHealthAlert]) -> some View {
        if !alerts.isEmpty {
            VStack(alignment: .leading, spacing: MCSpacing.xSmall) {
                MCSectionHeader(titleKey: "v11.monitor.alerts", systemImage: "bell.badge")
                ForEach(alerts.prefix(6)) { alert in
                    HStack(spacing: MCSpacing.small) {
                        MCStatusPill(
                            verbatim: alert.code,
                            tone: V11FleetMonitorView.tone(alert.severity),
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
                    .mcSurface(.raised, tone: V11FleetMonitorView.tone(alert.severity), cornerRadius: MCRadius.tile)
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
private struct V11SessionMultiple: View {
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
                    MCStatusPill(V11LiveStrip.intensityKey(band), tone: V11LiveStrip.intensityTone(band), compact: true)
                }
                Button(action: onOpen) {
                    Image(systemName: "arrow.up.right.square")
                }
                .buttonStyle(.borderless)
                .help("v11.drawer.openStage")
                .accessibilityLabel(Text("v11.drawer.openStage"))
            }
            MCLineChart(values: history.map(\.fps), tone: .positive, height: 80)
            HStack(spacing: MCSpacing.medium) {
                V11MetricCell(
                    titleKey: "v11.telemetry.fps",
                    value: snapshot?.tier1.flatMap {
                        $0.presentedFps > 0 ? String(format: "%.0f", $0.presentedFps) : nil
                    }
                )
                V11MetricCell(
                    titleKey: "v11.telemetry.cpu",
                    value: snapshot?.tier0.map { String(format: "%.0f%%", $0.cpuPercent) }
                )
                V11MetricCell(
                    titleKey: "v11.telemetry.memory",
                    value: snapshot?.tier0.map { MCTelemetryFormatter.bytes($0.physFootprintBytes) }
                )
            }
        }
        .padding(MCSpacing.medium)
        .mcSurface(.raised, cornerRadius: MCRadius.card)
    }
}
