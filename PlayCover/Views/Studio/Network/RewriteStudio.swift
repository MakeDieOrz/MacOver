//
//  RewriteStudio.swift
//  PlayCover
//
//  Structured MITM Rewrite Rules manager: Mock, Redirect, Map Remote, Headers,
//  Body Replace, JSON Path Patch, Delay, and Fault Injection.
//

import PlayCoverCore
import PlayCoverNetwork
import SwiftUI

struct RewriteStudio: View {
    @Environment(MITMProxyCoordinator.self) private var mitm
    @Environment(\.locale) private var locale

    var app: PlayApp
    @Bindable var settings: AppSettings

    @State private var editingRule: NetworkRewriteRule?
    @State private var isCreatingNew = false
    @State private var showClearConfirm = false

    private var bundleID: String { app.info.bundleIdentifier }
    private var rules: [NetworkRewriteRule] { settings.settings.networkRewriteRules }

    var body: some View {
        MCSettingCard(
            titleKey: "studio.network.rewrites.title",
            subtitleKey: "studio.network.rewrites.subtitle",
            systemImage: "wand.and.stars",
            tone: rules.contains(where: \.enabled) ? .info : .neutral
        ) {
            headerControls
            if rules.isEmpty {
                MCNoteRow("studio.network.rewrites.empty")
            } else {
                ForEach(rules) { rule in
                    ruleRow(rule)
                }
            }
        }
        .sheet(item: $editingRule) { draft in
            StudioRewriteRuleEditorSheet(
                initialRule: draft,
                isNew: isCreatingNew,
                onSave: { saved in
                    saveRule(saved)
                    editingRule = nil
                },
                onCancel: {
                    editingRule = nil
                }
            )
        }
        .alert("studio.network.rewrites.clearConfirm", isPresented: $showClearConfirm) {
            Button("button.Cancel", role: .cancel) {}
            Button("settings.network.clear", role: .destructive) {
                applyUpdate { $0.networkRewriteRules.removeAll() }
            }
        }
    }

    private var headerControls: some View {
        HStack(spacing: MCSpacing.small) {
            let enabledCount = rules.filter(\.enabled).count
            MCStatusPill(
                verbatim: "\(enabledCount)/\(rules.count)",
                tone: enabledCount > 0 ? .info : .neutral,
                compact: true
            )
            Spacer(minLength: 0)
            Button {
                isCreatingNew = true
                editingRule = NetworkRewriteRule(
                    name: MCLocalizer.localized("studio.network.rewrites.defaultName", locale: locale),
                    enabled: true,
                    matcher: NetworkRewriteMatcher(urlPattern: "", methods: [], statusCodes: []),
                    action: .modifyHeaders(phase: .response, set: ["X-MacOver": "1"], remove: [])
                )
            } label: {
                Label("studio.network.rewrites.add", systemImage: "plus")
            }
            .buttonStyle(.mcSecondary)
            if !rules.isEmpty {
                Button(role: .destructive) {
                    showClearConfirm = true
                } label: {
                    Label("settings.network.clear", systemImage: "trash")
                }
                .buttonStyle(.mcSecondary)
            }
        }
        .controlSize(.small)
        .padding(.bottom, MCSpacing.small)
    }

    private func ruleRow(_ rule: NetworkRewriteRule) -> some View {
        HStack(spacing: MCSpacing.small) {
            Toggle("", isOn: Binding(
                get: { rule.enabled },
                set: { isOn in
                    applyUpdate { data in
                        if let idx = data.networkRewriteRules.firstIndex(where: { $0.id == rule.id }) {
                            data.networkRewriteRules[idx].enabled = isOn
                        }
                    }
                }
            ))
            .toggleStyle(.checkbox)
            .labelsHidden()
            .accessibilityLabel(Text(verbatim: rule.name))

            MCStatusPill(
                verbatim: Self.badgeLabel(for: rule.action),
                tone: rule.enabled ? Self.badgeTone(for: rule.action) : .neutral,
                compact: true
            )

            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: rule.name)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(rule.enabled ? .primary : .secondary)
                    .lineLimit(1)
                Text(verbatim: Self.matcherSummary(rule.matcher))
                    .font(MCTypography.captionMono)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: MCSpacing.xSmall)

            Button {
                isCreatingNew = false
                editingRule = rule
            } label: {
                Image(systemName: "pencil")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(Text(verbatim: rule.name))

            Button {
                var clone = rule
                clone.id = UUID()
                clone.name = MCLocalizer.format("studio.network.rewrites.copyFormat", locale: locale, clone.name)
                saveRule(clone)
            } label: {
                Image(systemName: "plus.square.on.square")
            }
            .buttonStyle(.borderless)
            .help("studio.network.rewrites.duplicate")

            Button(role: .destructive) {
                applyUpdate { data in
                    data.networkRewriteRules.removeAll { $0.id == rule.id }
                }
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(Text(verbatim: rule.name))
        }
        .padding(.vertical, MCSpacing.xxSmall)
    }

    private func saveRule(_ rule: NetworkRewriteRule) {
        applyUpdate { data in
            if let idx = data.networkRewriteRules.firstIndex(where: { $0.id == rule.id }) {
                data.networkRewriteRules[idx] = rule
            } else {
                data.networkRewriteRules.append(rule)
            }
        }
    }

    private func applyUpdate(_ mutate: (inout AppSettingsData) -> Void) {
        settings.update(mutate)
        _ = settings.flush()
        let snapshot = settings.settings
        Task { @MainActor in
            await mitm.updateLiveConfiguration(for: bundleID, settings: snapshot)
        }
    }

    static func badgeLabel(for action: NetworkRewriteAction) -> String {
        switch action {
        case .mockResponse: return "MOCK"
        case .redirect: return "3XX"
        case .mapRemote: return "MAP"
        case .modifyHeaders: return "HDR"
        case .replaceBody: return "BODY"
        case .jsonPatchBody: return "JSON"
        case .delay: return "DELAY"
        case .fault: return "FAULT"
        }
    }

    static func badgeTone(for action: NetworkRewriteAction) -> MCTone {
        switch action {
        case .mockResponse, .redirect: return .caution
        case .fault: return .critical
        case .delay: return .neutral
        case .mapRemote, .modifyHeaders, .replaceBody, .jsonPatchBody: return .info
        }
    }

    static func matcherSummary(_ matcher: NetworkRewriteMatcher) -> String {
        var parts: [String] = []
        if !matcher.methods.isEmpty {
            parts.append(matcher.methods.joined(separator: ","))
        }
        parts.append(matcher.urlPattern.isEmpty ? "*" : matcher.urlPattern)
        if !matcher.statusCodes.isEmpty {
            parts.append("[\(matcher.statusCodes.map(String.init).joined(separator: ","))]")
        }
        return parts.joined(separator: " ")
    }

    static func makeQuickMockRule(
        from entry: MITMCaptureEntry,
        locale: Locale = .current
    ) -> NetworkRewriteRule {
        let decodedBody: String
        if let raw = entry.responseBody, !raw.isEmpty {
            let decoded = HTTPBodyDecoder.decode(raw, headers: entry.responseHeaders)
            decodedBody = String(data: decoded.data, encoding: .utf8) ?? ""
        } else {
            decodedBody = ""
        }
        var headers = entry.responseHeaders.filter {
            let lower = $0.key.lowercased()
            return lower == "content-type" || lower == "cache-control"
        }
        if headers.isEmpty {
            headers["Content-Type"] = "application/json"
        }
        let cleanPath = entry.path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? entry.path
        let pattern = "||\(entry.host)\(cleanPath)"
        return NetworkRewriteRule(
            name: MCLocalizer.format(
                "studio.network.rewrites.quickMockName",
                locale: locale,
                "\(entry.method) \(entry.host)\(cleanPath)"
            ),
            enabled: true,
            matcher: NetworkRewriteMatcher(urlPattern: pattern, methods: [entry.method], statusCodes: []),
            action: .mockResponse(
                statusCode: entry.statusCode ?? 200,
                headers: headers,
                body: decodedBody,
                bodyIsBase64: false,
                delayMs: 0
            )
        )
    }
}

private enum StudioRewriteActionKind: String, CaseIterable, Identifiable {
    case modifyHeaders
    case mockResponse
    case jsonPatchBody
    case replaceBody
    case redirect
    case mapRemote
    case delay
    case fault

    var id: String { rawValue }

    var labelKey: String { "studio.network.rewrites.kind.\(rawValue)" }

    init(action: NetworkRewriteAction) {
        switch action {
        case .mockResponse: self = .mockResponse
        case .redirect: self = .redirect
        case .mapRemote: self = .mapRemote
        case .modifyHeaders: self = .modifyHeaders
        case .replaceBody: self = .replaceBody
        case .jsonPatchBody: self = .jsonPatchBody
        case .delay: self = .delay
        case .fault: self = .fault
        }
    }
}

struct StudioEditableJSONPatchOp: Identifiable, Equatable {
    let id: UUID
    var op: JSONBodyPatchOp.Operation
    var path: String
    var valueJSON: String

    init(
        id: UUID = UUID(),
        op: JSONBodyPatchOp.Operation,
        path: String,
        valueJSON: String = ""
    ) {
        self.id = id
        self.op = op
        self.path = path
        self.valueJSON = valueJSON
    }

    init(from patchOp: JSONBodyPatchOp) {
        self.init(
            op: patchOp.op,
            path: patchOp.path,
            valueJSON: patchOp.valueJSON ?? ""
        )
    }

    func toPatchOp() -> JSONBodyPatchOp {
        JSONBodyPatchOp(op: op, path: path, valueJSON: op == .set ? valueJSON : nil)
    }

    static func removing(id: UUID, from rows: [StudioEditableJSONPatchOp]) -> [StudioEditableJSONPatchOp] {
        guard rows.count > 1 else { return rows }
        return rows.filter { $0.id != id }
    }
}

struct StudioRewriteRuleEditorSheet: View {
    let initialRule: NetworkRewriteRule
    let isNew: Bool
    let onSave: (NetworkRewriteRule) -> Void
    let onCancel: () -> Void

    @State private var name: String
    @State private var enabled: Bool
    @State private var urlPattern: String
    @State private var methodsText: String
    @State private var statusCodesText: String
    @State private var actionKind: StudioRewriteActionKind

    @State private var phase: NetworkRewritePhase = .response
    @State private var mockStatus = 200
    @State private var mockHeadersText = "Content-Type: application/json"
    @State private var mockBody = "{}"
    @State private var mockBodyIsBase64 = false
    @State private var mockDelayMs = 0

    @State private var redirectURL = ""
    @State private var redirectStatus = 302

    @State private var mapScheme = "http"
    @State private var mapHost = "127.0.0.1"
    @State private var mapPortText = "8080"
    @State private var mapPathPrefix = ""

    @State private var setHeadersText = ""
    @State private var removeHeadersText = ""

    @State private var replaceFind = ""
    @State private var replaceWith = ""
    @State private var replaceIsRegex = false

    @State private var jsonOps: [StudioEditableJSONPatchOp] = [
        StudioEditableJSONPatchOp(op: .set, path: "data.debug", valueJSON: "true")
    ]

    @State private var delayMs = 400
    @State private var faultIsDrop = true
    @State private var faultHTTPStatus = 503

    init(
        initialRule: NetworkRewriteRule,
        isNew: Bool,
        onSave: @escaping (NetworkRewriteRule) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.initialRule = initialRule
        self.isNew = isNew
        self.onSave = onSave
        self.onCancel = onCancel
        _name = State(initialValue: initialRule.name)
        _enabled = State(initialValue: initialRule.enabled)
        _urlPattern = State(initialValue: initialRule.matcher.urlPattern)
        _methodsText = State(initialValue: initialRule.matcher.methods.joined(separator: ", "))
        _statusCodesText = State(initialValue: initialRule.matcher.statusCodes.map(String.init).joined(separator: ", "))
        _actionKind = State(initialValue: StudioRewriteActionKind(action: initialRule.action))

        switch initialRule.action {
        case .mockResponse(let code, let headers, let body, let bodyIsBase64, let delay):
            _mockStatus = State(initialValue: code)
            _mockHeadersText = State(initialValue: Self.formatHeaderLines(headers))
            _mockBody = State(initialValue: body)
            _mockBodyIsBase64 = State(initialValue: bodyIsBase64)
            _mockDelayMs = State(initialValue: delay)
        case .redirect(let targetURL, let statusCode):
            _redirectURL = State(initialValue: targetURL)
            _redirectStatus = State(initialValue: statusCode)
        case .mapRemote(let scheme, let host, let port, let pathPrefix):
            _mapScheme = State(initialValue: scheme ?? "")
            _mapHost = State(initialValue: host)
            _mapPortText = State(initialValue: port.map(String.init) ?? "")
            _mapPathPrefix = State(initialValue: pathPrefix ?? "")
        case .modifyHeaders(let ph, let setMap, let removeList):
            _phase = State(initialValue: ph)
            _setHeadersText = State(initialValue: Self.formatHeaderLines(setMap))
            _removeHeadersText = State(initialValue: removeList.joined(separator: ", "))
        case .replaceBody(let ph, let find, let replace, let isRegex):
            _phase = State(initialValue: ph)
            _replaceFind = State(initialValue: find)
            _replaceWith = State(initialValue: replace)
            _replaceIsRegex = State(initialValue: isRegex)
        case .jsonPatchBody(let ph, let ops):
            _phase = State(initialValue: ph)
            if !ops.isEmpty {
                _jsonOps = State(initialValue: ops.map(StudioEditableJSONPatchOp.init(from:)))
            }
        case .delay(let ms):
            _delayMs = State(initialValue: ms)
        case .fault(let kind):
            switch kind {
            case .dropConnection:
                _faultIsDrop = State(initialValue: true)
            case .httpStatus(let code):
                _faultIsDrop = State(initialValue: false)
                _faultHTTPStatus = State(initialValue: code)
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(LocalizedStringKey(isNew ? "studio.network.rewrites.add" : "studio.network.rewrites.edit"))
                    .font(.headline)
                Spacer()
                Toggle("studio.network.rewrites.enabled", isOn: $enabled)
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }
            .padding()
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: MCSpacing.medium) {
                    labeledField("studio.network.rewrites.name") {
                        TextField("", text: $name).textFieldStyle(.roundedBorder)
                    }
                    labeledField("studio.network.rewrites.urlPattern") {
                        TextField("", text: $urlPattern, prompt: Text(verbatim: "||api.example.com/v1/"))
                            .textFieldStyle(.roundedBorder)
                            .font(MCTypography.captionMono)
                    }
                    HStack(spacing: MCSpacing.medium) {
                        labeledField("studio.traffic.method") {
                            TextField("", text: $methodsText, prompt: Text(verbatim: "GET, POST"))
                                .textFieldStyle(.roundedBorder)
                                .font(MCTypography.captionMono)
                        }
                        labeledField("studio.traffic.status") {
                            TextField("", text: $statusCodesText, prompt: Text(verbatim: "200, 404"))
                                .textFieldStyle(.roundedBorder)
                                .font(MCTypography.captionMono)
                        }
                    }

                    Divider()

                    Picker("studio.network.rewrites.action", selection: $actionKind) {
                        ForEach(StudioRewriteActionKind.allCases) { kind in
                            Text(LocalizedStringKey(kind.labelKey)).tag(kind)
                        }
                    }

                    actionFields
                }
                .padding()
            }

            Divider()
            HStack {
                Spacer()
                Button("button.Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("button.OK") {
                    onSave(buildRule())
                }
                .keyboardShortcut(.defaultAction)
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding()
        }
        .frame(minWidth: 540, idealWidth: 580, minHeight: 500, idealHeight: 560)
    }

    @ViewBuilder
    private var actionFields: some View {
        switch actionKind {
        case .modifyHeaders:
            phasePicker
            labeledField("studio.network.rewrites.setHeaders") {
                TextEditor(text: $setHeadersText)
                    .font(MCTypography.captionMono)
                    .frame(height: 80)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.25)))
            }
            labeledField("studio.network.rewrites.removeHeaders") {
                TextField("", text: $removeHeadersText, prompt: Text(verbatim: "ETag, Cache-Control"))
                    .textFieldStyle(.roundedBorder)
                    .font(MCTypography.captionMono)
            }
        case .mockResponse:
            HStack(spacing: MCSpacing.medium) {
                labeledField("studio.traffic.status") {
                    TextField("", value: $mockStatus, format: .number)
                        .textFieldStyle(.roundedBorder)
                }
                labeledField("studio.network.rewrites.delayMs") {
                    TextField("", value: $mockDelayMs, format: .number)
                        .textFieldStyle(.roundedBorder)
                }
            }
            labeledField("mitm.monitor.headers") {
                TextEditor(text: $mockHeadersText)
                    .font(MCTypography.captionMono)
                    .frame(height: 70)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.25)))
            }
            labeledField("mitm.monitor.body") {
                TextEditor(text: $mockBody)
                    .font(MCTypography.captionMono)
                    .frame(height: 120)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.25)))
            }
            Toggle("network.rewrite.bodyIsBase64", isOn: $mockBodyIsBase64)
                .toggleStyle(.switch)
                .controlSize(.small)
        case .replaceBody:
            phasePicker
            labeledField("studio.network.rewrites.find") {
                TextField("", text: $replaceFind)
                    .textFieldStyle(.roundedBorder)
                    .font(MCTypography.captionMono)
            }
            labeledField("studio.network.rewrites.replaceWith") {
                TextField("", text: $replaceWith)
                    .textFieldStyle(.roundedBorder)
                    .font(MCTypography.captionMono)
            }
            Toggle("settings.network.kind.regex", isOn: $replaceIsRegex)
        case .jsonPatchBody:
            phasePicker
            ForEach($jsonOps) { $row in
                HStack(spacing: MCSpacing.xSmall) {
                    Picker("", selection: $row.op) {
                        Text("studio.network.rewrites.jsonOp.set").tag(JSONBodyPatchOp.Operation.set)
                        Text("studio.network.rewrites.jsonOp.remove").tag(JSONBodyPatchOp.Operation.remove)
                    }
                    .labelsHidden()
                    .frame(width: 96)
                    TextField("studio.network.rewrites.jsonPath", text: $row.path)
                        .textFieldStyle(.roundedBorder)
                        .font(MCTypography.captionMono)
                    if row.op == .set {
                        TextField("studio.network.rewrites.jsonValue", text: $row.valueJSON)
                            .textFieldStyle(.roundedBorder)
                            .font(MCTypography.captionMono)
                    }
                    Button {
                        let rowID = row.id
                        jsonOps = StudioEditableJSONPatchOp.removing(id: rowID, from: jsonOps)
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                    .disabled(jsonOps.count <= 1)
                }
            }
            Button {
                jsonOps.append(StudioEditableJSONPatchOp(op: .set, path: "", valueJSON: "null"))
            } label: {
                Label("studio.network.rewrites.addPatchOp", systemImage: "plus")
            }
            .buttonStyle(.mcSecondary)
        case .redirect:
            labeledField("studio.network.rewrites.targetURL") {
                TextField("", text: $redirectURL, prompt: Text(verbatim: "https://example.com/v2"))
                    .textFieldStyle(.roundedBorder)
                    .font(MCTypography.captionMono)
            }
            labeledField("studio.traffic.status") {
                TextField("", value: $redirectStatus, format: .number)
                    .textFieldStyle(.roundedBorder)
            }
        case .mapRemote:
            HStack(spacing: MCSpacing.small) {
                labeledField("studio.network.rewrites.scheme") {
                    TextField("", text: $mapScheme, prompt: Text(verbatim: "http"))
                        .textFieldStyle(.roundedBorder)
                }
                labeledField("studio.traffic.host") {
                    TextField("", text: $mapHost, prompt: Text(verbatim: "127.0.0.1"))
                        .textFieldStyle(.roundedBorder)
                }
                labeledField("studio.network.rewrites.port") {
                    TextField("", text: $mapPortText, prompt: Text(verbatim: "8080"))
                        .textFieldStyle(.roundedBorder)
                }
            }
            labeledField("studio.network.rewrites.pathPrefix") {
                TextField("", text: $mapPathPrefix, prompt: Text(verbatim: "/staging"))
                    .textFieldStyle(.roundedBorder)
                    .font(MCTypography.captionMono)
            }
            let normalizedHost = mapHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if normalizedHost == "127.0.0.1" || normalizedHost == "localhost" || normalizedHost == "::1" {
                Text("settings.network.mitmAllowLoopbackMapRemote.help")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case .delay:
            labeledField("studio.network.rewrites.delayMs") {
                TextField("", value: $delayMs, format: .number)
                    .textFieldStyle(.roundedBorder)
            }
        case .fault:
            Toggle("studio.network.rewrites.dropConnection", isOn: $faultIsDrop)
            if !faultIsDrop {
                labeledField("studio.traffic.status") {
                    TextField("", value: $faultHTTPStatus, format: .number)
                        .textFieldStyle(.roundedBorder)
                }
            }
        }
    }

    private var phasePicker: some View {
        Picker("studio.network.rewrites.phase", selection: $phase) {
            Text("mitm.monitor.tab.request").tag(NetworkRewritePhase.request)
            Text("mitm.monitor.tab.response").tag(NetworkRewritePhase.response)
        }
        .pickerStyle(.segmented)
    }

    private func labeledField<Content: View>(
        _ titleKey: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(LocalizedStringKey(titleKey))
                .font(MCTypography.caption)
                .foregroundStyle(.secondary)
            content()
        }
    }

    private func buildRule() -> NetworkRewriteRule {
        let methods = methodsText
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() }
            .filter { !$0.isEmpty }
        let statuses = statusCodesText
            .split(separator: ",")
            .compactMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        let matcher = NetworkRewriteMatcher(
            urlPattern: urlPattern.trimmingCharacters(in: .whitespacesAndNewlines),
            methods: methods,
            statusCodes: statuses
        )
        let action: NetworkRewriteAction
        switch actionKind {
        case .mockResponse:
            action = .mockResponse(
                statusCode: max(100, min(599, mockStatus)),
                headers: Self.parseHeaderLines(mockHeadersText),
                body: mockBody,
                bodyIsBase64: mockBodyIsBase64,
                delayMs: max(0, mockDelayMs)
            )
        case .redirect:
            action = .redirect(
                targetURL: redirectURL.trimmingCharacters(in: .whitespacesAndNewlines),
                statusCode: max(300, min(399, redirectStatus))
            )
        case .mapRemote:
            let cleanScheme = mapScheme.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanPrefix = mapPathPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
            action = .mapRemote(
                targetScheme: cleanScheme.isEmpty ? nil : cleanScheme,
                targetHost: mapHost.trimmingCharacters(in: .whitespacesAndNewlines),
                targetPort: Int(mapPortText.trimmingCharacters(in: .whitespacesAndNewlines)),
                targetPathPrefix: cleanPrefix.isEmpty ? nil : cleanPrefix
            )
        case .modifyHeaders:
            let remove = removeHeadersText
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            action = .modifyHeaders(
                phase: phase,
                set: Self.parseHeaderLines(setHeadersText),
                remove: remove
            )
        case .replaceBody:
            action = .replaceBody(
                phase: phase,
                find: replaceFind,
                replace: replaceWith,
                isRegex: replaceIsRegex
            )
        case .jsonPatchBody:
            action = .jsonPatchBody(
                phase: phase,
                operations: jsonOps
                    .filter { !$0.path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                    .map { $0.toPatchOp() }
            )
        case .delay:
            action = .delay(milliseconds: max(0, delayMs))
        case .fault:
            action = .fault(kind: faultIsDrop ? .dropConnection : .httpStatus(max(400, min(599, faultHTTPStatus))))
        }
        return NetworkRewriteRule(
            id: initialRule.id,
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            enabled: enabled,
            matcher: matcher,
            action: action
        )
    }

    private static func formatHeaderLines(_ headers: [String: String]) -> String {
        headers.keys.sorted().map { "\($0): \(headers[$0] ?? "")" }.joined(separator: "\n")
    }

    private static func parseHeaderLines(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        for line in text.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let colonIdx = trimmed.firstIndex(of: ":") else { continue }
            let key = String(trimmed[..<colonIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
            let val = String(trimmed[trimmed.index(after: colonIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !key.isEmpty {
                result[key] = val
            }
        }
        return result
    }
}
