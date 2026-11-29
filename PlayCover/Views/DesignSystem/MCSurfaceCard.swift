//
//  MCSurfaceCard.swift
//  PlayCover
//
//  Layered surfaces: the spatial foundation of the MacOver 1.1 interface.
//

import SwiftUI

/// Applies an elevation-aware surface (fill + hairline stroke + soft shadow) and an optional
/// ambient tone wash to any view.
struct MCSurfaceModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.mcForceHighContrast) private var forceHighContrast

    let elevation: MCElevation
    let tone: MCTone?
    let cornerRadius: CGFloat
    let isSelected: Bool

    func body(content: Content) -> some View {
        let palette = MCPalette(colorScheme: colorScheme, contrast: contrast, forceHighContrast: forceHighContrast)
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .background {
                ZStack {
                    shape.fill(palette.surfaceFill(elevation))
                    if let tone {
                        shape.fill(palette.ambientWash(tone))
                    }
                }
                .shadow(
                    color: palette.shadowColor(elevation),
                    radius: palette.shadowRadius(elevation),
                    y: palette.shadowRadius(elevation) / 3
                )
            }
            .overlay {
                shape.strokeBorder(
                    isSelected ? Color.accentColor : palette.stroke(elevation),
                    lineWidth: isSelected ? 2 : (palette.highContrast ? 1 : 0.75)
                )
            }
    }
}

extension View {
    func mcSurface(
        _ elevation: MCElevation = .raised,
        tone: MCTone? = nil,
        cornerRadius: CGFloat = MCRadius.card,
        isSelected: Bool = false
    ) -> some View {
        modifier(MCSurfaceModifier(
            elevation: elevation,
            tone: tone,
            cornerRadius: cornerRadius,
            isSelected: isSelected
        ))
    }
}

/// Generic card container with consistent padding and surface treatment.
struct MCSurfaceCard<Content: View>: View {
    var elevation: MCElevation = .raised
    var tone: MCTone?
    var padding: CGFloat = MCSpacing.large
    var cornerRadius: CGFloat = MCRadius.card
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .mcSurface(elevation, tone: tone, cornerRadius: cornerRadius)
    }
}

/// Serene full-bleed canvas backdrop: a barely-there tone wash at the top edge that gives
/// detail panes depth without competing with content.
struct MCCanvasBackdrop: View {
    var tone: MCTone = .accent

    var body: some View {
        MCPaletteReader { palette in
            LinearGradient(
                colors: [
                    tone.color.opacity(palette.highContrast ? 0 : (palette.colorScheme == .dark ? 0.10 : 0.06)),
                    Color.clear
                ],
                startPoint: .top,
                endPoint: .center
            )
            .ignoresSafeArea()
        }
        .accessibilityHidden(true)
    }
}
