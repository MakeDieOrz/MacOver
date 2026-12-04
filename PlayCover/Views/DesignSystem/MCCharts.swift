//
//  MCCharts.swift
//  PlayCover
//
//  Swift Charts wrappers tuned for live telemetry: line/area series with reference rules,
//  categorical histograms and a heat cell for matrices.
//

import Charts
import SwiftUI

struct MCReferenceLine: Identifiable, Hashable {
    let id: String
    let label: String
    let value: Double
    var tone: MCTone = .neutral
}

/// Time-ordered series rendered as a smoothed line over a soft area fill.
struct MCLineChart: View {
    let values: [Double]
    var tone: MCTone = .accent
    var references: [MCReferenceLine] = []
    var yDomain: ClosedRange<Double>?
    var height: CGFloat = 140

    private struct Sample: Identifiable {
        let id: Int
        let value: Double
    }

    var body: some View {
        let samples = values.enumerated().map { Sample(id: $0.offset, value: $0.element) }
        Group {
            if samples.count >= 2 {
                chart(samples)
            } else {
                Text("studio.chart.collecting")
                    .font(MCTypography.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(height: height)
        .accessibilityElement()
        .accessibilityLabel(Text("studio.chart.series"))
        .accessibilityValue(Text(verbatim: values.last.map { String(format: "%.1f", $0) } ?? "—"))
    }

    @ViewBuilder
    private func chart(_ samples: [Sample]) -> some View {
        let base = Chart {
            ForEach(samples) { sample in
                AreaMark(x: .value("t", sample.id), y: .value("v", sample.value))
                    .interpolationMethod(.monotone)
                    .foregroundStyle(
                        LinearGradient(
                            colors: [tone.color.opacity(0.28), tone.color.opacity(0.02)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                LineMark(x: .value("t", sample.id), y: .value("v", sample.value))
                    .interpolationMethod(.monotone)
                    .foregroundStyle(tone.color)
                    .lineStyle(StrokeStyle(lineWidth: 1.8, lineCap: .round))
            }
            ForEach(references) { reference in
                RuleMark(y: .value("ref", reference.value))
                    .foregroundStyle(reference.tone.color.opacity(0.8))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                    .annotation(position: .top, alignment: .leading, spacing: 2) {
                        Text(verbatim: reference.label)
                            .font(.system(size: 9, weight: .semibold, design: .monospaced))
                            .foregroundStyle(reference.tone.color)
                    }
            }
        }
        .chartXAxis(.hidden)
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { _ in
                AxisGridLine().foregroundStyle(Color.primary.opacity(0.08))
                AxisValueLabel().font(.system(size: 9, design: .monospaced))
            }
        }
        if let yDomain {
            base.chartYScale(domain: yDomain)
        } else {
            base
        }
    }
}

struct MCHistogramBin: Identifiable, Hashable {
    let id: String
    let label: String
    let count: Int
    var tone: MCTone = .accent
}

struct MCHistogram: View {
    let bins: [MCHistogramBin]
    var height: CGFloat = 120

    var body: some View {
        Chart(bins) { bin in
            BarMark(x: .value("bin", bin.label), y: .value("count", bin.count))
                .foregroundStyle(bin.tone.color.gradient)
                .cornerRadius(3)
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { _ in
                AxisGridLine().foregroundStyle(Color.primary.opacity(0.08))
                AxisValueLabel().font(.system(size: 9, design: .monospaced))
            }
        }
        .chartXAxis {
            AxisMarks { _ in
                AxisValueLabel().font(.system(size: 9, design: .monospaced))
            }
        }
        .frame(height: height)
        .accessibilityElement(children: .combine)
    }
}

/// Matrix cell: title, total, routine/security split and a rate, tinted by intensity.
struct MCHeatCell: View {
    let title: String
    let code: String
    let total: UInt64
    let routine: UInt64
    let security: UInt64
    let ratePerSecond: Double
    var intensity: Double
    var isSelected = false

    var body: some View {
        let clamped = min(max(intensity, 0), 1)
        VStack(alignment: .leading, spacing: MCSpacing.xSmall) {
            HStack(spacing: MCSpacing.xxSmall) {
                Text(verbatim: title)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                Spacer(minLength: 0)
                Text(verbatim: code)
                    .font(.system(size: 8, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Text(verbatim: MCTelemetryFormatter.compactCount(total))
                .font(MCTypography.metricInline)
            GeometryReader { proxy in
                let sum = max(Double(routine + security), 1)
                HStack(spacing: 1) {
                    Rectangle().fill(MCTone.info.color)
                        .frame(width: proxy.size.width * Double(routine) / sum)
                    Rectangle().fill(MCTone.caution.color)
                }
                .clipShape(Capsule())
                .opacity(total == 0 ? 0.25 : 1)
            }
            .frame(height: 4)
            Text(verbatim: String(format: "%.1f/s", ratePerSecond))
                .font(MCTypography.captionMono)
                .foregroundStyle(.secondary)
        }
        .padding(MCSpacing.small)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: MCRadius.control, style: .continuous)
                .fill(MCTone.caution.color.opacity(0.04 + clamped * 0.22))
        )
        .overlay(
            RoundedRectangle(cornerRadius: MCRadius.control, style: .continuous)
                .strokeBorder(
                    isSelected ? Color.accentColor : Color.primary.opacity(0.08),
                    lineWidth: isSelected ? 2 : 0.75
                )
        )
        .accessibilityElement(children: .combine)
    }
}
