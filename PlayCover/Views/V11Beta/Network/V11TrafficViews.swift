//
//  V11TrafficViews.swift
//  PlayCover
//
//  Proxyman-style traffic browser: filterable request table, request/response detail with
//  decoded / hex bodies and one-click rule creation.
//

import AppKit
import PlayCoverCore
import PlayCoverNetwork
import SwiftUI
import UniformTypeIdentifiers

enum V11TrafficFilter: String, CaseIterable, Hashable {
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

enum V11TrafficModel {
    static func filtered(_ entries: [MITMCaptureEntry], filter: V11TrafficFilter, query: String) -> [MITMCaptureEntry] {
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
}

/// Table + detail for a list of captured entries.
struct V11TrafficBrowser: View {
    @Environment(AppsVM.self) private var appsVM
    @Environment(MITMProxyCoordinator.self) private var mitm
    @Environment(\.locale) private var locale
    @Environment(PlayCoverDependencies.self) private var dependencies

    let entries: [MITMCaptureEntry]
    /// When non-nil, clear/export act on this app's capture store.
    var bundleID: String?
    var compact = false

    @State private var query = ""
    @State private var filter = V11TrafficFilter.all.rawValue
    @State private var selectedID: MITMCaptureEntry.ID?
    @State private var showClearConfirm = false
    @State private var replayTarget: MITMCaptureEntry?

    var body: some View {
        let visible = V11TrafficModel.filtered(
            entries,
            filter: V11TrafficFilter(rawValue: filter) ?? .all,
            query: query
        )
        let selectedEntry = visible.first { $0.id == selectedID }
        VStack(spacing: 0) {
            MCCommandSearchBar(
                text: $query,
                promptKey: "mitm.monitor.search",
                chips: V11TrafficFilter.allCases.map { item in
                    MCFilterChip(id: item.rawValue, titleKey: item.titleKey, count: entries.filter(item.matches).count)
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
                    V11TrafficDetail(
                        entry: selectedEntry,
                        onEditReplay: { replayTarget = $0 },
                        onQuickReplay: { quickReplay($0) }
                    )
                    .frame(minHeight: 200)
                }
            } else {
                HSplitView {
                    table(visible).frame(minWidth: 380)
                    V11TrafficDetail(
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
            V11ReplaySheet(entry: target) { result in
                if let result {
                    selectedID = result.id
                }
                replayTarget = nil
            }
        }
    }

    private func table(_ rows: [MITMCaptureEntry]) -> some View {
        Table(rows, selection: $selectedID) {
            TableColumn("v11.traffic.time") { entry in
                Text(verbatim: entry.timestamp.formatted(date: .omitted, time: .standard))
                    .font(MCTypography.captionMono)
                    .foregroundStyle(.secondary)
            }
            .width(min: 60, ideal: 70, max: 80)
            TableColumn("v11.traffic.method") { entry in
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
            TableColumn("v11.traffic.host") { entry in
                Text(verbatim: entry.host).font(MCTypography.captionMono).lineLimit(1)
            }
            .width(min: 100, ideal: 170)
            TableColumn("v11.traffic.path") { entry in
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
            TableColumn("v11.traffic.status") { entry in
                MCStatusPill(
                    verbatim: V11TrafficModel.statusLabel(entry),
                    tone: V11TrafficModel.tone(for: entry),
                    compact: true
                )
            }
            .width(min: 56, ideal: 72, max: 96)
            TableColumn("v11.traffic.duration") { entry in
                let label = (entry.isMetadataOnly && entry.durationMs == 0)
                    ? "—"
                    : String(format: "%.0f ms", entry.durationMs)
                Text(verbatim: label)
                    .font(MCTypography.captionMono)
                    .foregroundStyle(.secondary)
            }
            .width(min: 50, ideal: 64, max: 80)
            TableColumn("v11.traffic.size") { entry in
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
        Button("v11.traffic.replay", systemImage: "arrow.clockwise") {
            quickReplay(entry)
        }
        .disabled(entry.isMetadataOnly)
        Button("v11.traffic.editReplay", systemImage: "paperplane") {
            replayTarget = entry
        }
        .disabled(entry.isMetadataOnly)
        Button("v11.traffic.copyCurl", systemImage: "terminal") {
            MITMCurlExporter.cURLCommand(for: entry).copyToClipBoard()
        }
        Button("v11.traffic.mockFromResponse", systemImage: "wand.and.stars") {
            guard let app else { return }
            let rule = V11RewriteStudio.makeQuickMockRule(from: entry, locale: locale)
            updateAppSettings(app) { data in
                data.networkRewriteRules.append(rule)
            }
        }
        .disabled(app == nil || entry.isMetadataOnly)
        Divider()
        Button("v11.traffic.mitmHost", systemImage: "lock.open") {
            guard let app else { return }
            updateAppSettings(app) { data in
                data.blockedURLPatterns = V11RuleListController.adding(
                    V11TrafficModel.mitmRule(for: entry.host), to: data.blockedURLPatterns
                )
            }
        }
        .disabled(app == nil)
        Button("v11.traffic.noMitmHost", systemImage: "shield.slash") {
            guard let app else { return }
            updateAppSettings(app) { data in
                data.blockedURLPatterns = V11RuleListController.adding(
                    V11TrafficModel.noMitmRule(for: entry.host), to: data.blockedURLPatterns
                )
            }
        }
        .disabled(app == nil)
        Button("v11.traffic.blockHost", systemImage: "hand.raised") {
            guard let app else { return }
            updateAppSettings(app) { data in
                data.blockedURLPatterns = V11RuleListController.adding(
                    V11TrafficModel.blockRule(for: entry.host), to: data.blockedURLPatterns
                )
            }
        }
        .disabled(app == nil)
        Button("v11.traffic.allowHost", systemImage: "checkmark.shield") {
            guard let app else { return }
            updateAppSettings(app) { data in
                data.blockedURLPatterns = V11RuleListController.adding(
                    V11TrafficModel.allowRule(for: entry.host), to: data.blockedURLPatterns
                )
            }
        }
        .disabled(app == nil)
        Divider()
        Button("v11.traffic.copyURL", systemImage: "link") { entry.urlString.copyToClipBoard() }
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
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(bundleID)-traffic.har"
        panel.allowedContentTypes = [UTType(filenameExtension: "har") ?? .json, .json]
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            let store = mitm.captureStore(for: bundleID)
            Task.detached(priority: .userInitiated) {
                do {
                    let data = try store.exportHAR()
                    try data.write(to: url, options: .atomic)
                } catch {
                    await MainActor.run {
                        PlayCoverDiagnostics.reportError(error)
                    }
                }
            }
        }
    }
}

private enum V11TrafficDetailTab: String, CaseIterable, Identifiable {
    case request
    case response
    case query
    case diff
    case ws

    var id: String { rawValue }
}

/// Request / response / query / diff / WebSocket inspector for one entry.
struct V11TrafficDetail: View {
    @Environment(MITMProxyCoordinator.self) private var mitm

    let entry: MITMCaptureEntry?
    var onEditReplay: ((MITMCaptureEntry) -> Void)?
    var onQuickReplay: ((MITMCaptureEntry) -> Void)?

    @State private var tab: V11TrafficDetailTab = .request
    @State private var showHex = false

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
            VStack(alignment: .leading, spacing: 0) {
                detailHeader(entry: entry, visibleTabs: visibleTabs)
                Divider().opacity(0.5)
                ScrollView {
                    VStack(alignment: .leading, spacing: MCSpacing.medium) {
                        detailBody(entry: entry, queryItems: queryItems)
                    }
                    .padding(MCSpacing.medium)
                }
            }
            .onChange(of: entry.id) { _, _ in
                if !visibleTabs.contains(tab) {
                    tab = .request
                }
            }
        } else {
            MCEmptyState(systemImage: "doc.text.magnifyingglass", titleKey: "mitm.monitor.selectTitle", tone: .neutral)
        }
    }

    private func availableTabs(for entry: MITMCaptureEntry, queryCount: Int) -> [V11TrafficDetailTab] {
        var tabs: [V11TrafficDetailTab] = [.request, .response]
        if queryCount > 0 { tabs.append(.query) }
        if !entry.appliedMutations.isEmpty { tabs.append(.diff) }
        if entry.isWebSocket { tabs.append(.ws) }
        return tabs
    }

    private func detailHeader(entry: MITMCaptureEntry, visibleTabs: [V11TrafficDetailTab]) -> some View {
        VStack(alignment: .leading, spacing: MCSpacing.xSmall) {
            Text(verbatim: entry.urlString)
                .font(.system(.callout, design: .monospaced))
                .lineLimit(2)
                .textSelection(.enabled)
            HStack(spacing: MCSpacing.small) {
                Text(verbatim: entry.method).font(MCTypography.tabularStrong)
                MCStatusPill(
                    verbatim: V11TrafficModel.statusLabel(entry),
                    tone: V11TrafficModel.tone(for: entry),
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
                        .help("v11.traffic.replay")
                }
                if !entry.isMetadataOnly, let onEditReplay {
                    Button { onEditReplay(entry) } label: { Image(systemName: "paperplane") }
                        .buttonStyle(.borderless)
                        .help("v11.traffic.editReplay")
                }
                Button {
                    MITMCurlExporter.cURLCommand(for: entry).copyToClipBoard()
                } label: {
                    Image(systemName: "terminal")
                }
                .buttonStyle(.borderless)
                .help("v11.traffic.copyCurl")
            }
            Picker("", selection: $tab) {
                ForEach(visibleTabs) { item in
                    switch item {
                    case .request: Text("mitm.monitor.tab.request").tag(item)
                    case .response: Text("mitm.monitor.tab.response").tag(item)
                    case .query: Text("v11.traffic.tab.query").tag(item)
                    case .diff: Text("v11.traffic.tab.diff").tag(item)
                    case .ws: Text("v11.traffic.tab.ws").tag(item)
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
    private func detailBody(entry: MITMCaptureEntry, queryItems: [NetworkQueryParam]) -> some View {
        if entry.isMetadataOnly {
            MCNoteRow("v11.traffic.metadataOnlyBanner", tone: .info)
        }
        switch tab {
        case .request:
            headers(entry.requestHeaders)
            bodySection(
                data: entry.requestBody,
                headers: entry.requestHeaders,
                truncated: entry.requestBodyTruncated
            )
        case .response:
            if let error = entry.errorDescription, !error.isEmpty {
                MCNoteRow(verbatim: error, tone: .critical)
            }
            headers(entry.responseHeaders)
            imagePreviewIfApplicable(data: entry.responseBody, headers: entry.responseHeaders)
            bodySection(
                data: entry.responseBody,
                headers: entry.responseHeaders,
                truncated: entry.responseBodyTruncated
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
    private func imagePreviewIfApplicable(data: Data?, headers: [String: String]) -> some View {
        let contentType = HTTPBodyDecoder.headerValue(named: "content-type", in: headers)?.lowercased() ?? ""
        if contentType.contains("image/"), let data, let image = NSImage(data: data) {
            VStack(alignment: .leading, spacing: MCSpacing.xxSmall) {
                Text("v11.traffic.imagePreview")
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
            Text("v11.traffic.tab.query").font(MCTypography.eyebrow).textCase(.uppercase).foregroundStyle(.secondary)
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
            Text("v11.traffic.appliedMutations")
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
                Text("v11.traffic.originalRequestHeaders")
                    .font(MCTypography.eyebrow)
                    .textCase(.uppercase)
                    .foregroundStyle(.secondary)
                headers(origReq)
            }
            if let origResp = entry.originalResponseHeaders, origResp != entry.responseHeaders {
                Divider()
                Text("v11.traffic.originalResponseHeaders")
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
            Text("v11.traffic.tab.ws").font(MCTypography.eyebrow).textCase(.uppercase).foregroundStyle(.secondary)
            if frames.isEmpty {
                MCNoteRow("v11.traffic.ws.empty")
            } else {
                ForEach(frames) { frame in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: MCSpacing.xSmall) {
                            Image(
                                systemName: frame.direction == .outbound
                                    ? "arrow.up.circle.fill"
                                    : "arrow.down.circle.fill"
                            )
                            .foregroundStyle(frame.direction == .outbound ? MCTone.info.color : MCTone.positive.color)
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

    @ViewBuilder
    private func bodySection(data: Data?, headers: [String: String], truncated: Bool) -> some View {
        let formatted = data.flatMap { $0.isEmpty ? nil : HTTPBodyDecoder.formatDisplayText($0, headers: headers) }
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
                if formatted != nil {
                    Picker("", selection: $showHex) {
                        Text("mitm.monitor.body.decoded").tag(false)
                        Text("mitm.monitor.body.rawHex").tag(true)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                }
            }
            if let data, let formatted {
                Text(verbatim: showHex ? HTTPBodyDecoder.hexString(for: data) : formatted.text)
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(MCSpacing.small)
                    .mcSurface(.sunken, cornerRadius: MCRadius.control)
            } else {
                Text("mitm.monitor.emptyBody").font(.caption).foregroundStyle(.tertiary)
            }
        }
    }
}
