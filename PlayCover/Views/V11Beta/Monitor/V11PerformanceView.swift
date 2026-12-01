//
//  V11PerformanceView.swift
//  PlayCover
//
//  Per-app performance studio: frame pacing, FPS distribution, GPU/shaders, input latency,
//  memory vs simulated Jetsam, CPU & I/O and the virtual display surface.
//

import PlayCoverTelemetry
import SwiftUI

enum V11PerformanceModel {
    /// FPS bands used by the distribution histogram.
    static func fpsBins(_ samples: [Double]) -> [MCHistogramBin] {
        let bands: [(String, ClosedRange<Double>, MCTone)] = [
            ("<30", 0...29.99, .critical),
            ("30–45", 30...44.99, .caution),
            ("45–58", 45...57.99, .caution),
            ("58–62", 58...61.99, .positive),
            ("62–90", 62...89.99, .positive),
            ("90–118", 90...117.99, .info),
            ("≥118", 118...10_000, .info)
        ]
        let valid = samples.filter { $0 > 0 }
        return bands.map { label, range, tone in
            MCHistogramBin(id: label, label: label, count: valid.filter { range.contains($0) }.count, tone: tone)
        }
    }

    static func fpsTone(_ fps: Double, target: Double) -> MCTone {
        guard fps > 0 else { return .neutral }
        let goal = target > 0 ? target : 60
        if fps >= goal * 0.95 { return .positive }
        if fps >= goal * 0.7 { return .caution }
        return .critical
    }
}

struct V11PerformanceView: View {
    @Environment(PlayCoverDependencies.self) private var dependencies
    @Environment(\.locale) private var locale

    var app: PlayApp

    private var bundleID: String { app.info.bundleIdentifier }

    var body: some View {
        let store = dependencies.telemetryStore
        let snapshot = store.snapshot(for: bundleID)
        let history = Array(store.history(for: bundleID).suffix(120))
        Group {
            if let snapshot, snapshot.pid != nil {
                ScrollView {
                    MCMasonryLayout(minColumnWidth: 360) {
                        framePacingCard(snapshot, history: history)
                        distributionCard(history)
                        gpuCard(snapshot, history: history, gpu: store.hostGPU)
                        memoryCard(snapshot, history: history)
                        cpuCard(snapshot, history: history)
                        inputAndSurfaceCard(snapshot)
                    }
                    .padding(MCSpacing.xLarge)
                }
                .scrollEdgeEffectStyle(.soft, for: .top)
            } else {
                MCEmptyState(
                    systemImage: "chart.xyaxis.line",
                    titleKey: "v11.perf.idle.title",
                    messageKey: "v11.perf.idle.message",
                    tone: .neutral
                )
            }
        }
        .accessibilityIdentifier("stage.performance")
    }

    private func framePacingCard(_ snapshot: AppTelemetrySnapshot, history: [TelemetryHistoryPoint]) -> some View {
        let tier1 = snapshot.tier1
        let target = Double(tier1?.targetFps ?? 0)
        let fps = tier1?.presentedFps ?? 0
        var references: [MCReferenceLine] = []
        if target > 0 {
            let label = MCLocalizer.format("v11.perf.targetLabel", locale: locale, Int(target))
            references.append(MCReferenceLine(id: "target", label: label, value: target, tone: .info))
        }
        return MCSettingCard(
            titleKey: "v11.perf.framePacing",
            systemImage: "speedometer",
            tone: V11PerformanceModel.fpsTone(fps, target: target)
        ) {
            MCLineChart(values: history.map(\.fps), tone: .positive, references: references)
            HStack(spacing: MCSpacing.large) {
                V11MetricCell(
                    titleKey: "v11.telemetry.fps",
                    value: fps > 0 ? String(format: "%.1f", fps) : nil
                )
                V11MetricCell(
                    titleKey: "v11.telemetry.frameP95",
                    value: tier1.flatMap {
                        $0.frameTimeP95Us > 0
                            ? MCTelemetryFormatter.milliseconds(fromMicroseconds: $0.frameTimeP95Us)
                            : nil
                    }
                )
                V11MetricCell(
                    titleKey: "v11.perf.frameP99",
                    value: tier1.flatMap {
                        $0.frameTimeP99Us > 0
                            ? MCTelemetryFormatter.milliseconds(fromMicroseconds: $0.frameTimeP99Us)
                            : nil
                    }
                )
                V11MetricCell(titleKey: "v11.perf.hitches", value: tier1.map { "\($0.hitchesTotal)" })
            }
            .padding(.top, MCSpacing.small)
            if tier1 != nil && fps <= 0 {
                MCRowDivider()
                    .padding(.top, MCSpacing.small)
                MCNoteRow("v11.perf.nonMetalNote")
            }
        }
    }

    private func distributionCard(_ history: [TelemetryHistoryPoint]) -> some View {
        MCSettingCard(
            titleKey: "v11.perf.fpsDistribution",
            subtitleKey: "v11.perf.fpsDistribution.subtitle",
            systemImage: "chart.bar"
        ) {
            MCHistogram(bins: V11PerformanceModel.fpsBins(history.map(\.fps)))
        }
    }

    private func gpuCard(
        _ snapshot: AppTelemetrySnapshot,
        history: [TelemetryHistoryPoint],
        gpu: HostGPUMetrics
    ) -> some View {
        let tier1 = snapshot.tier1
        return MCSettingCard(titleKey: "v11.perf.gpu", systemImage: "cpu.fill", tone: .accent) {
            MCLineChart(values: history.map(\.gpuFrameMs), tone: .accent, height: 110)
            HStack(spacing: MCSpacing.large) {
                V11MetricCell(titleKey: "v11.perf.gpuFrame", value: tier1.map {
                    MCTelemetryFormatter.milliseconds(fromMicroseconds: $0.gpuFrameUs)
                })
                V11MetricCell(titleKey: "v11.perf.kernelWait", value: tier1.map {
                    MCTelemetryFormatter.milliseconds(fromMicroseconds: $0.kernelWaitUs)
                })
                V11MetricCell(titleKey: "v11.perf.shaders", value: tier1.map { "\($0.shaderCompileCount)" })
                V11MetricCell(titleKey: "v11.perf.maxCompile", value: tier1.map {
                    MCTelemetryFormatter.milliseconds(fromMicroseconds: $0.maxSingleCompileUs)
                })
            }
            .padding(.top, MCSpacing.small)
            MCRowDivider()
            HStack(spacing: MCSpacing.large) {
                V11MetricCell(titleKey: "v11.telemetry.hostGPU", value: "\(gpu.deviceUtilizationPercent)%")
                V11MetricCell(titleKey: "v11.perf.renderer", value: "\(gpu.rendererUtilizationPercent)%")
                V11MetricCell(titleKey: "v11.perf.tiler", value: "\(gpu.tilerUtilizationPercent)%")
                V11MetricCell(titleKey: "v11.perf.thermal", value: gpu.hostThermalState)
            }
            .padding(.top, MCSpacing.small)
        }
    }

    private func memoryCard(_ snapshot: AppTelemetrySnapshot, history: [TelemetryHistoryPoint]) -> some View {
        let tier0 = snapshot.tier0
        let tone = tier0.map { V11LiveStrip.jetsamTone($0.jetsamPressure) } ?? .neutral
        return MCSettingCard(titleKey: "v11.perf.memory", systemImage: "memorychip", tone: tone) {
            MCLineChart(values: history.map(\.memoryMB), tone: .info, height: 110)
            if let tier0, tier0.spoofedRamBytes > 0 {
                HStack(spacing: MCSpacing.small) {
                    Text("v11.perf.jetsam")
                        .font(MCTypography.eyebrow)
                        .textCase(.uppercase)
                        .foregroundStyle(.secondary)
                    MCMeterBar(value: tier0.jetsamUsageRatio, tone: tone, height: 7)
                    Text(verbatim: String(format: "%.0f%%", tier0.jetsamUsageRatio * 100))
                        .font(MCTypography.tabularStrong)
                }
                .padding(.top, MCSpacing.small)
            }
            HStack(spacing: MCSpacing.large) {
                V11MetricCell(
                    titleKey: "v11.perf.footprint",
                    value: tier0.map { MCTelemetryFormatter.bytes($0.physFootprintBytes) }
                )
                V11MetricCell(
                    titleKey: "v11.perf.peak",
                    value: tier0.map { MCTelemetryFormatter.bytes($0.peakFootprintBytes) }
                )
                V11MetricCell(
                    titleKey: "v11.perf.spoofedRAM",
                    value: tier0.map { MCTelemetryFormatter.bytes($0.spoofedRamBytes) }
                )
                V11MetricCell(titleKey: "v11.perf.threads", value: tier0.map { "\($0.threadCount)" })
            }
            .padding(.top, MCSpacing.small)
        }
    }

    private func cpuCard(_ snapshot: AppTelemetrySnapshot, history: [TelemetryHistoryPoint]) -> some View {
        let tier0 = snapshot.tier0
        return MCSettingCard(titleKey: "v11.perf.cpu", systemImage: "gauge.with.dots.needle.33percent") {
            MCLineChart(values: history.map(\.cpuPercent), tone: .accent, height: 110)
            HStack(spacing: MCSpacing.large) {
                V11MetricCell(
                    titleKey: "v11.telemetry.cpu",
                    value: tier0.map { String(format: "%.0f%%", $0.cpuPercent) }
                )
                V11MetricCell(
                    titleKey: "v11.perf.hostCPU",
                    value: tier0.map { String(format: "%.0f%%", $0.hostCPUPercent) }
                )
                V11MetricCell(
                    titleKey: "v11.perf.wakeups",
                    value: tier0.map { String(format: "%.0f/s", $0.interruptWakeupsPerSec) }
                )
            }
            .padding(.top, MCSpacing.small)
            HStack(spacing: MCSpacing.large) {
                V11MetricCell(
                    titleKey: "v11.perf.diskRead",
                    value: tier0.map { MCTelemetryFormatter.rate($0.diskReadBytesPerSec) }
                )
                V11MetricCell(
                    titleKey: "v11.perf.diskWrite",
                    value: tier0.map { MCTelemetryFormatter.rate($0.diskWriteBytesPerSec) }
                )
                V11MetricCell(
                    titleKey: "v11.perf.logicalWrites",
                    value: tier0.map { MCTelemetryFormatter.fileBytes($0.logicalWriteBytesTotal) }
                )
            }
            .padding(.top, MCSpacing.small)
        }
    }

    private func inputAndSurfaceCard(_ snapshot: AppTelemetrySnapshot) -> some View {
        let tier1 = snapshot.tier1
        return MCSettingCard(titleKey: "v11.perf.inputSurface", systemImage: "hand.tap") {
            HStack(spacing: MCSpacing.large) {
                V11MetricCell(titleKey: "v11.perf.inputP95", value: tier1.map {
                    MCTelemetryFormatter.milliseconds(fromMicroseconds: $0.inputLatencyP95Us)
                })
                V11MetricCell(titleKey: "v11.perf.inputRate", value: tier1.map { "\($0.inputEventsPerSec)/s" })
                V11MetricCell(titleKey: "v11.perf.targetFps", value: tier1.map { "\($0.targetFps)" })
            }
            MCRowDivider()
            if let tier1 {
                if tier1.drawableWidth > 0 || tier1.drawableHeight > 0 {
                    MCSettingRow("v11.perf.drawable") {
                        let scaleText = String(format: "%.1f", tier1.drawableScale)
                        Text(verbatim: "\(tier1.drawableWidth)×\(tier1.drawableHeight) @\(scaleText)×")
                            .font(MCTypography.captionMono)
                    }
                    MCRowDivider()
                }
                if tier1.logicalWidth > 0 || tier1.logicalHeight > 0 {
                    MCSettingRow("v11.perf.logical") {
                        Text(verbatim: "\(tier1.logicalWidth)×\(tier1.logicalHeight) pt")
                            .font(MCTypography.captionMono)
                    }
                    MCRowDivider()
                }
                MCSettingRow("v11.perf.coercedDevice") {
                    Text(verbatim: "\(tier1.coercedMachine) · iOS \(tier1.coercedIOSVersion)")
                        .font(MCTypography.captionMono)
                        .lineLimit(1)
                }
            } else {
                MCNoteRow("v11.perf.noShm")
            }
        }
    }
}

/// Eyebrow + tabular value pair used in telemetry cards.
struct V11MetricCell: View {
    let titleKey: String
    let value: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(LocalizedStringKey(titleKey))
                .font(MCTypography.eyebrow)
                .textCase(.uppercase)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(verbatim: value ?? "—")
                .font(MCTypography.metricInline)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}
