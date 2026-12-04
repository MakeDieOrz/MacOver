//
//  MCCommandSearchBar.swift
//  PlayCover
//
//  Keyboard-first command & filter bar: ⌘F focuses, Esc clears, chips scope results.
//

import SwiftUI

/// A filter scope chip. `count` renders as a tabular badge.
struct MCFilterChip: Identifiable, Hashable {
    let id: String
    let titleKey: String
    var systemImage: String?
    var count: Int?
}

struct MCCommandSearchBar<Trailing: View>: View {
    @Binding var text: String
    let promptKey: String
    var chips: [MCFilterChip] = []
    @Binding var selection: String
    @ViewBuilder var trailing: Trailing

    @FocusState private var isFocused: Bool

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: MCSpacing.small) {
                searchField
                    .frame(minWidth: 180, maxWidth: 320)
                chipRow
                Spacer(minLength: 0)
                trailing
            }
            VStack(alignment: .leading, spacing: MCSpacing.small) {
                HStack(spacing: MCSpacing.small) {
                    searchField
                    trailing
                }
                ScrollView(.horizontal) {
                    chipRow
                }
                .scrollIndicators(.never)
            }
        }
        .background {
            Button("studio.search.focus") { isFocused = true }
                .keyboardShortcut("f", modifiers: .command)
                .opacity(0)
                .accessibilityHidden(true)
        }
    }

    private var searchField: some View {
        HStack(spacing: MCSpacing.xSmall) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField(LocalizedStringKey(promptKey), text: $text)
                .textFieldStyle(.plain)
                .focused($isFocused)
                .onKeyPress(.escape) {
                    guard !text.isEmpty else { return .ignored }
                    text = ""
                    return .handled
                }
            if text.isEmpty {
                MCKeycap(keys: "⌘F")
            } else {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("studio.search.clear"))
            }
        }
        .padding(.horizontal, MCSpacing.small)
        .padding(.vertical, MCSpacing.xSmall)
        .mcSurface(isFocused ? .floating : .sunken, cornerRadius: MCRadius.control, isSelected: isFocused)
    }

    private var chipRow: some View {
        HStack(spacing: MCSpacing.xxSmall) {
            ForEach(chips) { chip in
                chipButton(chip)
            }
        }
        .fixedSize()
    }

    private func chipButton(_ chip: MCFilterChip) -> some View {
        let isSelected = selection == chip.id
        return Button {
            withAnimation(.snappy(duration: 0.16)) { selection = chip.id }
        } label: {
            HStack(spacing: MCSpacing.xxSmall) {
                if let systemImage = chip.systemImage {
                    Image(systemName: systemImage)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                        .accessibilityHidden(true)
                }
                Text(LocalizedStringKey(chip.titleKey))
                    .font(.caption.weight(isSelected ? .semibold : .medium))
                if let count = chip.count {
                    Text(verbatim: "\(count)")
                        .font(MCTypography.tabular)
                        .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                }
            }
            .padding(.horizontal, MCSpacing.small)
            .padding(.vertical, MCSpacing.xxSmall)
            .mcInteractiveGlass(
                in: Capsule(),
                tint: isSelected ? Color.accentColor.opacity(0.16) : nil,
                fallbackFill: isSelected ? Color.accentColor.opacity(0.20) : Color.primary.opacity(0.08)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }
}
