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
    case blocked
    case tunnel
    case error

    var titleKey: String { "mitm.monitor.filter.\(rawValue)" }

    func matches(_ entry: MITMCaptureEntry) -> Bool {
        switch self {
        case .all: return true
        case .decrypted: return entry.disposition == .decrypted || entry.disposition == .forwarded
        case .blocked: return entry.disposition == .blocked || entry.disposition == .mocked200
        case .tunnel: return entry.disposition == .tunnel
        case .error: return entry.disposition == .error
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
                || entry.statusCode.map { String($0).contains(trimmed) } == true
        }
    }

    static func tone(for entry: MITMCaptureEntry) -> MCTone {
        switch entry.disposition {
        case .blocked, .error: return .critical
        case .mocked200: return .caution
        case .tunnel: return .accent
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
}

/// Table + detail for a list of captured entries.
struct V11TrafficBrowser: View {
    @Environment(AppsVM.self) private var appsVM
    @Environment(MITMProxyCoordinator.self) private var mitm
    @Environment(PlayCoverDependencies.self) private var dependencies

    let entries: [MITMCaptureEntry]
    /// When non-nil, clear/export act on this app's capture store.
    var bundleID: String?
    var compact = false

    @State private var query = ""
    @State private var filter = V11TrafficFilter.all.rawValue
    @State private var selectedID: MITMCaptureEntry.ID?
    @State private var showClearConfirm = false

    var body: some View {
        let visible = V11TrafficModel.filtered(
            entries,
            filter: V11TrafficFilter(rawValue: filter) ?? .all,
            query: query
        )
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
                    V11TrafficDetail(entry: visible.first { $0.id == selectedID })
                        .frame(minHeight: 200)
                }
            } else {
                HSplitView {
                    table(visible).frame(minWidth: 380)
                    V11TrafficDetail(entry: visible.first { $0.id == selectedID })
                        .frame(minWidth: 300)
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
                Text(verbatim: entry.method).font(MCTypography.tabularStrong)
            }
            .width(min: 44, ideal: 52, max: 64)
            TableColumn("v11.traffic.host") { entry in
                Text(verbatim: entry.host).font(MCTypography.captionMono).lineLimit(1)
            }
            .width(min: 100, ideal: 170)
            TableColumn("v11.traffic.path") { entry in
                Text(verbatim: entry.path)
                    .font(MCTypography.captionMono)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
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
                Text(verbatim: String(format: "%.0f ms", entry.durationMs))
                    .font(MCTypography.captionMono)
                    .foregroundStyle(.secondary)
            }
            .width(min: 50, ideal: 64, max: 80)
            TableColumn("v11.traffic.size") { entry in
                Text(verbatim: MCTelemetryFormatter.fileBytes(UInt64(entry.responseBody?.count ?? 0)))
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
        Button("v11.traffic.blockHost", systemImage: "hand.raised") {
            app?.settings.update { data in
                data.blockedURLPatterns = V11RuleListController.adding(
                    V11TrafficModel.blockRule(for: entry.host), to: data.blockedURLPatterns
                )
            }
        }
        .disabled(app == nil)
        Button("v11.traffic.allowHost", systemImage: "checkmark.shield") {
            app?.settings.update { data in
                data.blockedURLPatterns = V11RuleListController.adding(
                    V11TrafficModel.allowRule(for: entry.host), to: data.blockedURLPatterns
                )
            }
        }
        .disabled(app == nil)
        Button("v11.traffic.interceptHost", systemImage: "lock.open") {
            app?.settings.update { data in
                if !data.mitmHostPatterns.contains(entry.host) { data.mitmHostPatterns.append(entry.host) }
            }
        }
        .disabled(app == nil)
        Divider()
        Button("v11.traffic.copyURL", systemImage: "link") { entry.urlString.copyToClipBoard() }
    }

    private func exportHAR(_ bundleID: String) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(bundleID)-traffic.har"
        panel.allowedContentTypes = [UTType(filenameExtension: "har") ?? .json, .json]
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                do {
                    try mitm.exportHAR(for: bundleID).write(to: url, options: .atomic)
                } catch {
                    PlayCoverDiagnostics.reportError(error)
                }
            }
        }
    }
}

/// Request / response inspector for one entry.
struct V11TrafficDetail: View {
    let entry: MITMCaptureEntry?

    @State private var showResponse = false
    @State private var showHex = false

    var body: some View {
        if let entry {
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: MCSpacing.xxSmall) {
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
                        Spacer(minLength: 0)
                        Picker("", selection: $showResponse) {
                            Text("mitm.monitor.tab.request").tag(false)
                            Text("mitm.monitor.tab.response").tag(true)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .fixedSize()
                    }
                }
                .padding(MCSpacing.medium)
                Divider().opacity(0.5)
                ScrollView {
                    VStack(alignment: .leading, spacing: MCSpacing.medium) {
                        if showResponse, let error = entry.errorDescription, !error.isEmpty {
                            MCNoteRow(verbatim: error, tone: .critical)
                        }
                        headers(showResponse ? entry.responseHeaders : entry.requestHeaders)
                        bodySection(
                            data: showResponse ? entry.responseBody : entry.requestBody,
                            headers: showResponse ? entry.responseHeaders : entry.requestHeaders,
                            truncated: showResponse ? entry.responseBodyTruncated : entry.requestBodyTruncated
                        )
                    }
                    .padding(MCSpacing.medium)
                }
            }
        } else {
            MCEmptyState(systemImage: "doc.text.magnifyingglass", titleKey: "mitm.monitor.selectTitle", tone: .neutral)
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
