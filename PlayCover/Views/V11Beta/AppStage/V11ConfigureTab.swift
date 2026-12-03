//
//  V11ConfigureTab.swift
//  PlayCover
//
//  Configure: a section index beside a scrolling masonry of 1.1 setting cards.
//

import SwiftUI

enum V11ConfigureScrollSpy {
    static func resolvedSection(
        minYs: [V11ConfigureSection: CGFloat],
        scrolledToBottom: Bool,
        threshold: CGFloat = 72
    ) -> V11ConfigureSection {
        if scrolledToBottom, let last = V11ConfigureSection.allCases.last {
            return last
        }
        var resolved = V11ConfigureSection.allCases.first ?? .display
        for section in V11ConfigureSection.allCases {
            if let minY = minYs[section], minY <= threshold {
                resolved = section
            }
        }
        return resolved
    }
}

struct V11ConfigureTab: View {
    let context: MCStageContext

    @State private var highlightedSection: V11ConfigureSection?
    @State private var sectionMinYs: [V11ConfigureSection: CGFloat] = [:]
    @State private var scrolledToBottom = false
    @State private var suppressScrollSpyUntil: Date = .distantPast
    @State private var scrollTargetSection: V11ConfigureSection?
    @State private var scrollNonce = 0

    var body: some View {
        GeometryReader { proxy in
            let isCompact = proxy.size.width < 760
            HStack(spacing: 0) {
                if !isCompact {
                    sectionIndex
                        .frame(width: 176)
                    Divider().opacity(0.5)
                }
                ScrollViewReader { reader in
                    ScrollView {
                        VStack(alignment: .leading, spacing: MCSpacing.canvas) {
                            if isCompact {
                                compactIndex
                            }
                            ForEach(V11ConfigureSection.allCases, id: \.self) { section in
                                sectionBlock(section)
                                    .id(section.rawValue)
                                    .onGeometryChange(for: CGFloat.self) { geo in
                                        geo.frame(in: .named("v11.configure.scroll")).minY
                                    } action: { newMinY in
                                        sectionMinYs[section] = newMinY
                                        syncHighlightedSectionFromScroll()
                                    }
                            }
                        }
                        .padding(MCSpacing.xLarge)
                    }
                    .coordinateSpace(name: "v11.configure.scroll")
                    .onScrollGeometryChange(for: Bool.self) { geo in
                        geo.contentSize.height > geo.containerSize.height + 8 &&
                            (geo.contentOffset.y + geo.containerSize.height >= geo.contentSize.height - 24)
                    } action: { _, atBottom in
                        scrolledToBottom = atBottom
                        syncHighlightedSectionFromScroll()
                    }
                    .scrollEdgeEffectStyle(.soft, for: .top)
                    .onAppear {
                        let initial = currentSection
                        highlightedSection = initial
                        suppressScrollSpyUntil = Date().addingTimeInterval(0.35)
                        reader.scrollTo(initial.rawValue, anchor: .top)
                    }
                    .onChange(of: context.sectionNonce) { _, _ in
                        let target = currentSection
                        suppressScrollSpyUntil = Date().addingTimeInterval(0.45)
                        highlightedSection = target
                        withAnimation(.snappy(duration: 0.25)) {
                            reader.scrollTo(target.rawValue, anchor: .top)
                        }
                    }
                    .onChange(of: currentSection) { _, newValue in
                        suppressScrollSpyUntil = Date().addingTimeInterval(0.45)
                        highlightedSection = newValue
                        withAnimation(.snappy(duration: 0.25)) {
                            reader.scrollTo(newValue.rawValue, anchor: .top)
                        }
                    }
                    .onChange(of: scrollNonce) { _, _ in
                        guard let target = scrollTargetSection else { return }
                        withAnimation(.snappy(duration: 0.25)) {
                            reader.scrollTo(target.rawValue, anchor: .top)
                        }
                    }
                }
            }
        }
    }

    private var currentSection: V11ConfigureSection {
        V11ConfigureSection(rawValue: context.currentSection) ?? .display
    }

    private var activeSection: V11ConfigureSection {
        highlightedSection ?? currentSection
    }

    private func syncHighlightedSectionFromScroll() {
        guard Date() >= suppressScrollSpyUntil else { return }
        let next = V11ConfigureScrollSpy.resolvedSection(
            minYs: sectionMinYs,
            scrolledToBottom: scrolledToBottom
        )
        if highlightedSection != next {
            withAnimation(.easeInOut(duration: 0.14)) {
                highlightedSection = next
            }
        }
    }

    private var sectionIndex: some View {
        VStack(alignment: .leading, spacing: MCSpacing.xxSmall) {
            ForEach(V11ConfigureSection.allCases, id: \.self) { section in
                Button {
                    select(section)
                } label: {
                    Label(LocalizedStringKey(section.titleKey), systemImage: section.systemImage)
                        .font(.callout.weight(section == activeSection ? .semibold : .regular))
                        .foregroundStyle(section == activeSection ? Color.accentColor : Color.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, MCSpacing.small)
                        .padding(.vertical, MCSpacing.xSmall)
                        .background(
                            RoundedRectangle(cornerRadius: MCRadius.control, style: .continuous)
                                .fill(section == activeSection ? Color.accentColor.opacity(0.14) : Color.clear)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(section == activeSection ? [.isButton, .isSelected] : .isButton)
            }
            Spacer(minLength: 0)
        }
        .padding(MCSpacing.medium)
    }

    private var compactIndex: some View {
        ScrollView(.horizontal) {
            HStack(spacing: MCSpacing.xxSmall) {
                ForEach(V11ConfigureSection.allCases, id: \.self) { section in
                    Button {
                        select(section)
                    } label: {
                        Label(LocalizedStringKey(section.titleKey), systemImage: section.systemImage)
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, MCSpacing.small)
                            .padding(.vertical, MCSpacing.xxSmall)
                            .background(Capsule().fill(chipFill(section)))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .scrollIndicators(.never)
    }

    private func chipFill(_ section: V11ConfigureSection) -> Color {
        section == activeSection ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.05)
    }

    private func select(_ section: V11ConfigureSection) {
        suppressScrollSpyUntil = Date().addingTimeInterval(0.45)
        highlightedSection = section
        scrollTargetSection = section
        scrollNonce += 1
        context.selectTab(V11StageTabID.configure, section.rawValue)
    }

    @ViewBuilder
    private func sectionBlock(_ section: V11ConfigureSection) -> some View {
        VStack(alignment: .leading, spacing: MCSpacing.medium) {
            MCSectionHeader(
                titleKey: section.titleKey,
                subtitleKey: "\(section.titleKey).subtitle",
                systemImage: section.systemImage
            )
            sectionContent(section)
        }
    }

    @ViewBuilder
    private func sectionContent(_ section: V11ConfigureSection) -> some View {
        let openAdvanced = { context.selectTab(V11StageTabID.configure, V11ConfigureSection.advanced.rawValue) }
        switch section {
        case .display:
            V11DisplayCards(settings: context.settings, onOpenStrictMode: openAdvanced)
                .disabled(!context.hasPlayTools.wrappedValue)
        case .device:
            V11DeviceCards(settings: context.settings, onOpenStrictMode: openAdvanced)
                .disabled(!context.hasPlayTools.wrappedValue)
        case .location:
            V11VirtualLocationCards(settings: context.settings)
                .disabled(!context.hasPlayTools.wrappedValue)
        case .camera:
            V11VirtualCameraCards(app: context.app, settings: context.settings)
                .disabled(!context.hasPlayTools.wrappedValue)
        case .input:
            V11InputCards(app: context.app, settings: context.settings)
                .disabled(!context.hasPlayTools.wrappedValue)
        case .plugins:
            V11PluginCards(app: context.app, hasPlayTools: context.hasPlayTools, blockingTask: context.blockingTask)
        case .mcpExtensions:
            V11MCPExtensionsCards(app: context.app)
        case .advanced:
            V11AdvancedCards(
                app: context.app,
                settings: context.settings,
                hasPlayTools: context.hasPlayTools.wrappedValue,
                blockingTask: context.blockingTask
            )
        case .telemetry:
            V11TelemetrySettingsCards(settings: context.settings, hasPlayTools: context.hasPlayTools.wrappedValue)
        }
    }
}
