//
//  MCTelemetryTile.swift
//  PlayCover
//
//  High-signal telemetry primitives: metric tiles, meters and readiness rings.
//

import SwiftUI

/// Value-type description of a single metric. Modules emit these so the shell can render
/// them in tiles, tables or inspectors without knowing the module.
struct MCMetric: Identifiable, Hashable {
    let id: String
    let titleKey: String
    let value: String
    var unit: String?
    var captionKey: String?
    var captionValue: String?
    var tone: MCTone = .neutral
    var systemImage: String = "chart.bar.xaxis"
    var progress: Double?
    var sparkline: [Double]?
}

/// Lightweight vector sparkline for live telemetry trends.
struct MCSparkline: View {
    let values: [Double]
    var tone: MCTone = .accent

    var body: some View {
        Canvas { context, size in
            guard values.count >= 2, size.width > 4, size.height > 4 else { return }
            let minVal = values.min() ?? 0
            let maxVal = values.max() ?? 1
            let span = max(maxVal - minVal, 1e-6)
            let stepX = size.width / CGFloat(values.count - 1)

            var line = Path()
            for (idx, val) in values.enumerated() {
                let x = CGFloat(idx) * stepX
                let norm = (val - minVal) / span
                let y = size.height - 2 - CGFloat(norm) * (size.height - 4)
                if idx == 0 {
                    line.move(to: CGPoint(x: x, y: y))
                } else {
                    line.addLine(to: CGPoint(x: x, y: y))
                }
            }

            var fill = line
            fill.addLine(to: CGPoint(x: size.width, y: size.height))
            fill.addLine(to: CGPoint(x: 0, y: size.height))
            fill.closeSubpath()

            context.fill(fill, with: .color(tone.color.opacity(0.16)))
            context.stroke(line, with: .color(tone.color), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
        }
        .accessibilityHidden(true)
    }
}

/// Precision telemetry tile: eyebrow label, large tabular value, optional meter and caption.
struct MCTelemetryTile: View {
    let metric: MCMetric
    var action: (() -> Void)?

    var body: some View {
        Group {
            if let action {
                Button(action: action) { tileBody }
                    .buttonStyle(.plain)
            } else {
                tileBody
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var tileBody: some View {
        VStack(alignment: .leading, spacing: MCSpacing.small) {
            HStack(spacing: MCSpacing.xSmall) {
                Image(systemName: metric.systemImage)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(metric.tone == .neutral ? Color.secondary : metric.tone.color)
                    .frame(width: 16)
                    .accessibilityHidden(true)
                Text(LocalizedStringKey(metric.titleKey))
                    .font(MCTypography.eyebrow)
                    .textCase(.uppercase)
                    .tracking(0.4)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(verbatim: metric.value)
                    .font(MCTypography.metric)
                    .contentTransition(.numericText())
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                if let unit = metric.unit {
                    Text(verbatim: unit)
                        .font(MCTypography.tabular)
                        .foregroundStyle(.secondary)
                }
            }
            if let progress = metric.progress {
                MCMeterBar(value: progress, tone: metric.tone)
            }
            if let sparkline = metric.sparkline, sparkline.count >= 2 {
                MCSparkline(values: sparkline, tone: metric.tone)
                    .frame(height: 20)
            }
            Spacer(minLength: 0)
            captionView
        }
        .padding(MCSpacing.medium)
        .frame(maxWidth: .infinity, minHeight: 112, alignment: .topLeading)
        .mcSurface(.raised, cornerRadius: MCRadius.tile)
        .contentShape(RoundedRectangle(cornerRadius: MCRadius.tile, style: .continuous))
    }

    @ViewBuilder
    private var captionView: some View {
        if let captionKey = metric.captionKey {
            Group {
                if let captionValue = metric.captionValue {
                    Text("\(Text(LocalizedStringKey(captionKey))) · \(captionValue)")
                } else {
                    Text(LocalizedStringKey(captionKey))
                }
            }
            .font(MCTypography.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
    }
}

/// Thin capsule meter with tone tint; clamps to 0…1.
struct MCMeterBar: View {
    let value: Double
    var tone: MCTone = .accent
    var height: CGFloat = 5

    var body: some View {
        GeometryReader { proxy in
            let clamped = min(max(value, 0), 1)
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.08))
                Capsule()
                    .fill(tone.color.gradient)
                    .frame(width: max(proxy.size.width * clamped, clamped > 0 ? height : 0))
            }
        }
        .frame(height: height)
        .accessibilityElement()
        .accessibilityValue(Text(verbatim: "\(Int((min(max(value, 0), 1) * 100).rounded()))%"))
    }
}

/// CleanMyMac-inspired readiness ring with a tabular percentage in the center.
struct MCReadinessRing: View {
    let score: Double
    var tone: MCTone = .positive
    var diameter: CGFloat = 96
    var lineWidth: CGFloat = 9

    var body: some View {
        let clamped = min(max(score, 0), 1)
        ZStack {
            Circle()
                .stroke(Color.primary.opacity(0.08), lineWidth: lineWidth)
            Circle()
                .trim(from: 0, to: clamped)
                .stroke(
                    AngularGradient(
                        colors: [tone.color.opacity(0.55), tone.color],
                        center: .center,
                        startAngle: .degrees(0),
                        endAngle: .degrees(360 * clamped)
                    ),
                    style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                )
                .rotationEffect(.degrees(-90))
            VStack(spacing: 0) {
                Text(verbatim: "\(Int((clamped * 100).rounded()))")
                    .font(MCTypography.metricHero)
                    .contentTransition(.numericText())
                Text(verbatim: "%")
                    .font(MCTypography.tabular)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: diameter, height: diameter)
        .animation(.snappy(duration: 0.35), value: clamped)
        .accessibilityElement()
        .accessibilityLabel(Text("studio.readiness.title"))
        .accessibilityValue(Text(verbatim: "\(Int((clamped * 100).rounded()))%"))
    }
}
