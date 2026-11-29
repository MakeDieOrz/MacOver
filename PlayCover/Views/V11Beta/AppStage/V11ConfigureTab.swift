//
//  V11ConfigureTab.swift
//  PlayCover
//
//  Configure: a section index beside a scrolling masonry of 1.1 setting cards.
//

import SwiftUI

struct V11ConfigureTab: View {
    let context: MCStageContext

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
                            }
                        }
                        .padding(MCSpacing.xLarge)
                    }
                    .scrollEdgeEffectStyle(.soft, for: .top)
                    .onAppear { reader.scrollTo(currentSection.rawValue, anchor: .top) }
                    .onChange(of: currentSection) { _, newValue in
                        withAnimation(.snappy(duration: 0.25)) { reader.scrollTo(newValue.rawValue, anchor: .top) }
                    }
                }
            }
        }
    }

    private var currentSection: V11ConfigureSection {
        V11ConfigureSection(rawValue: context.currentSection) ?? .display
    }

    private var sectionIndex: some View {
        VStack(alignment: .leading, spacing: MCSpacing.xxSmall) {
            ForEach(V11ConfigureSection.allCases, id: \.self) { section in
                Button {
                    select(section)
                } label: {
                    Label(LocalizedStringKey(section.titleKey), systemImage: section.systemImage)
                        .font(.callout.weight(section == currentSection ? .semibold : .regular))
                        .foregroundStyle(section == currentSection ? Color.accentColor : Color.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, MCSpacing.small)
                        .padding(.vertical, MCSpacing.xSmall)
                        .background(
                            RoundedRectangle(cornerRadius: MCRadius.control, style: .continuous)
                                .fill(section == currentSection ? Color.accentColor.opacity(0.12) : Color.clear)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(section == currentSection ? [.isButton, .isSelected] : .isButton)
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
        section == currentSection ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.05)
    }

    private func select(_ section: V11ConfigureSection) {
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
        case .input:
            V11InputCards(app: context.app, settings: context.settings)
                .disabled(!context.hasPlayTools.wrappedValue)
        case .plugins:
            V11PluginCards(app: context.app, hasPlayTools: context.hasPlayTools, blockingTask: context.blockingTask)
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
