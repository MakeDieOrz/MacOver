//
//  StudioDropTargetOverlay.swift
//  PlayCover
//
//  1.1 drag-and-drop install target shown while an .ipa hovers over the window.
//

import SwiftUI

struct StudioDropTargetOverlay: View {
    var body: some View {
        ZStack {
            RadialGradient(
                colors: [Color.accentColor.opacity(0.18), Color.accentColor.opacity(0.03)],
                center: .center,
                startRadius: 24,
                endRadius: 360
            )
            .ignoresSafeArea()
            VStack(spacing: MCSpacing.medium) {
                ZStack {
                    Circle()
                        .fill(Color.accentColor.opacity(0.16))
                        .frame(width: 84, height: 84)
                    Image(systemName: "square.and.arrow.down.on.square")
                        .font(.system(size: 34, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                }
                Text("studio.drop.title")
                    .font(MCTypography.title)
                Text("studio.drop.subtitle")
                    .font(MCTypography.body)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 48)
            .padding(.vertical, MCSpacing.canvas)
            .mcGlass(in: RoundedRectangle(cornerRadius: MCRadius.hero, style: .continuous), backing: 0.85)
            .overlay(
                RoundedRectangle(cornerRadius: MCRadius.hero, style: .continuous)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [8, 6]))
            )
        }
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("studio.dropTarget")
    }
}
