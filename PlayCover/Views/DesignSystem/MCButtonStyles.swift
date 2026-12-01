//
//  MCButtonStyles.swift
//  PlayCover
//
//  Deterministic CTA styles for Studio panels: solid tinted primary capsules and quiet
//  secondary capsules that read clearly over glass in Light, Dark and Increased Contrast.
//

import SwiftUI

struct MCProminentButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    var tint: Color = .accentColor
    var height: CGFloat = 32

    private var resolvedFill: Color {
        if tint == .accentColor {
            return Color(red: 0.07, green: 0.44, blue: 0.84)
        }
        if tint == .orange {
            return Color(red: 0.82, green: 0.42, blue: 0.02)
        }
        return tint.mix(with: .black, by: 0.08)
    }

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.callout.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, MCSpacing.medium)
            .padding(.vertical, MCSpacing.xxSmall)
            .frame(minHeight: height)
            .mcInteractiveGlass(in: Capsule(), tint: resolvedFill, fallbackFill: resolvedFill)
            .contentShape(Capsule())
            .opacity(isEnabled ? (configuration.isPressed ? 0.85 : 1) : 0.5)
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .animation(.snappy(duration: 0.12), value: configuration.isPressed)
    }
}

struct MCSecondaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    var height: CGFloat = 32

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.callout.weight(.medium))
            .foregroundStyle(.primary)
            .padding(.horizontal, MCSpacing.medium)
            .padding(.vertical, MCSpacing.xxSmall)
            .frame(minHeight: height)
            .mcInteractiveGlass(in: Capsule(), fallbackFill: Color.primary.opacity(0.10))
            .contentShape(Capsule())
            .opacity(isEnabled ? (configuration.isPressed ? 0.85 : 1) : 0.5)
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .animation(.snappy(duration: 0.12), value: configuration.isPressed)
    }
}

extension ButtonStyle where Self == MCProminentButtonStyle {
    static var mcProminent: MCProminentButtonStyle { MCProminentButtonStyle() }

    static func mcProminent(tint: Color, height: CGFloat = 32) -> MCProminentButtonStyle {
        MCProminentButtonStyle(tint: tint, height: height)
    }
}

extension ButtonStyle where Self == MCSecondaryButtonStyle {
    static var mcSecondary: MCSecondaryButtonStyle { MCSecondaryButtonStyle() }
}
