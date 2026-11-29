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

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.callout.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, MCSpacing.medium)
            .frame(minHeight: height)
            .background(Capsule().fill(tint.gradient))
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5))
            .contentShape(Capsule())
            .opacity(isEnabled ? (configuration.isPressed ? 0.82 : 1) : 0.5)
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
            .frame(minHeight: height)
            .background(Capsule().fill(Color.primary.opacity(configuration.isPressed ? 0.12 : 0.07)))
            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75))
            .contentShape(Capsule())
            .opacity(isEnabled ? 1 : 0.5)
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
