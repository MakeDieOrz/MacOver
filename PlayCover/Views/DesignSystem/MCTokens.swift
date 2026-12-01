//
//  MCTokens.swift
//  PlayCover
//
//  MacOver Design System ("MC") — semantic design tokens for the 1.1 interface.
//  Tokens are intentionally semantic (what a value means) rather than literal
//  (what it looks like) so Light, Dark and Increased Contrast resolve from one source.
//

import SwiftUI

/// 4-pt spacing scale. Prefer these over literals so density stays coherent.
enum MCSpacing {
    static let hairline: CGFloat = 2
    static let xxSmall: CGFloat = 4
    static let xSmall: CGFloat = 6
    static let small: CGFloat = 8
    static let medium: CGFloat = 12
    static let large: CGFloat = 16
    static let xLarge: CGFloat = 20
    static let section: CGFloat = 24
    static let canvas: CGFloat = 28
}

/// Continuous corner radii, from dense chips up to hero surfaces.
enum MCRadius {
    static let chip: CGFloat = 6
    static let control: CGFloat = 8
    static let tile: CGFloat = 12
    static let card: CGFloat = 16
    static let hero: CGFloat = 22
}

/// Typography roles. Every numeric role uses tabular (monospaced) digits so telemetry
/// columns never jitter while values update.
enum MCTypography {
    static let heroTitle = Font.system(.title, design: .rounded).weight(.semibold)
    static let title = Font.title3.weight(.semibold)
    static let sectionTitle = Font.headline
    static let eyebrow = Font.caption2.weight(.semibold)
    static let body = Font.callout
    static let caption = Font.caption
    static let metricHero = Font.system(size: 30, weight: .semibold, design: .rounded).monospacedDigit()
    static let metric = Font.system(size: 22, weight: .semibold, design: .rounded).monospacedDigit()
    static let metricInline = Font.system(.callout, design: .rounded).weight(.medium).monospacedDigit()
    static let tabular = Font.system(.caption, design: .monospaced)
    static let tabularStrong = Font.system(.caption, design: .monospaced).weight(.semibold)
    static let captionMono = Font.system(.caption, design: .monospaced)
}

/// Semantic status tones shared by pills, tiles, matrices and readiness rings.
enum MCTone: String, CaseIterable, Hashable, Sendable {
    case neutral
    case accent
    case positive
    case caution
    case critical
    case info

    var color: Color {
        switch self {
        case .neutral: return .secondary
        case .accent: return .accentColor
        case .positive: return .green
        case .caution: return .orange
        case .critical: return .red
        case .info: return .blue
        }
    }

    /// Default glyph for the tone so status is never conveyed by color alone.
    var symbol: String {
        switch self {
        case .neutral: return "circle.dotted"
        case .accent: return "sparkle"
        case .positive: return "checkmark.circle.fill"
        case .caution: return "exclamationmark.triangle.fill"
        case .critical: return "xmark.octagon.fill"
        case .info: return "info.circle.fill"
        }
    }

    /// Weight used by readiness scoring: how much a check in this tone counts as "healthy".
    var healthWeight: Double {
        switch self {
        case .positive, .info, .accent: return 1
        case .neutral: return 0.75
        case .caution: return 0.4
        case .critical: return 0
        }
    }

    /// Severity rank used to roll many tones up into a single headline tone.
    var severity: Int {
        switch self {
        case .critical: return 4
        case .caution: return 3
        case .neutral: return 1
        case .info, .accent: return 1
        case .positive: return 0
        }
    }

    static func worst(of tones: [MCTone]) -> MCTone {
        tones.max(by: { $0.severity < $1.severity }) ?? .positive
    }
}

/// Spatial depth levels. Higher levels read as closer to the viewer.
enum MCElevation: Int, CaseIterable, Sendable {
    case sunken
    case flat
    case raised
    case floating
}

/// Resolves semantic surfaces for the current appearance and contrast.
struct MCPalette {
    let colorScheme: ColorScheme
    let highContrast: Bool

    init(colorScheme: ColorScheme, contrast: ColorSchemeContrast, forceHighContrast: Bool = false) {
        self.colorScheme = colorScheme
        self.highContrast = contrast == .increased || forceHighContrast
    }

    private var isDark: Bool { colorScheme == .dark }

    func surfaceFill(_ elevation: MCElevation) -> Color {
        let base: Color = isDark ? .white : .black
        let lightAlpha: [MCElevation: Double] = [.sunken: 0.045, .flat: 0.025, .raised: 0.035, .floating: 0.05]
        let darkAlpha: [MCElevation: Double] = [.sunken: 0.03, .flat: 0.045, .raised: 0.065, .floating: 0.09]
        let alpha = (isDark ? darkAlpha : lightAlpha)[elevation] ?? 0.04
        if elevation == .raised || elevation == .floating, !isDark {
            return Color.white.opacity(highContrast ? 1 : 0.72)
        }
        return base.opacity(highContrast ? alpha * 1.8 : alpha)
    }

    func stroke(_ elevation: MCElevation) -> Color {
        if highContrast {
            return Color.primary.opacity(isDark ? 0.55 : 0.45)
        }
        switch elevation {
        case .sunken: return Color.primary.opacity(0.06)
        case .flat: return Color.primary.opacity(isDark ? 0.08 : 0.06)
        case .raised: return Color.primary.opacity(isDark ? 0.12 : 0.08)
        case .floating: return Color.primary.opacity(isDark ? 0.16 : 0.10)
        }
    }

    func shadowColor(_ elevation: MCElevation) -> Color {
        switch elevation {
        case .sunken, .flat: return .clear
        case .raised: return Color.black.opacity(isDark ? 0.28 : 0.06)
        case .floating: return Color.black.opacity(isDark ? 0.4 : 0.12)
        }
    }

    func shadowRadius(_ elevation: MCElevation) -> CGFloat {
        switch elevation {
        case .sunken, .flat: return 0
        case .raised: return 6
        case .floating: return 16
        }
    }

    /// Soft tone wash used behind hero surfaces (CleanMyMac-style ambient glow).
    func ambientWash(_ tone: MCTone) -> LinearGradient {
        let strength = highContrast ? 0.08 : (isDark ? 0.22 : 0.14)
        return LinearGradient(
            colors: [tone.color.opacity(strength), tone.color.opacity(strength * 0.15)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    func toneFill(_ tone: MCTone) -> Color {
        tone.color.opacity(highContrast ? 0.28 : (isDark ? 0.2 : 0.13))
    }

    func toneForeground(_ tone: MCTone) -> Color {
        tone == .neutral ? Color.primary.opacity(highContrast ? 0.95 : 0.7) : tone.color
    }
}

/// Reads the current palette from the environment.
struct MCPaletteReader<Content: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.mcForceHighContrast) private var forceHighContrast
    @ViewBuilder var content: (MCPalette) -> Content

    var body: some View {
        content(MCPalette(colorScheme: colorScheme, contrast: contrast, forceHighContrast: forceHighContrast))
    }
}

/// Studio chrome metrics shared by the rail, drawer and dock.
enum MCStudioMetrics {
    static let railMinWidth: CGFloat = 200
    static let railIdealWidth: CGFloat = 216
    static let railMaxWidth: CGFloat = 280
    static let railExpandedThreshold: CGFloat = 150
    static let drawerWidth: CGFloat = 320
    static let drawerCompactWidth: CGFloat = 300
    static let drawerPinThreshold: CGFloat = 1340
    static let dockHeight: CGFloat = 48
    static let dockIdleHeight: CGFloat = 28
    static let compactCanvasThreshold: CGFloat = 760
}

/// Test/preview override forcing the increased-contrast palette (the system value is read-only).
nonisolated struct MCForceHighContrastKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    nonisolated var mcForceHighContrast: Bool {
        get { self[MCForceHighContrastKey.self] }
        set { self[MCForceHighContrastKey.self] = newValue }
    }
}
