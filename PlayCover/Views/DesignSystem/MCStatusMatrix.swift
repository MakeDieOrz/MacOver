//
//  MCStatusMatrix.swift
//  PlayCover
//
//  Surge-style structured status matrix: dense, scannable rows of checks.
//

import SwiftUI

/// One check in a status matrix.
struct MCStatusCheck: Identifiable, Hashable {
    let id: String
    let titleKey: String
    let detail: String
    var tone: MCTone = .neutral
    var systemImage: String = "circle"
}

/// Adaptive two-column matrix of checks. Collapses to one column in narrow containers.
struct MCStatusMatrix: View {
    let checks: [MCStatusCheck]
    var minimumColumnWidth: CGFloat = 230

    var body: some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: minimumColumnWidth), spacing: MCSpacing.small)],
            alignment: .leading,
            spacing: MCSpacing.small
        ) {
            ForEach(checks) { check in
                MCStatusMatrixRow(check: check)
            }
        }
    }
}

struct MCStatusMatrixRow: View {
    let check: MCStatusCheck

    var body: some View {
        HStack(spacing: MCSpacing.small) {
            Image(systemName: check.systemImage)
                .font(.callout.weight(.medium))
                .foregroundStyle(.secondary)
                .frame(width: 20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(LocalizedStringKey(check.titleKey))
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                Text(verbatim: check.detail)
                    .font(MCTypography.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: MCSpacing.xxSmall)
            Image(systemName: check.tone.symbol)
                .font(.caption)
                .foregroundStyle(check.tone.color)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, MCSpacing.small)
        .padding(.vertical, MCSpacing.xSmall)
        .mcSurface(.sunken, cornerRadius: MCRadius.control)
        .accessibilityElement(children: .combine)
    }
}
