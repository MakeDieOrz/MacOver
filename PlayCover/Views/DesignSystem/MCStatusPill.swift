//
//  MCStatusPill.swift
//  PlayCover
//
//  Compact status primitives: pills, dots and keycaps.
//

import SwiftUI

/// Capsule status indicator: tone-tinted fill, glyph + label so color is never the only signal.
struct MCStatusPill: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.mcForceHighContrast) private var forceHighContrast

    let title: Text
    var tone: MCTone = .neutral
    var systemImage: String?
    var compact = false

    init(_ titleKey: String, tone: MCTone = .neutral, systemImage: String? = nil, compact: Bool = false) {
        self.title = Text(LocalizedStringKey(titleKey))
        self.tone = tone
        self.systemImage = systemImage
        self.compact = compact
    }

    init(verbatim: String, tone: MCTone = .neutral, systemImage: String? = nil, compact: Bool = false) {
        self.title = Text(verbatim: verbatim)
        self.tone = tone
        self.systemImage = systemImage
        self.compact = compact
    }

    var body: some View {
        let palette = MCPalette(colorScheme: colorScheme, contrast: contrast, forceHighContrast: forceHighContrast)
        HStack(spacing: compact ? 3 : 4) {
            Image(systemName: systemImage ?? tone.symbol)
                .font(.system(size: compact ? 8 : 9, weight: .bold))
                .accessibilityHidden(true)
            title
                .font(compact ? .caption2.weight(.semibold) : .caption.weight(.semibold))
                .lineLimit(1)
        }
        .foregroundStyle(palette.toneForeground(tone))
        .padding(.horizontal, compact ? 6 : 8)
        .padding(.vertical, compact ? 2 : 3)
        .background(Capsule().fill(palette.toneFill(tone)))
        .overlay {
            if palette.highContrast {
                Capsule().strokeBorder(palette.toneForeground(tone), lineWidth: 1)
            }
        }
        .fixedSize()
        .accessibilityElement(children: .combine)
    }
}

/// Small live status dot; pulses while `isLive` so running state reads at a glance.
struct MCStatusDot: View {
    var tone: MCTone = .positive
    var isLive = false
    var size: CGFloat = 7

    var body: some View {
        Circle()
            .fill(tone.color)
            .frame(width: size, height: size)
            .overlay {
                if isLive {
                    Circle()
                        .stroke(tone.color.opacity(0.35), lineWidth: 3)
                        .scaleEffect(1.6)
                }
            }
            .accessibilityHidden(true)
    }
}

/// Keyboard hint keycap (e.g. ⌘F) used to make shortcuts discoverable.
struct MCKeycap: View {
    let keys: String

    var body: some View {
        Text(verbatim: keys)
            .font(.system(size: 10, weight: .medium, design: .rounded))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(Color.primary.opacity(0.06))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
            )
            .accessibilityHidden(true)
    }
}
