//
//  MCGlass.swift
//  PlayCover
//
//  Liquid Glass surfaces for Studio chrome (rail, drawer, dock, palette) with an opaque,
//  high-contrast fallback when Reduce Transparency or Increase Contrast is on.
//

import SwiftUI

struct MCGlassModifier<GlassShape: InsettableShape>: ViewModifier {
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.mcForceHighContrast) private var forceHighContrast

    let shape: GlassShape
    var tint: Color?
    var interactive = false
    /// Opacity of a window-colored underlay so dense content stays legible beneath glass.
    var backing: Double = 0

    private var usesSolidFallback: Bool {
        reduceTransparency || contrast == .increased || forceHighContrast
    }

    func body(content: Content) -> some View {
        if usesSolidFallback {
            content
                .background(shape.fill(Color(nsColor: .windowBackgroundColor)))
                .overlay(shape.strokeBorder(Color.primary.opacity(0.55), lineWidth: 1))
        } else {
            content
                .background {
                    ZStack {
                        if backing > 0 {
                            shape.fill(Color(nsColor: .windowBackgroundColor).opacity(backing))
                        }
                        Color.clear.glassEffect(glass, in: shape)
                        if let tint {
                            shape.fill(tint)
                        }
                    }
                }
                .overlay {
                    if backing > 0 {
                        shape.strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75)
                    }
                }
        }
    }

    private var glass: Glass {
        MCGlassStyle.resolvedGlass(interactive: interactive)
    }
}

/// Applies Liquid Glass behind interactive controls such as buttons, chips, and pills,
/// while preserving crisp contrast and falling back to an opaque fill when needed.
struct MCInteractiveGlassModifier<GlassShape: InsettableShape>: ViewModifier {
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.mcForceHighContrast) private var forceHighContrast

    let shape: GlassShape
    var tint: Color?
    var fallbackFill: Color?

    private var usesSolidFallback: Bool {
        reduceTransparency || contrast == .increased || forceHighContrast
    }

    func body(content: Content) -> some View {
        if usesSolidFallback {
            content
                .background(shape.fill(fallbackFill ?? tint ?? Color.primary.opacity(0.12)))
                .overlay(shape.strokeBorder(Color.primary.opacity(0.45), lineWidth: 1))
        } else {
            content
                .background {
                    ZStack {
                        Color.clear.glassEffect(MCGlassStyle.resolvedGlass(interactive: true), in: shape)
                        if let tint {
                            shape.fill(tint)
                        }
                    }
                }
                .overlay {
                    if tint != nil {
                        shape.strokeBorder(
                            LinearGradient(
                                colors: [Color.white.opacity(0.36), Color.white.opacity(0.10)],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 0.75
                        )
                    } else {
                        shape.strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.5)
                    }
                }
        }
    }
}

private enum MCGlassStyle {
    static func resolvedGlass(interactive: Bool) -> Glass {
        interactive ? Glass.regular.interactive() : Glass.regular
    }
}

extension View {
    func mcGlass<GlassShape: InsettableShape>(
        in shape: GlassShape,
        tint: Color? = nil,
        interactive: Bool = false,
        backing: Double = 0
    ) -> some View {
        modifier(MCGlassModifier(shape: shape, tint: tint, interactive: interactive, backing: backing))
    }

    func mcInteractiveGlass<GlassShape: InsettableShape>(
        in shape: GlassShape,
        tint: Color? = nil,
        fallbackFill: Color? = nil
    ) -> some View {
        modifier(MCInteractiveGlassModifier(shape: shape, tint: tint, fallbackFill: fallbackFill))
    }
}

/// Resolves a localization key against the bundle matching SwiftUI's `\.locale`
/// (Foundation would otherwise fall back to the process language).
enum MCLocalizer {
    static func localized(_ key: String, locale: Locale) -> String {
        bundle(for: locale).localizedString(forKey: key, value: nil, table: nil)
    }

    static func format(_ key: String, locale: Locale, _ arguments: CVarArg...) -> String {
        String(format: localized(key, locale: locale), locale: locale, arguments: arguments)
    }

    /// Drops trailing ASCII / full-width colons so labels look uniform across languages.
    static func clean(_ key: String, locale: Locale) -> String {
        var text = localized(key, locale: locale).trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix(":") || text.hasSuffix("：") {
            text.removeLast()
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text
    }

    private static func bundle(for locale: Locale) -> Bundle {
        let main = Bundle.main
        guard let language = Bundle.preferredLocalizations(
            from: main.localizations,
            forPreferences: [locale.identifier]
        ).first,
            language != main.preferredLocalizations.first,
            let path = main.path(forResource: language, ofType: "lproj"),
            let bundle = Bundle(path: path) else {
            return main
        }
        return bundle
    }
}

/// Numeric formatting for telemetry readouts.
enum MCTelemetryFormatter {
    static func bytes(_ count: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(min(count, UInt64(Int64.max))), countStyle: .memory)
    }

    static func fileBytes(_ count: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(min(count, UInt64(Int64.max))), countStyle: .file)
    }

    static func rate(_ bytesPerSec: UInt64) -> String {
        if bytesPerSec == 0 { return "0 B/s" }
        return "\(bytes(bytesPerSec))/s"
    }

    static func compactCount(_ value: UInt64) -> String {
        if value >= 1_000_000 {
            return String(format: "%.1fM", Double(value) / 1_000_000)
        }
        if value >= 1_000 {
            return String(format: "%.1fK", Double(value) / 1_000)
        }
        return "\(value)"
    }

    static func milliseconds(fromMicroseconds value: UInt32) -> String {
        String(format: "%.1f ms", Double(value) / 1000)
    }
}
