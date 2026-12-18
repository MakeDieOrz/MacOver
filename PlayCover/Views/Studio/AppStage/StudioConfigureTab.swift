//
//  StudioConfigureTab.swift
//  PlayCover
//
//  Configure: a section index beside a scrolling masonry of 1.1 setting cards.
//

import SwiftUI

enum StudioConfigureScrollSpy {
    static func resolvedSection(
        minYs: [StudioConfigureSection: CGFloat],
        scrolledToBottom: Bool,
        threshold: CGFloat = 72
    ) -> StudioConfigureSection {
        if scrolledToBottom, let last = StudioConfigureSection.allCases.last {
            return last
        }
        var resolved = StudioConfigureSection.allCases.first ?? .display
        for section in StudioConfigureSection.allCases {
            if let minY = minYs[section], minY <= threshold {
                resolved = section
            }
        }
        return resolved
    }
}

@MainActor
private final class ConfigureScrollSpyBox {
    var sectionMinYs: [StudioConfigureSection: CGFloat] = [:]
    var scrolledToBottom = false
    var suppressScrollSpyUntil: Date = .distantPast
}

struct StudioConfigureTab: View {
    let context: MCStageContext

    @State private var highlightedSection: StudioConfigureSection?
    @State private var scrollSpy = ConfigureScrollSpyBox()
    @State private var scrollTargetSection: StudioConfigureSection?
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
                            ForEach(StudioConfigureSection.allCases, id: \.self) { section in
                                sectionBlock(section)
                                    .id(section.rawValue)
                                    .onGeometryChange(for: CGFloat.self) { geo in
                                        geo.frame(in: .named("studio.configure.scroll")).minY
                                    } action: { newMinY in
                                        scrollSpy.sectionMinYs[section] = newMinY
                                        syncHighlightedSectionFromScroll()
                                    }
                            }
                        }
                        .padding(MCSpacing.xLarge)
                    }
                    .coordinateSpace(name: "studio.configure.scroll")
                    .onScrollGeometryChange(for: Bool.self) { geo in
                        geo.contentSize.height > geo.containerSize.height + 8 &&
                            (geo.contentOffset.y + geo.containerSize.height >= geo.contentSize.height - 24)
                    } action: { _, atBottom in
                        scrollSpy.scrolledToBottom = atBottom
                        syncHighlightedSectionFromScroll()
                    }
                    .scrollEdgeEffectStyle(.soft, for: .top)
                    .onAppear {
                        let initial = currentSection
                        highlightedSection = initial
                        scrollSpy.suppressScrollSpyUntil = Date().addingTimeInterval(0.35)
                        reader.scrollTo(initial.rawValue, anchor: .top)
                    }
                    .onChange(of: context.sectionNonce) { _, _ in
                        let target = currentSection
                        scrollSpy.suppressScrollSpyUntil = Date().addingTimeInterval(0.45)
                        highlightedSection = target
                        withAnimation(.snappy(duration: 0.25)) {
                            reader.scrollTo(target.rawValue, anchor: .top)
                        }
                    }
                    .onChange(of: currentSection) { _, newValue in
                        scrollSpy.suppressScrollSpyUntil = Date().addingTimeInterval(0.45)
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

    private var currentSection: StudioConfigureSection {
        StudioConfigureSection(rawValue: context.currentSection) ?? .display
    }

    private var activeSection: StudioConfigureSection {
        highlightedSection ?? currentSection
    }

    private func syncHighlightedSectionFromScroll() {
        guard Date() >= scrollSpy.suppressScrollSpyUntil else { return }
        let next = StudioConfigureScrollSpy.resolvedSection(
            minYs: scrollSpy.sectionMinYs,
            scrolledToBottom: scrollSpy.scrolledToBottom
        )
        if highlightedSection != next {
            withAnimation(.easeInOut(duration: 0.14)) {
                highlightedSection = next
            }
        }
    }

    private var sectionIndex: some View {
        VStack(alignment: .leading, spacing: MCSpacing.xxSmall) {
            ForEach(StudioConfigureSection.allCases, id: \.self) { section in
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
                ForEach(StudioConfigureSection.allCases, id: \.self) { section in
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

    private func chipFill(_ section: StudioConfigureSection) -> Color {
        section == activeSection ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.05)
    }

    private func select(_ section: StudioConfigureSection) {
        scrollSpy.suppressScrollSpyUntil = Date().addingTimeInterval(0.45)
        highlightedSection = section
        scrollTargetSection = section
        scrollNonce += 1
        context.selectTab(StudioStageTabID.configure, section.rawValue)
    }

    @ViewBuilder
    private func sectionBlock(_ section: StudioConfigureSection) -> some View {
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
    private func sectionContent(_ section: StudioConfigureSection) -> some View {
        let openAdvanced = { context.selectTab(StudioStageTabID.configure, StudioConfigureSection.advanced.rawValue) }
        switch section {
        case .display:
            StudioDisplayCards(settings: context.settings, onOpenStrictMode: openAdvanced)
                .disabled(!context.hasPlayTools.wrappedValue)
        case .device:
            StudioDeviceCards(settings: context.settings, onOpenStrictMode: openAdvanced)
                .disabled(!context.hasPlayTools.wrappedValue)
        case .location:
            StudioVirtualLocationCards(settings: context.settings)
                .disabled(!context.hasPlayTools.wrappedValue)
        case .camera:
            StudioVirtualCameraCards(app: context.app, settings: context.settings)
                .disabled(!context.hasPlayTools.wrappedValue)
        case .input:
            StudioInputCards(app: context.app, settings: context.settings)
                .disabled(!context.hasPlayTools.wrappedValue)
        case .plugins:
            StudioPluginCards(app: context.app, hasPlayTools: context.hasPlayTools, blockingTask: context.blockingTask)
        case .mcpExtensions:
            StudioMCPExtensionsCards(app: context.app)
        case .advanced:
            StudioAdvancedCards(
                app: context.app,
                settings: context.settings,
                hasPlayTools: context.hasPlayTools.wrappedValue,
                blockingTask: context.blockingTask
            )
        case .telemetry:
            StudioTelemetrySettingsCards(settings: context.settings, hasPlayTools: context.hasPlayTools.wrappedValue)
        }
    }
}
