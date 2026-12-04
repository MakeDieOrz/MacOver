//
//  MCLiveDock.swift
//  PlayCover
//
//  Bottom Live Dock: always-visible glass strip for running sessions and background work.
//  Collapses to a 28pt hint bar when idle and expands upward into a mini console.
//

import SwiftUI

struct MCLiveDock<Content: View, Console: View>: View {
    let isIdle: Bool
    let idleMessageKey: String
    @Binding var isExpanded: Bool
    @ViewBuilder var content: Content
    @ViewBuilder var console: Console

    var body: some View {
        VStack(spacing: 0) {
            if isExpanded && !isIdle {
                console
                    .padding(.horizontal, MCSpacing.medium)
                    .padding(.top, MCSpacing.medium)
                    .padding(.bottom, MCSpacing.xSmall)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            HStack(spacing: MCSpacing.xSmall) {
                if isIdle {
                    Image(systemName: "moon.zzz")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text(LocalizedStringKey(idleMessageKey))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                } else {
                    ScrollView(.horizontal) {
                        HStack(spacing: MCSpacing.xSmall) { content }
                    }
                    .scrollIndicators(.never)
                    expandButton
                }
            }
            .padding(.horizontal, MCSpacing.small)
            .frame(height: isIdle ? MCStudioMetrics.dockIdleHeight : MCStudioMetrics.dockHeight)
        }
        .mcGlass(in: RoundedRectangle(cornerRadius: MCRadius.card, style: .continuous), backing: 0.86)
        .padding(.horizontal, MCSpacing.medium)
        .padding(.bottom, MCSpacing.small)
        .animation(.snappy(duration: 0.22), value: isExpanded)
        .animation(.snappy(duration: 0.22), value: isIdle)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("studio.dock")
    }

    private var expandButton: some View {
        Button {
            isExpanded.toggle()
        } label: {
            Image(systemName: isExpanded ? "chevron.down" : "chevron.up")
                .font(.caption.weight(.bold))
                .frame(width: 26, height: 26)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(isExpanded ? "studio.dock.collapse" : "studio.dock.expand")
        .accessibilityLabel(Text(isExpanded ? "studio.dock.collapse" : "studio.dock.expand"))
    }
}

/// A capsule chip inside the dock. Wrap in a plain `Button` to make it actionable.
struct MCDockChip<Content: View>: View {
    var tone: MCTone = .neutral
    @ViewBuilder var content: Content

    var body: some View {
        HStack(spacing: MCSpacing.xSmall) { content }
            .font(.caption)
            .lineLimit(1)
            .padding(.horizontal, MCSpacing.small)
            .padding(.vertical, 5)
            .background(Capsule().fill(tone == .neutral ? Color.primary.opacity(0.05) : tone.color.opacity(0.14)))
            .overlay(Capsule().strokeBorder(tone.color.opacity(tone == .neutral ? 0.12 : 0.35), lineWidth: 0.75))
            .contentShape(Capsule())
    }
}
