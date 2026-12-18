//
//  StudioPerformanceView.swift
//  PlayCover
//
//  Per-app performance studio: frame pacing, FPS distribution, GPU/shaders, input latency,
//  memory vs simulated Jetsam, CPU & I/O and the virtual display surface.
//

import PlayCoverTelemetry
import SwiftUI

enum StudioPerformanceModel {
    /// FPS bands used by the distribution histogram.
    static func fpsBins(_ samples: [Double]) -> [MCHistogramBin] {
        let bands: [(String, Range<Double>, MCTone)] = [
            ("<30", 0..<30, .critical),
            ("30–45", 30..<45, .caution),
            ("45–58", 45..<58, .caution),
            ("58–62", 58..<62, .positive),
            ("62–90", 62..<90, .positive),
            ("90–118", 90..<118, .info),
            ("≥118", 118..<Double.greatestFiniteMagnitude, .info)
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

struct StudioPerformanceView: View {
    @Environment(PlayCoverDependencies.self) private var dependencies
    @Environment(\.locale) private var locale

    var app: PlayApp

    private var bundleID: String { app.info.bundleIdentifier }

    var body: some View {
        let store = dependencies.telemetryStore
        let channel = store.channel(for: bundleID)
        let snapshot = channel.snapshot
        let history = Array(channel.history.suffix(120))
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
                    titleKey: "studio.perf.idle.title",
                    messageKey: "studio.perf.idle.message",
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
            let label = MCLocalizer.format("studio.perf.targetLabel", locale: locale, Int(target))
            references.append(MCReferenceLine(id: "target", label: label, value: target, tone: .info))
        }
        return MCSettingCard(
            titleKey: "studio.perf.framePacing",
            systemImage: "speedometer",
            tone: StudioPerformanceModel.fpsTone(fps, target: target)
        ) {
            VStack(alignment: .leading, spacing: 0) {
                MCLineChart(values: history.map(\.fps), tone: .positive, references: references)
                HStack(spacing: MCSpacing.large) {
                    StudioMetricCell(
                        titleKey: "studio.telemetry.fps",
                        value: fps > 0 ? String(format: "%.1f", fps) : nil
                    )
                    StudioMetricCell(
                        titleKey: "studio.telemetry.frameP95",
                        value: tier1.flatMap {
                            $0.frameTimeP95Us > 0
                                ? MCTelemetryFormatter.milliseconds(fromMicroseconds: $0.frameTimeP95Us)
                                : nil
                        }
                    )
                    StudioMetricCell(
                        titleKey: "studio.perf.frameP99",
                        value: tier1.flatMap {
                            $0.frameTimeP99Us > 0
                                ? MCTelemetryFormatter.milliseconds(fromMicroseconds: $0.frameTimeP99Us)
                                : nil
                        }
                    )
                    StudioMetricCell(titleKey: "studio.perf.hitches", value: tier1.map { "\($0.hitchesTotal)" })
                }
                .padding(.top, MCSpacing.small)
            }
            if tier1 != nil && fps <= 0 {
                MCNoteRow("studio.perf.nonMetalNote")
            }
        }
    }

    private func distributionCard(_ history: [TelemetryHistoryPoint]) -> some View {
        MCSettingCard(
            titleKey: "studio.perf.fpsDistribution",
            subtitleKey: "studio.perf.fpsDistribution.subtitle",
            systemImage: "chart.bar"
        ) {
            MCHistogram(bins: StudioPerformanceModel.fpsBins(history.map(\.fps)))
        }
    }

    private func gpuCard(
        _ snapshot: AppTelemetrySnapshot,
        history: [TelemetryHistoryPoint],
        gpu: HostGPUMetrics
    ) -> some View {
        let tier1 = snapshot.tier1
        return MCSettingCard(titleKey: "studio.perf.gpu", systemImage: "cpu.fill", tone: .accent) {
            VStack(alignment: .leading, spacing: 0) {
                MCLineChart(values: history.map(\.gpuFrameMs), tone: .accent, height: 110)
                HStack(spacing: MCSpacing.large) {
                    StudioMetricCell(titleKey: "studio.perf.gpuFrame", value: tier1.map {
                        MCTelemetryFormatter.milliseconds(fromMicroseconds: $0.gpuFrameUs)
                    })
                    StudioMetricCell(titleKey: "studio.perf.kernelWait", value: tier1.map {
                        MCTelemetryFormatter.milliseconds(fromMicroseconds: $0.kernelWaitUs)
                    })
                    StudioMetricCell(titleKey: "studio.perf.shaders", value: tier1.map { "\($0.shaderCompileCount)" })
                    StudioMetricCell(titleKey: "studio.perf.maxCompile", value: tier1.map {
                        MCTelemetryFormatter.milliseconds(fromMicroseconds: $0.maxSingleCompileUs)
                    })
                }
                .padding(.top, MCSpacing.small)
            }
            HStack(spacing: MCSpacing.large) {
                StudioMetricCell(titleKey: "studio.telemetry.hostGPU", value: "\(gpu.deviceUtilizationPercent)%")
                StudioMetricCell(titleKey: "studio.perf.renderer", value: "\(gpu.rendererUtilizationPercent)%")
                StudioMetricCell(titleKey: "studio.perf.tiler", value: "\(gpu.tilerUtilizationPercent)%")
                StudioMetricCell(titleKey: "studio.perf.thermal", value: gpu.hostThermalState)
            }
            .padding(.top, MCSpacing.small)
        }
    }

    private func memoryCard(_ snapshot: AppTelemetrySnapshot, history: [TelemetryHistoryPoint]) -> some View {
        let tier0 = snapshot.tier0
        let tone = tier0.map { StudioLiveStrip.jetsamTone($0.jetsamPressure) } ?? .neutral
        return MCSettingCard(
            titleKey: "studio.perf.memory",
            systemImage: "memorychip",
            tone: tone,
            showsDividers: false
        ) {
            MCLineChart(values: history.map(\.memoryMB), tone: .info, height: 110)
            if let tier0, tier0.spoofedRamBytes > 0 {
                HStack(spacing: MCSpacing.small) {
                    Text("studio.perf.jetsam")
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
                StudioMetricCell(
                    titleKey: "studio.perf.footprint",
                    value: tier0.map { MCTelemetryFormatter.bytes($0.physFootprintBytes) }
                )
                StudioMetricCell(
                    titleKey: "studio.perf.peak",
                    value: tier0.map { MCTelemetryFormatter.bytes($0.peakFootprintBytes) }
                )
                StudioMetricCell(
                    titleKey: "studio.perf.spoofedRAM",
                    value: tier0.map { MCTelemetryFormatter.bytes($0.spoofedRamBytes) }
                )
                StudioMetricCell(titleKey: "studio.perf.threads", value: tier0.map { "\($0.threadCount)" })
            }
            .padding(.top, MCSpacing.small)
        }
    }

    private func cpuCard(_ snapshot: AppTelemetrySnapshot, history: [TelemetryHistoryPoint]) -> some View {
        let tier0 = snapshot.tier0
        return MCSettingCard(
            titleKey: "studio.perf.cpu",
            systemImage: "gauge.with.dots.needle.33percent",
            showsDividers: false
        ) {
            MCLineChart(values: history.map(\.cpuPercent), tone: .accent, height: 110)
            HStack(spacing: MCSpacing.large) {
                StudioMetricCell(
                    titleKey: "studio.telemetry.cpu",
                    value: tier0.map { String(format: "%.0f%%", $0.cpuPercent) }
                )
                StudioMetricCell(
                    titleKey: "studio.perf.hostCPU",
                    value: tier0.map { String(format: "%.0f%%", $0.hostCPUPercent) }
                )
                StudioMetricCell(
                    titleKey: "studio.perf.wakeups",
                    value: tier0.map { String(format: "%.0f/s", $0.interruptWakeupsPerSec) }
                )
            }
            .padding(.top, MCSpacing.small)
            HStack(spacing: MCSpacing.large) {
                StudioMetricCell(
                    titleKey: "studio.perf.diskRead",
                    value: tier0.map { MCTelemetryFormatter.rate($0.diskReadBytesPerSec) }
                )
                StudioMetricCell(
                    titleKey: "studio.perf.diskWrite",
                    value: tier0.map { MCTelemetryFormatter.rate($0.diskWriteBytesPerSec) }
                )
                StudioMetricCell(
                    titleKey: "studio.perf.logicalWrites",
                    value: tier0.map { MCTelemetryFormatter.fileBytes($0.logicalWriteBytesTotal) }
                )
            }
            .padding(.top, MCSpacing.small)
        }
    }

    private func inputAndSurfaceCard(_ snapshot: AppTelemetrySnapshot) -> some View {
        let tier1 = snapshot.tier1
        return MCSettingCard(titleKey: "studio.perf.inputSurface", systemImage: "hand.tap") {
            HStack(spacing: MCSpacing.large) {
                StudioMetricCell(titleKey: "studio.perf.inputP95", value: tier1.map {
                    MCTelemetryFormatter.milliseconds(fromMicroseconds: $0.inputLatencyP95Us)
                })
                StudioMetricCell(titleKey: "studio.perf.inputRate", value: tier1.map { "\($0.inputEventsPerSec)/s" })
                StudioMetricCell(titleKey: "studio.perf.targetFps", value: tier1.map { "\($0.targetFps)" })
            }
            if let tier1 {
                if tier1.drawableWidth > 0 || tier1.drawableHeight > 0 {
                    MCSettingRow("studio.perf.drawable") {
                        let scaleText = String(format: "%.1f", tier1.drawableScale)
                        Text(verbatim: "\(tier1.drawableWidth)×\(tier1.drawableHeight) @\(scaleText)×")
                            .font(MCTypography.captionMono)
                    }
                }
                if tier1.logicalWidth > 0 || tier1.logicalHeight > 0 {
                    MCSettingRow("studio.perf.logical") {
                        Text(verbatim: "\(tier1.logicalWidth)×\(tier1.logicalHeight) pt")
                            .font(MCTypography.captionMono)
                    }
                }
                MCSettingRow("studio.perf.coercedDevice") {
                    Text(verbatim: "\(tier1.coercedMachine) · iOS \(tier1.coercedIOSVersion)")
                        .font(MCTypography.captionMono)
                        .lineLimit(1)
                }
            } else {
                MCNoteRow("studio.perf.noShm")
            }
        }
    }
}

/// Eyebrow + tabular value pair used in telemetry cards.
struct StudioMetricCell: View {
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
