//
//  MCContextDrawer.swift
//  PlayCover
//
//  On-demand context drawer. Floats over the canvas on glass; can be pinned into a push
//  column on wide windows. Replaces the persistent three-column inspector.
//

import SwiftUI

struct MCContextDrawer<Content: View>: View {
    let titleKey: String
    var isPinned = false
    var canPin = false
    let onTogglePin: () -> Void
    let onClose: () -> Void
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.45)
            ScrollView {
                content
                    .padding(MCSpacing.medium)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(.automatic)
        }
        .modifier(DrawerChrome(isPinned: isPinned))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("studio.drawer")
    }

    private var header: some View {
        HStack(spacing: MCSpacing.small) {
            Text(LocalizedStringKey(titleKey))
                .font(MCTypography.eyebrow)
                .textCase(.uppercase)
                .tracking(0.5)
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            if canPin {
                Button(action: onTogglePin) {
                    Image(systemName: isPinned ? "pin.fill" : "pin")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderless)
                .help(isPinned ? "studio.drawer.unpin" : "studio.drawer.pin")
                .accessibilityLabel(Text(isPinned ? "studio.drawer.unpin" : "studio.drawer.pin"))
            }
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
            }
            .buttonStyle(.borderless)
            .help("studio.drawer.close")
            .accessibilityLabel(Text("studio.drawer.close"))
        }
        .padding(.horizontal, MCSpacing.medium)
        .padding(.vertical, MCSpacing.small)
    }
}

private struct DrawerChrome: ViewModifier {
    let isPinned: Bool

    func body(content: Content) -> some View {
        if isPinned {
            content
                .background(Color.primary.opacity(0.025))
                .overlay(alignment: .leading) {
                    Rectangle().fill(Color.primary.opacity(0.08)).frame(width: 1)
                }
        } else {
            content
                .mcGlass(in: RoundedRectangle(cornerRadius: MCRadius.hero, style: .continuous), backing: 0.94)
                .shadow(color: .black.opacity(0.18), radius: 22, y: 8)
        }
    }
}
