//
//  MCBudgetMeter.swift
//  PlayCover
//
//  GPU pixel-budget meter with tone banding and one-tap "fit to budget".
//

import PlayCoverCore
import SwiftUI

struct MCBudgetMeter: View {
    @Environment(\.locale) private var locale

    let budget: PixelBudget
    var compact = false
    var onFitToBudget: ((Double) -> Void)?

    private var tone: MCTone {
        switch budget.level {
        case .ok: return .positive
        case .caution: return .caution
        case .over: return .critical
        }
    }

    private var levelKey: String {
        switch budget.level {
        case .ok: return "budget.healthy"
        case .caution: return "budget.caution"
        case .over: return "budget.over"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? MCSpacing.xSmall : MCSpacing.small) {
            HStack(spacing: MCSpacing.xSmall) {
                Text("budget.title")
                    .font(compact ? .caption.weight(.semibold) : .callout.weight(.semibold))
                MCStatusPill(levelKey, tone: tone, compact: true)
                Spacer(minLength: MCSpacing.xSmall)
                Text(verbatim: MCLocalizer.format(
                    "budget.readout",
                    locale: locale,
                    budget.weightedPixels / 1_000_000,
                    budget.adaptiveLimit / 1_000_000
                ))
                .font(MCTypography.captionMono)
                .foregroundStyle(.secondary)
            }
            MCMeterBar(value: budget.ratio, tone: tone, height: compact ? 5 : 7)
            HStack(spacing: MCSpacing.small) {
                Text(verbatim: MCLocalizer.format(
                    "budget.renderedDetails",
                    locale: locale,
                    budget.renderedWidth,
                    budget.renderedHeight,
                    budget.memoryTier.label
                ))
                .font(MCTypography.captionMono)
                .foregroundStyle(.secondary)
                if budget.exceedsMaxTextureEdge {
                    Label("budget.textureEdgeWarning", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .help("budget.textureEdgeWarning.help")
                }
                Spacer(minLength: 0)
            }
            if budget.level == .over, let onFitToBudget {
                HStack(spacing: MCSpacing.small) {
                    Text("pixelBudget.suggestedScaler")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(verbatim: String(format: "%.1f×", budget.fittedScaler))
                        .font(MCTypography.tabularStrong)
                    Spacer(minLength: 0)
                    Button("budget.fit") { onFitToBudget(budget.fittedScaler) }
                        .controlSize(.small)
                        .buttonStyle(.bordered)
                }
            }
        }
        .accessibilityElement(children: .contain)
    }
}
