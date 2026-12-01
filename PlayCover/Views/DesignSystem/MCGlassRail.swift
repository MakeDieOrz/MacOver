//
//  MCGlassRail.swift
//  PlayCover
//
//  Studio navigation rail: icon + short title buttons on Liquid Glass. Collapses to a
//  76pt icon rail and expands into labelled rows when the user widens the column.
//

import SwiftUI

struct MCRailItem: Identifiable, Hashable {
    let id: String
    let titleKey: String
    let systemImage: String
    var badge: Int?
    var badgeTone: MCTone = .accent
}

struct MCRailGroup: Identifiable {
    let id: String
    var titleKey: String?
    let items: [MCRailItem]
}

struct MCGlassRail<Footer: View>: View {
    let groups: [MCRailGroup]
    @Binding var selection: String?
    @ViewBuilder var footer: Footer

    @Namespace private var selectionNamespace

    var body: some View {
        GeometryReader { proxy in
            let expanded = proxy.size.width >= MCStudioMetrics.railExpandedThreshold
            ScrollView {
                VStack(alignment: .leading, spacing: MCSpacing.xxSmall) {
                    ForEach(Array(groups.enumerated()), id: \.element.id) { index, group in
                        if index > 0 {
                            Divider()
                                .padding(.vertical, MCSpacing.xSmall)
                                .padding(.horizontal, MCSpacing.small)
                        }
                        if expanded, let titleKey = group.titleKey {
                            Text(LocalizedStringKey(titleKey))
                                .font(MCTypography.eyebrow)
                                .textCase(.uppercase)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, MCSpacing.small)
                                .padding(.top, MCSpacing.xxSmall)
                        }
                        ForEach(group.items) { item in
                            railButton(item, expanded: expanded)
                        }
                    }
                }
                .padding(.horizontal, MCSpacing.small)
                .padding(.vertical, MCSpacing.small)
            }
            .scrollIndicators(.never)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                footer
                    .padding(.horizontal, MCSpacing.small)
                    .padding(.bottom, MCSpacing.medium)
            }
            .environment(\.mcRailExpanded, expanded)
        }
    }

    private func railButton(_ item: MCRailItem, expanded: Bool) -> some View {
        MCRailButton(
            item: item,
            isSelected: selection == item.id,
            isExpanded: expanded,
            namespace: selectionNamespace
        ) {
            withAnimation(.snappy(duration: 0.22)) { selection = item.id }
        }
    }
}

struct MCRailButton: View {
    let item: MCRailItem
    let isSelected: Bool
    let isExpanded: Bool
    let namespace: Namespace.ID
    let action: () -> Void

    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.mcForceHighContrast) private var forceHighContrast

    @State private var isHovered = false

    private var usesHighContrast: Bool {
        reduceTransparency || contrast == .increased || forceHighContrast
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: MCRadius.tile, style: .continuous)
        Button(action: action) {
            label
                .frame(maxWidth: .infinity, alignment: isExpanded ? .leading : .center)
                .padding(.horizontal, isExpanded ? MCSpacing.small : MCSpacing.xxSmall)
                .padding(.vertical, MCSpacing.xSmall)
                .background {
                    if isSelected {
                        shape
                            .fill(Color.accentColor.opacity(usesHighContrast ? 0.28 : 0.18))
                            .overlay {
                                shape.strokeBorder(
                                    Color.accentColor.opacity(usesHighContrast ? 0.90 : 0.34),
                                    lineWidth: usesHighContrast ? 1.25 : 0.75
                                )
                            }
                            .matchedGeometryEffect(id: "rail.selection", in: namespace)
                    } else if isHovered {
                        shape.fill(Color.primary.opacity(0.06))
                    }
                }
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(Text(LocalizedStringKey(item.titleKey)))
        .accessibilityLabel(Text(LocalizedStringKey(item.titleKey)))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("rail.\(item.id)")
    }

    @ViewBuilder
    private var label: some View {
        if isExpanded {
            HStack(spacing: MCSpacing.small) {
                Image(systemName: item.systemImage)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(isSelected ? Color.accentColor : Color.primary.opacity(0.75))
                    .frame(width: 22)
                Text(LocalizedStringKey(item.titleKey))
                    .font(.callout.weight(isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? Color.primary : Color.primary.opacity(0.85))
                    .lineLimit(1)
                Spacer(minLength: 0)
                badge
            }
        } else {
            VStack(spacing: 3) {
                Image(systemName: item.systemImage)
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(isSelected ? Color.accentColor : Color.primary.opacity(0.78))
                    .frame(height: 20)
                    .overlay(alignment: .topTrailing) {
                        badge.offset(x: 12, y: -7)
                    }
                Text(LocalizedStringKey(item.titleKey))
                    .font(.system(size: 9.5, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? Color.primary : Color.primary.opacity(0.80))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            .frame(minHeight: 40)
        }
    }

    @ViewBuilder
    private var badge: some View {
        if let count = item.badge, count > 0 {
            Text(verbatim: count > 99 ? "99+" : "\(count)")
                .font(.system(size: 9, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.white)
                .padding(.horizontal, 4)
                .frame(minWidth: 15, minHeight: 15)
                .background(Capsule().fill(item.badgeTone.color))
                .fixedSize()
        }
    }
}

nonisolated struct MCRailExpandedKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// True when the rail column is wide enough to show labelled rows.
    nonisolated var mcRailExpanded: Bool {
        get { self[MCRailExpandedKey.self] }
        set { self[MCRailExpandedKey.self] = newValue }
    }
}
