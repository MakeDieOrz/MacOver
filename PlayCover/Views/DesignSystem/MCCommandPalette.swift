//
//  MCCommandPalette.swift
//  PlayCover
//
//  ⌘K command palette: fuzzy-ranked apps, destinations, modules and actions on glass.
//

import SwiftUI

enum MCCommandGroup: String, CaseIterable, Sendable {
    case navigation
    case apps
    case actions
    case modules

    var titleKey: String { "studio.palette.group.\(rawValue)" }

    var order: Int {
        switch self {
        case .navigation: return 0
        case .apps: return 1
        case .actions: return 2
        case .modules: return 3
        }
    }
}

struct MCCommand: Identifiable {
    let id: String
    let title: String
    var subtitle: String?
    var systemImage: String = "command"
    var group: MCCommandGroup = .actions
    var keywords: [String] = []
    var shortcut: String?
    let perform: () -> Void
}

/// Pure ranking so the palette is deterministic and unit-testable.
enum MCCommandRanker {
    static func score(_ command: MCCommand, query rawQuery: String) -> Int? {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return 0 }
        let title = command.title.lowercased()
        if title == query { return 1000 }
        if title.hasPrefix(query) { return 800 }
        let words = title.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        if words.contains(where: { $0.hasPrefix(query) }) { return 600 }
        if title.contains(query) { return 400 }
        let keywords = command.keywords.map { $0.lowercased() }
        if keywords.contains(where: { $0.hasPrefix(query) }) { return 320 }
        if keywords.contains(where: { $0.contains(query) }) { return 260 }
        if let subtitle = command.subtitle?.lowercased(), subtitle.contains(query) { return 200 }
        return subsequenceScore(query, in: title)
    }

    static func rank(_ commands: [MCCommand], query: String, limit: Int = 40) -> [MCCommand] {
        let scored = commands.enumerated().compactMap { index, command -> (Int, Int, MCCommand)? in
            guard let value = score(command, query: query) else { return nil }
            return (value, index, command)
        }
        let sorted = scored.sorted { lhs, rhs in
            if lhs.0 != rhs.0 { return lhs.0 > rhs.0 }
            if lhs.2.group.order != rhs.2.group.order { return lhs.2.group.order < rhs.2.group.order }
            return lhs.1 < rhs.1
        }
        return Array(sorted.prefix(limit).map(\.2))
    }

    /// Characters of `query` appear in order inside `title`; tighter matches score higher.
    private static func subsequenceScore(_ query: String, in title: String) -> Int? {
        var gaps = 0
        var searchIndex = title.startIndex
        for character in query {
            guard let found = title[searchIndex...].firstIndex(of: character) else { return nil }
            gaps += title.distance(from: searchIndex, to: found)
            searchIndex = title.index(after: found)
        }
        return max(10, 120 - gaps * 4)
    }
}

struct MCCommandPalette: View {
    let commands: [MCCommand]
    @Binding var isPresented: Bool

    @State private var query = ""
    @State private var highlighted = 0
    @FocusState private var isFocused: Bool

    private var results: [MCCommand] {
        MCCommandRanker.rank(commands, query: query)
    }

    var body: some View {
        let results = results
        VStack(spacing: 0) {
            searchField(results: results)
            Divider().opacity(0.5)
            if results.isEmpty {
                Text("studio.palette.noResults")
                    .font(MCTypography.body)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(MCSpacing.xLarge)
            } else {
                resultList(results)
            }
            footerHints
        }
        .frame(maxWidth: 580)
        .mcGlass(in: RoundedRectangle(cornerRadius: MCRadius.hero, style: .continuous), backing: 0.95)
        .shadow(color: .black.opacity(0.22), radius: 28, y: 12)
        .onAppear {
            highlighted = 0
            isFocused = true
        }
        .onChange(of: query) { highlighted = 0 }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("studio.palette")
    }

    private func searchField(results: [MCCommand]) -> some View {
        HStack(spacing: MCSpacing.small) {
            Image(systemName: "command")
                .font(.title3)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField(LocalizedStringKey("studio.palette.prompt"), text: $query)
                .textFieldStyle(.plain)
                .font(.title3)
                .focused($isFocused)
                .onSubmit { run(results, index: highlighted) }
                .onKeyPress(.downArrow) {
                    highlighted = min(highlighted + 1, max(results.count - 1, 0))
                    return .handled
                }
                .onKeyPress(.upArrow) {
                    highlighted = max(highlighted - 1, 0)
                    return .handled
                }
                .onKeyPress(.escape) {
                    isPresented = false
                    return .handled
                }
            MCKeycap(keys: "esc")
        }
        .padding(.horizontal, MCSpacing.large)
        .padding(.vertical, MCSpacing.medium)
    }

    private func resultList(_ results: [MCCommand]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(results.enumerated()), id: \.element.id) { index, command in
                        row(command, isHighlighted: index == highlighted)
                            .id(command.id)
                            .onTapGesture { run(results, index: index) }
                            .onHover { if $0 { highlighted = index } }
                    }
                }
                .padding(MCSpacing.small)
            }
            .frame(maxHeight: 360)
            .onChange(of: highlighted) { _, newValue in
                guard results.indices.contains(newValue) else { return }
                proxy.scrollTo(results[newValue].id)
            }
        }
    }

    private func row(_ command: MCCommand, isHighlighted: Bool) -> some View {
        HStack(spacing: MCSpacing.medium) {
            Image(systemName: command.systemImage)
                .font(.callout.weight(.medium))
                .foregroundStyle(isHighlighted ? Color.white : Color.accentColor)
                .frame(width: 22)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: command.title)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                if let subtitle = command.subtitle {
                    Text(verbatim: subtitle)
                        .font(MCTypography.caption)
                        .foregroundStyle(isHighlighted ? Color.white.opacity(0.8) : Color.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: MCSpacing.small)
            if let shortcut = command.shortcut {
                Text(verbatim: shortcut)
                    .font(MCTypography.captionMono)
                    .foregroundStyle(isHighlighted ? Color.white.opacity(0.85) : Color.secondary)
            }
            Text(LocalizedStringKey(command.group.titleKey))
                .font(MCTypography.eyebrow)
                .textCase(.uppercase)
                .foregroundStyle(isHighlighted ? Color.white.opacity(0.75) : Color.secondary.opacity(0.8))
        }
        .foregroundStyle(isHighlighted ? Color.white : Color.primary)
        .padding(.horizontal, MCSpacing.medium)
        .padding(.vertical, MCSpacing.small)
        .background(
            RoundedRectangle(cornerRadius: MCRadius.control, style: .continuous)
                .fill(isHighlighted ? Color.accentColor : Color.clear)
        )
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }

    private var footerHints: some View {
        HStack(spacing: MCSpacing.medium) {
            hint(keys: "↑↓", key: "studio.palette.hint.move")
            hint(keys: "⏎", key: "studio.palette.hint.run")
            Spacer()
            hint(keys: "⌘K", key: "studio.palette.hint.toggle")
        }
        .padding(.horizontal, MCSpacing.large)
        .padding(.vertical, MCSpacing.small)
        .background(Color.primary.opacity(0.03))
    }

    private func hint(keys: String, key: String) -> some View {
        HStack(spacing: MCSpacing.xxSmall) {
            MCKeycap(keys: keys)
            Text(LocalizedStringKey(key))
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private func run(_ results: [MCCommand], index: Int) {
        guard results.indices.contains(index) else { return }
        let command = results[index]
        isPresented = false
        command.perform()
    }
}
