//
//  StudioTrafficViews.swift
//  PlayCover
//
//  Proxyman-style traffic browser: filterable request table, request/response detail with
//  decoded / hex bodies and one-click rule creation.
//

import AppKit
import ImageIO
import PlayCoverCore
import PlayCoverNetwork
import SwiftUI
import UniformTypeIdentifiers

enum StudioTrafficFilter: String, CaseIterable, Hashable {
    case all
    case decrypted
    case direct
    case rewritten
    case blocked
    case websocket
    case tunnel
    case error

    var titleKey: String { "mitm.monitor.filter.\(rawValue)" }

    func matches(_ entry: MITMCaptureEntry) -> Bool {
        switch self {
        case .all:
            return true
        case .decrypted:
            return entry.disposition == .decrypted
                || entry.disposition == .forwarded
                || entry.disposition == .rewritten
                || entry.disposition == .redirected
        case .direct:
            return entry.disposition == .direct || entry.isMetadataOnly
        case .rewritten:
            return !entry.appliedMutations.isEmpty
                || entry.disposition == .rewritten
                || entry.disposition == .mocked
                || entry.disposition == .redirected
        case .blocked:
            return entry.disposition == .blocked || entry.disposition == .mocked200
        case .websocket:
            return entry.isWebSocket
        case .tunnel:
            return entry.disposition == .tunnel
        case .error:
            return entry.disposition == .error
        }
    }
}

enum StudioTrafficModel {
    static func filtered(
        _ entries: [MITMCaptureEntry],
        filter: StudioTrafficFilter,
        query: String
    ) -> [MITMCaptureEntry] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return entries.filter { entry in
            guard filter.matches(entry) else { return false }
            guard !trimmed.isEmpty else { return true }
            return entry.urlString.localizedCaseInsensitiveContains(trimmed)
                || entry.method.localizedCaseInsensitiveContains(trimmed)
                || (entry.matchedRule?.localizedCaseInsensitiveContains(trimmed) ?? false)
                || entry.statusCode.map { String($0).contains(trimmed) } == true
        }
    }

    static func tone(for entry: MITMCaptureEntry) -> MCTone {
        switch entry.disposition {
        case .blocked, .error: return .critical
        case .mocked200, .mocked: return .caution
        case .rewritten, .direct: return .info
        case .redirected, .tunnel: return .accent
        case .decrypted, .forwarded:
            guard let code = entry.statusCode else { return .neutral }
            if (200..<300).contains(code) { return .positive }
            if (300..<400).contains(code) { return .info }
            return .caution
        }
    }

    static func statusLabel(_ entry: MITMCaptureEntry) -> String {
        entry.statusCode.flatMap { $0 > 0 ? String($0) : nil } ?? entry.disposition.rawValue.uppercased()
    }

    static func blockRule(for host: String) -> String { "||\(host)^" }
    static func allowRule(for host: String) -> String { "@@||\(host)^" }
    static func mitmRule(for host: String) -> String { "DOMAIN-SUFFIX,\(host),MITM" }
    static func noMitmRule(for host: String) -> String { "DOMAIN-SUFFIX,\(host),NO-MITM" }

    static func filterCounts(for entries: [MITMCaptureEntry]) -> [StudioTrafficFilter: Int] {
        var decrypted = 0
        var direct = 0
        var rewritten = 0
        var blocked = 0
        var websocket = 0
        var tunnel = 0
        var error = 0
        for entry in entries {
            switch entry.disposition {
            case .decrypted, .forwarded:
                decrypted += 1
            case .rewritten:
                decrypted += 1
                rewritten += 1
            case .redirected:
                decrypted += 1
                rewritten += 1
            case .direct:
                direct += 1
            case .mocked:
                rewritten += 1
            case .blocked, .mocked200:
                blocked += 1
            case .tunnel:
                tunnel += 1
            case .error:
                error += 1
            }
            if entry.isMetadataOnly && entry.disposition != .direct {
                direct += 1
            }
            if !entry.appliedMutations.isEmpty
                && entry.disposition != .rewritten
                && entry.disposition != .redirected
                && entry.disposition != .mocked {
                rewritten += 1
            }
            if entry.isWebSocket {
                websocket += 1
            }
        }
        return [
            .all: entries.count,
            .decrypted: decrypted,
            .direct: direct,
            .rewritten: rewritten,
            .blocked: blocked,
            .websocket: websocket,
            .tunnel: tunnel,
            .error: error
        ]
    }
}

private final class StudioTrafficFilterMemo {
    private var lastCount: Int = -1
    private var lastFirstID: UUID?
    private var lastLastID: UUID?
    private var lastRevision: UInt64 = 0
    private var lastFilter: StudioTrafficFilter = .all
    private var lastQuery: String = ""
    private var cachedVisible: [MITMCaptureEntry] = []
    private var cachedCounts: [StudioTrafficFilter: Int] = [:]
    private var countsValid = false

    func resolve(
        entries: [MITMCaptureEntry],
        revision: UInt64 = 0,
        filter: StudioTrafficFilter,
        query: String
    ) -> (visible: [MITMCaptureEntry], counts: [StudioTrafficFilter: Int]) {
        let count = entries.count
        let firstID = entries.first?.id
        let lastID = entries.last?.id
        let entriesSame = revision == lastRevision
            && count == lastCount
            && firstID == lastFirstID
            && lastID == lastLastID
        if !entriesSame || !countsValid {
            cachedCounts = StudioTrafficModel.filterCounts(for: entries)
            countsValid = true
        }
        if entriesSame && filter == lastFilter && query == lastQuery {
            return (cachedVisible, cachedCounts)
        }
        lastRevision = revision
        lastCount = count
        lastFirstID = firstID
        lastLastID = lastID
        lastFilter = filter
        lastQuery = query
        cachedVisible = StudioTrafficModel.filtered(entries, filter: filter, query: query)
        return (cachedVisible, cachedCounts)
    }
}

/// Table + detail for a list of captured entries.
struct StudioTrafficBrowser: View {
    @Environment(AppsVM.self) private var appsVM
    @Environment(MITMProxyCoordinator.self) private var mitm
    @Environment(\.locale) private var locale
    @Environment(PlayCoverDependencies.self) private var dependencies

    let entries: [MITMCaptureEntry]
    var captureRevision: UInt64 = 0
    /// When non-nil, clear/export act on this app's capture store.
    var bundleID: String?
    var compact = false

    @State private var query = ""
    @State private var filter = StudioTrafficFilter.all.rawValue
    @State private var selectedID: MITMCaptureEntry.ID?
    @State private var showClearConfirm = false
    @State private var replayTarget: MITMCaptureEntry?
    @State private var filterMemo = StudioTrafficFilterMemo()

    var body: some View {
        let activeFilter = StudioTrafficFilter(rawValue: filter) ?? .all
        let memoized = filterMemo.resolve(
            entries: entries,
            revision: captureRevision,
            filter: activeFilter,
            query: query
        )
        let visible = memoized.visible
        let selectedEntry = visible.first { $0.id == selectedID }
        let chipCounts = memoized.counts
        VStack(spacing: 0) {
            MCCommandSearchBar(
                text: $query,
                promptKey: "mitm.monitor.search",
                chips: StudioTrafficFilter.allCases.map { item in
                    MCFilterChip(
                        id: item.rawValue,
                        titleKey: item.titleKey,
                        count: chipCounts[item, default: 0]
                    )
                },
                selection: $filter
            ) {
                if let bundleID {
                    Button { exportHAR(bundleID) } label: { Label(
                        "mitm.monitor.exportHAR",
                        systemImage: "square.and.arrow.up"
                    ) }
                        .disabled(entries.isEmpty)
                    Button(role: .destructive) { showClearConfirm = true } label: { Label(
                        "mitm.monitor.clear",
                        systemImage: "trash"
                    ) }
                        .disabled(entries.isEmpty)
                }
            }
            .labelStyle(.iconOnly)
            .padding(.horizontal, MCSpacing.medium)
            .padding(.vertical, MCSpacing.small)
            Divider().opacity(0.5)
            if visible.isEmpty {
                MCEmptyState(
                    systemImage: "network",
                    titleKey: "mitm.monitor.emptyTitle",
                    messageKey: "mitm.monitor.emptySubtitle",
                    tone: .neutral
                )
            } else if compact {
                VStack(spacing: 0) {
                    table(visible).frame(minHeight: 180)
                    Divider()
                    StudioTrafficDetail(
                        entry: selectedEntry,
                        onEditReplay: { replayTarget = $0 },
                        onQuickReplay: { quickReplay($0) }
                    )
                    .frame(minHeight: 200)
                }
            } else {
                HSplitView {
                    table(visible).frame(minWidth: 380)
                    StudioTrafficDetail(
                        entry: selectedEntry,
                        onEditReplay: { replayTarget = $0 },
                        onQuickReplay: { quickReplay($0) }
                    )
                    .frame(minWidth: 320)
                }
            }
        }
        .alert("confirm.clearCaptures.title", isPresented: $showClearConfirm) {
            Button("button.Cancel", role: .cancel) {}
            Button("mitm.monitor.clear", role: .destructive) {
                selectedID = nil
                if let bundleID { mitm.clearCaptures(for: bundleID) }
            }
        }
        .sheet(item: $replayTarget) { target in
            StudioReplaySheet(entry: target) { result in
                if let result {
                    selectedID = result.id
                }
                replayTarget = nil
            }
        }
        .onAppear {
            if selectedID == nil {
                selectedID = visible.first?.id
            }
        }
        .onChange(of: visible.first?.id) { _, newFirst in
            if selectedID == nil {
                selectedID = newFirst
            }
        }
    }

    private func table(_ rows: [MITMCaptureEntry]) -> some View {
        Table(rows, selection: $selectedID) {
            TableColumn("studio.traffic.time") { entry in
                Text(verbatim: entry.timestamp.formatted(date: .omitted, time: .standard))
                    .font(MCTypography.captionMono)
                    .foregroundStyle(.secondary)
            }
            .width(min: 60, ideal: 70, max: 80)
            TableColumn("studio.traffic.method") { entry in
                HStack(spacing: 4) {
                    Text(verbatim: entry.method).font(MCTypography.tabularStrong)
                    if entry.isReplayed {
                        Image(systemName: "arrow.clockwise")
                            .font(.caption2)
                            .foregroundStyle(MCTone.info.color)
                    }
                    if entry.isWebSocket {
                        Image(systemName: "bolt.horizontal.fill")
                            .font(.caption2)
                            .foregroundStyle(MCTone.accent.color)
                    }
                }
            }
            .width(min: 52, ideal: 68, max: 84)
            TableColumn("studio.traffic.host") { entry in
                Text(verbatim: entry.host).font(MCTypography.captionMono).lineLimit(1)
            }
            .width(min: 100, ideal: 170)
            TableColumn("studio.traffic.path") { entry in
                HStack(spacing: 4) {
                    if !entry.appliedMutations.isEmpty {
                        Image(systemName: "wand.and.stars")
                            .font(.caption2)
                            .foregroundStyle(MCTone.info.color)
                    }
                    Text(verbatim: entry.path)
                        .font(MCTypography.captionMono)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .width(min: 100, ideal: 220)
            TableColumn("studio.traffic.status") { entry in
                MCStatusPill(
                    verbatim: StudioTrafficModel.statusLabel(entry),
                    tone: StudioTrafficModel.tone(for: entry),
                    compact: true
                )
            }
            .width(min: 56, ideal: 72, max: 96)
            TableColumn("studio.traffic.duration") { entry in
                let label = (entry.isMetadataOnly && entry.durationMs == 0)
                    ? "—"
                    : String(format: "%.0f ms", entry.durationMs)
                Text(verbatim: label)
                    .font(MCTypography.captionMono)
                    .foregroundStyle(.secondary)
            }
            .width(min: 50, ideal: 64, max: 80)
            TableColumn("studio.traffic.size") { entry in
                let label = (entry.isMetadataOnly && entry.responseBody == nil)
                    ? "—"
                    : MCTelemetryFormatter.fileBytes(UInt64(entry.responseBody?.count ?? 0))
                Text(verbatim: label)
                    .font(MCTypography.captionMono)
                    .foregroundStyle(.secondary)
            }
            .width(min: 50, ideal: 64, max: 90)
        }
        .tableStyle(.inset(alternatesRowBackgrounds: true))
        .contextMenu(forSelectionType: MITMCaptureEntry.ID.self) { ids in
            if let id = ids.first, let entry = rows.first(where: { $0.id == id }) {
                ruleMenu(for: entry)
            }
        }
    }

    @ViewBuilder
    private func ruleMenu(for entry: MITMCaptureEntry) -> some View {
        let app = appsVM.apps.first { $0.info.bundleIdentifier == entry.bundleID }
        Button("studio.traffic.replay", systemImage: "arrow.clockwise") {
            quickReplay(entry)
        }
        .disabled(entry.isMetadataOnly)
        Button("studio.traffic.editReplay", systemImage: "paperplane") {
            replayTarget = entry
        }
        .disabled(entry.isMetadataOnly)
        Button("studio.traffic.copyCurl", systemImage: "terminal") {
            MITMCurlExporter.cURLCommand(for: entry, redactSensitive: true)
                .copyToClipBoard(transient: true)
        }
        Button("studio.traffic.mockFromResponse", systemImage: "wand.and.stars") {
            guard let app else { return }
            let rule = RewriteStudio.makeQuickMockRule(from: entry, locale: locale)
            updateAppSettings(app) { data in
                data.networkRewriteRules.append(rule)
            }
        }
        .disabled(app == nil || entry.isMetadataOnly)
        Divider()
        Button("studio.traffic.mitmHost", systemImage: "lock.open") {
            guard let app else { return }
            updateAppSettings(app) { data in
                data.blockedURLPatterns = StudioRuleListController.adding(
                    StudioTrafficModel.mitmRule(for: entry.host), to: data.blockedURLPatterns
                )
            }
        }
        .disabled(app == nil)
        Button("studio.traffic.noMitmHost", systemImage: "shield.slash") {
            guard let app else { return }
            updateAppSettings(app) { data in
                data.blockedURLPatterns = StudioRuleListController.adding(
                    StudioTrafficModel.noMitmRule(for: entry.host), to: data.blockedURLPatterns
                )
            }
        }
        .disabled(app == nil)
        Button("studio.traffic.blockHost", systemImage: "hand.raised") {
            guard let app else { return }
            updateAppSettings(app) { data in
                data.blockedURLPatterns = StudioRuleListController.adding(
                    StudioTrafficModel.blockRule(for: entry.host), to: data.blockedURLPatterns
                )
            }
        }
        .disabled(app == nil)
        Button("studio.traffic.allowHost", systemImage: "checkmark.shield") {
            guard let app else { return }
            updateAppSettings(app) { data in
                data.blockedURLPatterns = StudioRuleListController.adding(
                    StudioTrafficModel.allowRule(for: entry.host), to: data.blockedURLPatterns
                )
            }
        }
        .disabled(app == nil)
        Divider()
        Button("studio.traffic.copyURL", systemImage: "link") {
            HARExporter.redactURLString(entry.urlString).copyToClipBoard(transient: true)
        }
    }

    private func updateAppSettings(_ app: PlayApp, _ mutate: (inout AppSettingsData) -> Void) {
        app.settings.update(mutate)
        _ = app.settings.flush()
        let snapshot = app.settings.settings
        let targetBundle = app.info.bundleIdentifier
        Task { @MainActor in
            await mitm.updateLiveConfiguration(for: targetBundle, settings: snapshot)
        }
    }

    private func quickReplay(_ entry: MITMCaptureEntry) {
        Task { @MainActor in
            do {
                let replayed = try await mitm.replay(entryID: entry.id, for: entry.bundleID)
                selectedID = replayed.id
            } catch {
                PlayCoverDiagnostics.reportError(error)
            }
        }
    }

    private func exportHAR(_ bundleID: String) {
        let config = MCFilePanels.SaveConfig(
            nameFieldStringValue: "\(bundleID)-traffic.har",
            allowedContentTypes: [UTType(filenameExtension: "har") ?? .json, .json]
        )
        MCFilePanels.save(config) { url in
            let store = mitm.captureStore(for: bundleID)
            Task.detached(priority: .userInitiated) {
                do {
                    let data = try store.exportHAR()
                    try POSIXFileIO.writeFileAtomicallyNoFollow(
                        data: data,
                        to: url,
                        permissions: 0o600
                    )
                } catch {
                    await MainActor.run {
                        PlayCoverDiagnostics.reportError(error)
                    }
                }
            }
        }
    }
}

private enum StudioTrafficDetailTab: String, CaseIterable, Identifiable {
    case request
    case response
    case query
    case diff
    case ws

    var id: String { rawValue }
}

/// Request / response / query / diff / WebSocket inspector for one entry.
struct StudioTrafficDetail: View {
    @Environment(MITMProxyCoordinator.self) private var mitm

    let entry: MITMCaptureEntry?
    var onEditReplay: ((MITMCaptureEntry) -> Void)?
    var onQuickReplay: ((MITMCaptureEntry) -> Void)?

    @State private var tab: StudioTrafficDetailTab = .request
    @State private var showHex = false
    @State private var decodedKey: String = ""
    @State private var decodedFormatted: FormattedHTTPBody?
    @State private var decodedHex: String?
    @State private var decodedPreviewImage: NSImage?

    init(
        entry: MITMCaptureEntry?,
        onEditReplay: ((MITMCaptureEntry) -> Void)? = nil,
        onQuickReplay: ((MITMCaptureEntry) -> Void)? = nil
    ) {
        self.entry = entry
        self.onEditReplay = onEditReplay
        self.onQuickReplay = onQuickReplay
    }

    var body: some View {
        if let entry {
            let queryItems = MITMQueryParser.queryItems(for: entry.urlString)
            let visibleTabs = availableTabs(for: entry, queryCount: queryItems.count)
            let baseKey = "\(entry.id.uuidString)-\(tab.rawValue)"
            VStack(alignment: .leading, spacing: 0) {
                detailHeader(entry: entry, visibleTabs: visibleTabs)
                Divider().opacity(0.5)
                ScrollView {
                    VStack(alignment: .leading, spacing: MCSpacing.medium) {
                        detailBody(entry: entry, queryItems: queryItems, baseKey: baseKey)
                    }
                    .padding(MCSpacing.medium)
                }
            }
            .onChange(of: entry.id) { _, _ in
                if !visibleTabs.contains(tab) {
                    tab = .request
                }
            }
            .task(id: "\(baseKey)-\(showHex)") {
                await decodeCurrentTabPayload(entry: entry, baseKey: baseKey)
            }
        } else {
            MCEmptyState(systemImage: "doc.text.magnifyingglass", titleKey: "mitm.monitor.selectTitle", tone: .neutral)
        }
    }

    private func decodeCurrentTabPayload(entry: MITMCaptureEntry, baseKey: String) async {
        let activeTab = tab
        guard activeTab == .request || activeTab == .response else { return }
        let rawData = (activeTab == .request) ? entry.requestBody : entry.responseBody
        let rawHeaders = (activeTab == .request) ? entry.requestHeaders : entry.responseHeaders
        guard let rawData, !rawData.isEmpty else {
            decodedKey = baseKey
            decodedFormatted = nil
            decodedHex = nil
            decodedPreviewImage = nil
            return
        }

        let needFormatted = (decodedKey != baseKey)
        let needHex = showHex && (decodedKey != baseKey || decodedHex == nil)
        let isResponseTab = (activeTab == .response)
        let needsImageDecode = isResponseTab && needFormatted && (
            HTTPBodyDecoder.headerValue(named: "content-type", in: rawHeaders)?
                .lowercased()
                .contains("image/") == true
        )

        guard needFormatted || needHex else { return }

        let result = await Task.detached(priority: .userInitiated) {
            let inlineDisplayCharCap = 65_536
            let hexPreviewSlice = rawData.count > inlineDisplayCharCap
                ? Data(rawData.prefix(inlineDisplayCharCap))
                : rawData
            let formatted: FormattedHTTPBody?
            if needFormatted {
                let rawFormatted = HTTPBodyDecoder.formatDisplayText(rawData, headers: rawHeaders)
                if rawFormatted.text.count > inlineDisplayCharCap {
                    let cappedText = String(rawFormatted.text.prefix(inlineDisplayCharCap))
                        + "\n… [display truncated at 65,536 chars]"
                    let updatedDecoded = DecodedHTTPBody(
                        data: rawFormatted.decoded.data,
                        appliedEncodings: rawFormatted.decoded.appliedEncodings,
                        outputTruncated: true,
                        decodingFailed: rawFormatted.decoded.decodingFailed
                    )
                    formatted = FormattedHTTPBody(
                        text: cappedText,
                        isHex: rawFormatted.isHex,
                        decoded: updatedDecoded
                    )
                } else {
                    formatted = rawFormatted
                }
            } else {
                formatted = nil
            }
            let hex = needHex ? HTTPBodyDecoder.hexString(for: hexPreviewSlice) : nil
            let decodedCG: CGImage?
            if needsImageDecode, let source = CGImageSourceCreateWithData(rawData as CFData, nil) {
                let thumbOpts: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceThumbnailMaxPixelSize: 640,
                    kCGImageSourceCreateThumbnailWithTransform: true
                ]
                decodedCG = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary)
            } else {
                decodedCG = nil
            }
            return (formatted, hex, decodedCG)
        }.value

        guard !Task.isCancelled else { return }
        if needFormatted {
            decodedFormatted = result.0
            if let cgImage = result.2 {
                decodedPreviewImage = NSImage(
                    cgImage: cgImage,
                    size: NSSize(width: cgImage.width, height: cgImage.height)
                )
            } else {
                decodedPreviewImage = nil
            }
            decodedHex = result.1
            decodedKey = baseKey
        } else if needHex {
            decodedHex = result.1
        }
    }

    private func availableTabs(for entry: MITMCaptureEntry, queryCount: Int) -> [StudioTrafficDetailTab] {
        var tabs: [StudioTrafficDetailTab] = [.request, .response]
        if queryCount > 0 { tabs.append(.query) }
        if !entry.appliedMutations.isEmpty { tabs.append(.diff) }
        if entry.isWebSocket { tabs.append(.ws) }
        return tabs
    }

    private func detailHeader(entry: MITMCaptureEntry, visibleTabs: [StudioTrafficDetailTab]) -> some View {
        VStack(alignment: .leading, spacing: MCSpacing.xSmall) {
            Text(verbatim: entry.urlString)
                .font(.system(.callout, design: .monospaced))
                .lineLimit(2)
                .textSelection(.enabled)
            HStack(spacing: MCSpacing.small) {
                Text(verbatim: entry.method).font(MCTypography.tabularStrong)
                MCStatusPill(
                    verbatim: StudioTrafficModel.statusLabel(entry),
                    tone: StudioTrafficModel.tone(for: entry),
                    compact: true
                )
                Text(verbatim: String(format: "%.1f ms", entry.durationMs))
                    .font(MCTypography.captionMono)
                    .foregroundStyle(.secondary)
                if entry.isReplayed {
                    MCStatusPill(verbatim: "REPLAY", tone: .info, compact: true)
                }
                if entry.isWebSocket {
                    MCStatusPill(verbatim: "WS", tone: .accent, compact: true)
                }
                if let layer = entry.transportLayer, !layer.isEmpty {
                    MCStatusPill(verbatim: layer, tone: .neutral, compact: true)
                }
                if let matched = entry.matchedRule, !matched.isEmpty {
                    MCStatusPill(verbatim: matched, tone: .neutral, compact: true)
                }
                Spacer(minLength: 0)
                if !entry.isMetadataOnly, let onQuickReplay {
                    Button { onQuickReplay(entry) } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.borderless)
                        .help("studio.traffic.replay")
                }
                if !entry.isMetadataOnly, let onEditReplay {
                    Button { onEditReplay(entry) } label: { Image(systemName: "paperplane") }
                        .buttonStyle(.borderless)
                        .help("studio.traffic.editReplay")
                }
                Button {
                    MITMCurlExporter.cURLCommand(for: entry, redactSensitive: true)
                        .copyToClipBoard(transient: true)
                } label: {
                    Image(systemName: "terminal")
                }
                .buttonStyle(.borderless)
                .help("studio.traffic.copyCurl")
            }
            Picker("", selection: $tab) {
                ForEach(visibleTabs) { item in
                    switch item {
                    case .request: Text("mitm.monitor.tab.request").tag(item)
                    case .response: Text("mitm.monitor.tab.response").tag(item)
                    case .query: Text("studio.traffic.tab.query").tag(item)
                    case .diff: Text("studio.traffic.tab.diff").tag(item)
                    case .ws: Text("studio.traffic.tab.ws").tag(item)
                    }
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .controlSize(.small)
        }
        .padding(MCSpacing.medium)
    }

    @ViewBuilder
    private func detailBody(
        entry: MITMCaptureEntry,
        queryItems: [NetworkQueryParam],
        baseKey: String
    ) -> some View {
        let isCacheReady = (decodedKey == baseKey)
        if entry.isMetadataOnly {
            MCNoteRow("studio.traffic.metadataOnlyBanner", tone: .info)
        }
        switch tab {
        case .request:
            headers(entry.requestHeaders)
            bodySection(
                hasData: entry.requestBody?.isEmpty == false,
                truncated: entry.requestBodyTruncated,
                formatted: isCacheReady ? decodedFormatted : nil,
                hexText: isCacheReady ? decodedHex : nil
            )
        case .response:
            if let error = entry.errorDescription, !error.isEmpty {
                MCNoteRow(verbatim: error, tone: .critical)
            }
            headers(entry.responseHeaders)
            imagePreviewIfApplicable(image: isCacheReady ? decodedPreviewImage : nil)
            bodySection(
                hasData: entry.responseBody?.isEmpty == false,
                truncated: entry.responseBodyTruncated,
                formatted: isCacheReady ? decodedFormatted : nil,
                hexText: isCacheReady ? decodedHex : nil
            )
        case .query:
            querySection(queryItems)
        case .diff:
            diffSection(entry)
        case .ws:
            webSocketSection(entry)
        }
    }

    private func headers(_ values: [String: String]) -> some View {
        VStack(alignment: .leading, spacing: MCSpacing.xxSmall) {
            Text("mitm.monitor.headers").font(MCTypography.eyebrow).textCase(.uppercase).foregroundStyle(.secondary)
            if values.isEmpty {
                Text("mitm.monitor.none").font(.caption).foregroundStyle(.tertiary)
            } else {
                Grid(alignment: .topLeading, horizontalSpacing: MCSpacing.small, verticalSpacing: 3) {
                    ForEach(values.keys.sorted(), id: \.self) { key in
                        GridRow {
                            Text(verbatim: key)
                                .font(MCTypography.tabularStrong)
                                .foregroundStyle(.secondary)
                            Text(verbatim: values[key] ?? "")
                                .font(MCTypography.captionMono)
                                .textSelection(.enabled)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func imagePreviewIfApplicable(image: NSImage?) -> some View {
        if let image {
            VStack(alignment: .leading, spacing: MCSpacing.xxSmall) {
                Text("studio.traffic.imagePreview")
                    .font(MCTypography.eyebrow)
                    .textCase(.uppercase)
                    .foregroundStyle(.secondary)
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 320, maxHeight: 200)
                    .mcSurface(.sunken, cornerRadius: MCRadius.control)
            }
        }
    }

    private func querySection(_ items: [NetworkQueryParam]) -> some View {
        VStack(alignment: .leading, spacing: MCSpacing.xxSmall) {
            Text("studio.traffic.tab.query").font(MCTypography.eyebrow).textCase(.uppercase).foregroundStyle(.secondary)
            Grid(alignment: .topLeading, horizontalSpacing: MCSpacing.small, verticalSpacing: 4) {
                ForEach(items) { item in
                    GridRow {
                        Text(verbatim: item.name).font(MCTypography.tabularStrong).foregroundStyle(.secondary)
                        Text(verbatim: item.value).font(MCTypography.captionMono).textSelection(.enabled)
                    }
                }
            }
        }
    }

    private func diffSection(_ entry: MITMCaptureEntry) -> some View {
        VStack(alignment: .leading, spacing: MCSpacing.small) {
            Text("studio.traffic.appliedMutations")
                .font(MCTypography.eyebrow)
                .textCase(.uppercase)
                .foregroundStyle(.secondary)
            ForEach(Array(entry.appliedMutations.enumerated()), id: \.offset) { _, mut in
                HStack(spacing: MCSpacing.small) {
                    MCStatusPill(verbatim: mut.actionType, tone: .info, compact: true)
                    Text(verbatim: mut.ruleName).font(MCTypography.tabularStrong)
                    Text(verbatim: mut.summary).font(MCTypography.captionMono).foregroundStyle(.secondary)
                }
            }
            if let origReq = entry.originalRequestHeaders, origReq != entry.requestHeaders {
                Divider()
                Text("studio.traffic.originalRequestHeaders")
                    .font(MCTypography.eyebrow)
                    .textCase(.uppercase)
                    .foregroundStyle(.secondary)
                headers(origReq)
            }
            if let origResp = entry.originalResponseHeaders, origResp != entry.responseHeaders {
                Divider()
                Text("studio.traffic.originalResponseHeaders")
                    .font(MCTypography.eyebrow)
                    .textCase(.uppercase)
                    .foregroundStyle(.secondary)
                headers(origResp)
            }
        }
    }

    private func webSocketSection(_ entry: MITMCaptureEntry) -> some View {
        let frames = mitm.webSocketFrames(for: entry.bundleID, entryID: entry.id)
        return VStack(alignment: .leading, spacing: MCSpacing.small) {
            Text("studio.traffic.tab.ws").font(MCTypography.eyebrow).textCase(.uppercase).foregroundStyle(.secondary)
            if frames.isEmpty {
                MCNoteRow("studio.traffic.ws.empty")
            } else {
                LazyVStack(alignment: .leading, spacing: MCSpacing.xSmall) {
                    ForEach(frames) { frame in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: MCSpacing.xSmall) {
                                Image(
                                    systemName: frame.direction == .outbound
                                        ? "arrow.up.circle.fill"
                                        : "arrow.down.circle.fill"
                                )
                                .foregroundStyle(
                                    frame.direction == .outbound
                                        ? MCTone.info.color
                                        : MCTone.positive.color
                                )
                                MCStatusPill(
                                    verbatim: "op:\(frame.opcode) · \(frame.payloadSize) B",
                                    tone: .neutral,
                                    compact: true
                                )
                                Spacer(minLength: 0)
                                Text(verbatim: frame.timestamp.formatted(date: .omitted, time: .standard))
                                    .font(MCTypography.captionMono)
                                    .foregroundStyle(.tertiary)
                            }
                            if let text = frame.previewText, !text.isEmpty {
                                Text(verbatim: text)
                                    .font(MCTypography.captionMono)
                                    .textSelection(.enabled)
                            } else if !frame.payloadHex.isEmpty {
                                Text(verbatim: frame.payloadHex)
                                    .font(MCTypography.captionMono)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(MCSpacing.xSmall)
                        .mcSurface(.sunken, cornerRadius: MCRadius.control)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func bodySection(
        hasData: Bool,
        truncated: Bool,
        formatted: FormattedHTTPBody?,
        hexText: String?
    ) -> some View {
        VStack(alignment: .leading, spacing: MCSpacing.xSmall) {
            HStack(spacing: MCSpacing.small) {
                Text("mitm.monitor.body").font(MCTypography.eyebrow).textCase(.uppercase).foregroundStyle(.secondary)
                if let encodings = formatted?.decoded.appliedEncodings, !encodings.isEmpty {
                    MCStatusPill(verbatim: encodings.joined(separator: " → "), tone: .info, compact: true)
                }
                if truncated || formatted?.decoded.outputTruncated == true {
                    MCStatusPill("mitm.monitor.truncated", tone: .caution, compact: true)
                }
                Spacer(minLength: 0)
                if hasData {
                    Picker("", selection: $showHex) {
                        Text("mitm.monitor.body.decoded").tag(false)
                        Text("mitm.monitor.body.rawHex").tag(true)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                }
            }
            if hasData {
                if let textToShow = showHex ? hexText : formatted?.text {
                    Text(verbatim: textToShow)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(MCSpacing.small)
                        .mcSurface(.sunken, cornerRadius: MCRadius.control)
                } else {
                    ProgressView()
                        .controlSize(.small)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(MCSpacing.small)
                }
            } else {
                Text("mitm.monitor.emptyBody").font(.caption).foregroundStyle(.tertiary)
            }
        }
    }
}
