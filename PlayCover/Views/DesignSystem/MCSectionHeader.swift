//
//  MCSectionHeader.swift
//  PlayCover
//
//  Section headers and empty states.
//

import SwiftUI

/// Section header: title, optional subtitle and a trailing accessory slot.
struct MCSectionHeader<Accessory: View>: View {
    let titleKey: String
    var subtitleKey: String?
    var systemImage: String?
    @ViewBuilder var accessory: Accessory

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: MCSpacing.small) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(LocalizedStringKey(titleKey))
                    .font(MCTypography.sectionTitle)
                if let subtitleKey {
                    Text(LocalizedStringKey(subtitleKey))
                        .font(MCTypography.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            .accessibilityAddTraits(.isHeader)
            Spacer(minLength: MCSpacing.small)
            accessory
        }
    }
}

extension MCSectionHeader where Accessory == EmptyView {
    init(titleKey: String, subtitleKey: String? = nil, systemImage: String? = nil) {
        self.titleKey = titleKey
        self.subtitleKey = subtitleKey
        self.systemImage = systemImage
        self.accessory = EmptyView()
    }
}

/// Calm, centered empty state with a glyph halo and optional actions.
struct MCEmptyState<Actions: View>: View {
    let systemImage: String
    let titleKey: String
    var messageKey: String?
    var tone: MCTone = .accent
    @ViewBuilder var actions: Actions

    var body: some View {
        VStack(spacing: MCSpacing.medium) {
            ZStack {
                Circle()
                    .fill(tone.color.opacity(0.12))
                    .frame(width: 64, height: 64)
                Image(systemName: systemImage)
                    .font(.system(size: 26, weight: .medium))
                    .foregroundStyle(tone.color)
            }
            .accessibilityHidden(true)
            Text(LocalizedStringKey(titleKey))
                .font(MCTypography.title)
                .multilineTextAlignment(.center)
            if let messageKey {
                Text(LocalizedStringKey(messageKey))
                    .font(MCTypography.body)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 380)
            }
            actions
                .padding(.top, MCSpacing.xSmall)
        }
        .padding(MCSpacing.canvas)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

extension MCEmptyState where Actions == EmptyView {
    init(systemImage: String, titleKey: String, messageKey: String? = nil, tone: MCTone = .accent) {
        self.systemImage = systemImage
        self.titleKey = titleKey
        self.messageKey = messageKey
        self.tone = tone
        self.actions = EmptyView()
    }
}
