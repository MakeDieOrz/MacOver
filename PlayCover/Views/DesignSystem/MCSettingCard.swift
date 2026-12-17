//
//  MCSettingCard.swift
//  PlayCover
//
//  1.1 native settings vocabulary: cards, rows, toggles, notes and restart badges.
//  Replaces grouped `Form` sections inside the Studio.
//

import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct MCSettingCard<Content: View>: View {
    let titleKey: String
    var subtitleKey: String?
    var systemImage: String = "slider.horizontal.3"
    var tone: MCTone = .accent
    var showsDividers = true
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: MCSpacing.medium) {
            HStack(alignment: .top, spacing: MCSpacing.small) {
                ZStack {
                    RoundedRectangle(cornerRadius: MCRadius.chip, style: .continuous)
                        .fill(tone.color.opacity(0.14))
                        .frame(width: 26, height: 26)
                    Image(systemName: systemImage)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(tone == .neutral ? Color.secondary : tone.color)
                }
                .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(LocalizedStringKey(titleKey))
                        .font(MCTypography.sectionTitle)
                    if let subtitleKey {
                        Text(LocalizedStringKey(subtitleKey))
                            .font(MCTypography.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
            }
            VStack(alignment: .leading, spacing: 0) {
                if showsDividers {
                    Group(subviews: content) { subviews in
                        let firstID = subviews.first?.id
                        ForEach(subviews) { subview in
                            if subview.id != firstID {
                                MCRowDivider()
                            }
                            subview
                        }
                    }
                } else {
                    content
                }
            }
        }
        .padding(MCSpacing.large)
        .frame(maxWidth: .infinity, alignment: .leading)
        .mcSurface(.raised, cornerRadius: MCRadius.card)
    }
}

private struct MCSettingRowLabels: View {
    let title: Text
    var detail: Text?
    var requiresRestart = false
    var isLocked = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: MCSpacing.xSmall) {
                title
                    .font(MCTypography.body)
                    .fixedSize(horizontal: false, vertical: true)
                if requiresRestart {
                    MCRestartBadge()
                }
                if isLocked {
                    Image(systemName: "lock.fill")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel(Text("studio.settings.locked"))
                }
            }
            if let detail {
                detail
                    .font(MCTypography.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// Label + optional detail + trailing control, with restart/lock affordances.
struct MCSettingRow<Trailing: View>: View {
    let title: Text
    var detail: Text?
    var requiresRestart = false
    var isLocked = false
    @ViewBuilder var trailing: Trailing

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: MCSpacing.medium) {
                MCSettingRowLabels(
                    title: title,
                    detail: detail,
                    requiresRestart: requiresRestart,
                    isLocked: isLocked
                )
                Spacer(minLength: MCSpacing.small)
                trailing
            }
            VStack(alignment: .leading, spacing: MCSpacing.xSmall) {
                MCSettingRowLabels(
                    title: title,
                    detail: detail,
                    requiresRestart: requiresRestart,
                    isLocked: isLocked
                )
                trailing
            }
        }
        .padding(.vertical, MCSpacing.small)
        .opacity(isLocked ? 0.6 : 1)
    }
}

extension MCSettingRow {
    init(
        _ titleKey: String,
        detailKey: String? = nil,
        requiresRestart: Bool = false,
        isLocked: Bool = false,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.title = Text(LocalizedStringKey(titleKey))
        self.detail = detailKey.map { Text(LocalizedStringKey($0)) }
        self.requiresRestart = requiresRestart
        self.isLocked = isLocked
        self.trailing = trailing()
    }
}

/// Switch row bound to a Bool. Always keeps the switch right-aligned on the same row.
struct MCToggleRow: View {
    let titleKey: String
    @Binding var isOn: Bool
    var detailKey: String?
    var requiresRestart = false
    var isLocked = false

    var body: some View {
        HStack(alignment: .center, spacing: MCSpacing.medium) {
            MCSettingRowLabels(
                title: Text(LocalizedStringKey(titleKey)),
                detail: detailKey.map { Text(LocalizedStringKey($0)) },
                requiresRestart: requiresRestart,
                isLocked: isLocked
            )
            Spacer(minLength: MCSpacing.small)
            Toggle("", isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .accessibilityLabel(Text(LocalizedStringKey(titleKey)))
        }
        .padding(.vertical, MCSpacing.small)
        .opacity(isLocked ? 0.6 : 1)
        .disabled(isLocked)
    }
}

struct MCValueRow: View {
    let titleKey: String
    let value: String
    var monospaced = true

    var body: some View {
        MCSettingRow(titleKey) {
            Text(verbatim: value)
                .font(monospaced ? MCTypography.captionMono : MCTypography.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        }
    }
}

struct MCPickerRow<Selection: Hashable, Content: View>: View {
    let title: Text
    var detail: Text?
    @Binding var selection: Selection
    var requiresRestart = false
    var isLocked = false
    var helpKey: String?
    @ViewBuilder var content: Content

    var body: some View {
        MCSettingRow(
            title: title,
            detail: detail,
            requiresRestart: requiresRestart,
            isLocked: isLocked
        ) {
            Picker("", selection: $selection) {
                content
            }
            .labelsHidden()
            .fixedSize()
            .help(helpKey.map { Text(LocalizedStringKey($0)) } ?? Text(verbatim: ""))
        }
        .disabled(isLocked)
    }
}

extension MCPickerRow {
    init(
        _ titleKey: String,
        detailKey: String? = nil,
        selection: Binding<Selection>,
        requiresRestart: Bool = false,
        @ViewBuilder content: () -> Content
    ) {
        self.title = Text(LocalizedStringKey(titleKey))
        self.detail = detailKey.map { Text(LocalizedStringKey($0)) }
        self._selection = selection
        self.requiresRestart = requiresRestart
        self.content = content()
    }
}

@MainActor
enum MCFilePanels {
    struct OpenConfig {
        var title: String?
        var message: String?
        var prompt: String?
        var directoryURL: URL?
        var allowedContentTypes: [UTType] = []
        var canChooseFiles = true
        var canChooseDirectories = false
        var canCreateDirectories = false
        var showsHiddenFiles = false
        var allowsMultipleSelection = false
    }

    struct SaveConfig {
        var title: String?
        var message: String?
        var prompt: String?
        var nameFieldStringValue: String?
        var directoryURL: URL?
        var allowedContentTypes: [UTType] = []
        var canCreateDirectories = true
    }

    static func open(
        _ config: OpenConfig = OpenConfig(),
        completion: @escaping ([URL]) -> Void
    ) {
        let panel = configuredOpenPanel(config)
        panel.begin { response in
            guard response == .OK else { return }
            completion(panel.urls)
        }
    }

    static func openSingle(
        _ config: OpenConfig = OpenConfig(),
        completion: @escaping (URL) -> Void
    ) {
        open(config) { urls in
            guard let first = urls.first else { return }
            completion(first)
        }
    }

    static func openModal(_ config: OpenConfig = OpenConfig()) -> [URL] {
        let panel = configuredOpenPanel(config)
        return panel.runModal() == .OK ? panel.urls : []
    }

    static func save(
        _ config: SaveConfig = SaveConfig(),
        completion: @escaping (URL) -> Void
    ) {
        let panel = configuredSavePanel(config)
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            completion(url)
        }
    }

    static func saveModal(_ config: SaveConfig = SaveConfig()) -> URL? {
        let panel = configuredSavePanel(config)
        return panel.runModal() == .OK ? panel.url : nil
    }

    private static func configuredOpenPanel(_ config: OpenConfig) -> NSOpenPanel {
        let panel = NSOpenPanel()
        if let title = config.title { panel.title = title }
        if let message = config.message { panel.message = message }
        if let prompt = config.prompt { panel.prompt = prompt }
        if let directoryURL = config.directoryURL { panel.directoryURL = directoryURL }
        if !config.allowedContentTypes.isEmpty { panel.allowedContentTypes = config.allowedContentTypes }
        panel.canChooseFiles = config.canChooseFiles
        panel.canChooseDirectories = config.canChooseDirectories
        panel.canCreateDirectories = config.canCreateDirectories
        panel.showsHiddenFiles = config.showsHiddenFiles
        panel.allowsMultipleSelection = config.allowsMultipleSelection
        return panel
    }

    private static func configuredSavePanel(_ config: SaveConfig) -> NSSavePanel {
        let panel = NSSavePanel()
        if let title = config.title { panel.title = title }
        if let message = config.message { panel.message = message }
        if let prompt = config.prompt { panel.prompt = prompt }
        if let name = config.nameFieldStringValue { panel.nameFieldStringValue = name }
        if let directoryURL = config.directoryURL { panel.directoryURL = directoryURL }
        if !config.allowedContentTypes.isEmpty { panel.allowedContentTypes = config.allowedContentTypes }
        panel.canCreateDirectories = config.canCreateDirectories
        return panel
    }
}

/// Vertical stack inserting `MCRowDivider()` between adjacent subviews.
struct MCDividedColumn<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Group(subviews: content) { subviews in
                let firstID = subviews.first?.id
                ForEach(subviews) { subview in
                    if subview.id != firstID {
                        MCRowDivider()
                    }
                    subview
                }
            }
        }
    }
}

/// Hairline separator between rows in a card.
struct MCRowDivider: View {
    var body: some View {
        Divider().opacity(0.55)
    }
}

/// Inline note with a tone glyph (warnings, locks, explanations).
struct MCNoteRow<Accessory: View>: View {
    let text: Text
    var tone: MCTone = .neutral
    var systemImage: String?
    @ViewBuilder var accessory: Accessory

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: MCSpacing.small) {
            Image(systemName: systemImage ?? tone.symbol)
                .font(.caption)
                .foregroundStyle(tone == .neutral ? Color.secondary : tone.color)
                .accessibilityHidden(true)
            text
                .font(MCTypography.caption)
                .foregroundStyle(tone == .neutral ? Color.secondary : Color.primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            accessory
        }
        .padding(.vertical, MCSpacing.xSmall)
    }
}

extension MCNoteRow where Accessory == EmptyView {
    init(_ textKey: String, tone: MCTone = .neutral, systemImage: String? = nil) {
        self.text = Text(LocalizedStringKey(textKey))
        self.tone = tone
        self.systemImage = systemImage
        self.accessory = EmptyView()
    }

    init(verbatim: String, tone: MCTone = .neutral, systemImage: String? = nil) {
        self.text = Text(verbatim: verbatim)
        self.tone = tone
        self.systemImage = systemImage
        self.accessory = EmptyView()
    }
}

/// "Restart" capsule shown on fields that apply on next launch.
struct MCRestartBadge: View {
    var body: some View {
        Text("restart.badge")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.orange)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Capsule().fill(Color.orange.opacity(0.15)))
            .fixedSize()
            .help("restart.badge")
    }
}

/// Masonry layout: places each subview into the currently shortest column.
struct MCMasonryLayout: Layout {
    var minColumnWidth: CGFloat = 340
    var spacing: CGFloat = 12

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width: CGFloat
        if let proposed = proposal.width, proposed.isFinite, proposed > 0 {
            width = proposed
        } else {
            width = minColumnWidth
        }
        let frames = placements(width: width, subviews: subviews)
        let height = frames.map(\.maxY).max() ?? 0
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let safeWidth = bounds.width.isFinite && bounds.width > 0 ? bounds.width : minColumnWidth
        let frames = placements(width: safeWidth, subviews: subviews)
        for (index, subview) in subviews.enumerated() where index < frames.count {
            let frame = frames[index]
            subview.place(
                at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                proposal: ProposedViewSize(width: frame.width, height: frame.height)
            )
        }
    }

    static func columnCount(for width: CGFloat, minColumnWidth: CGFloat, spacing: CGFloat) -> Int {
        guard width.isFinite, width > 0, minColumnWidth.isFinite, minColumnWidth > 0 else { return 1 }
        let safeSpacing = spacing.isFinite ? max(0, spacing) : 0
        let step = minColumnWidth + safeSpacing
        guard step > 0 else { return 1 }
        let raw = (width + safeSpacing) / step
        guard raw.isFinite else { return 1 }
        return max(1, min(12, Int(raw)))
    }

    private func placements(width: CGFloat, subviews: Subviews) -> [CGRect] {
        let columns = Self.columnCount(for: width, minColumnWidth: minColumnWidth, spacing: spacing)
        let columnWidth = (width - spacing * CGFloat(columns - 1)) / CGFloat(columns)
        var heights = Array(repeating: CGFloat(0), count: columns)
        var frames: [CGRect] = []
        for subview in subviews {
            let column = heights.enumerated().min(by: { $0.element < $1.element })?.offset ?? 0
            let size = subview.sizeThatFits(ProposedViewSize(width: columnWidth, height: nil))
            let origin = CGPoint(x: CGFloat(column) * (columnWidth + spacing), y: heights[column])
            frames.append(CGRect(origin: origin, size: CGSize(width: columnWidth, height: size.height)))
            heights[column] += size.height + spacing
        }
        return frames
    }
}
