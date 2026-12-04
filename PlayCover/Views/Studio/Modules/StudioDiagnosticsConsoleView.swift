//
//  StudioDiagnosticsConsoleView.swift
//  PlayCover
//
//  Diagnostics Console: host facts matrix, cross-app `.ips` crash attribution and a
//  searchable session log console.
//

import AppKit
import PlayCoverTelemetry
import SwiftUI

enum StudioDiagnosticsPane: String, CaseIterable, Hashable {
    case crashes
    case log

    var titleKey: String { "studio.diagnostics.pane.\(rawValue)" }

    var systemImage: String {
        switch self {
        case .crashes: "exclamationmark.octagon"
        case .log: "text.alignleft"
        }
    }
}

enum StudioLogFilter: String, CaseIterable, Hashable {
    case all
    case warnings
    case errors

    var titleKey: String { "studio.diagnostics.filter.\(rawValue)" }

    /// Filters log lines by severity keyword and a case-insensitive query.
    static func lines(in text: String, filter: StudioLogFilter, query: String) -> [String] {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        return text.split(separator: "\n", omittingEmptySubsequences: true).compactMap { raw in
            let line = String(raw)
            let lower = line.lowercased()
            switch filter {
            case .all:
                break
            case .warnings:
                guard lower.contains("warn") || lower.contains("error") || lower.contains("fail") else { return nil }
            case .errors:
                guard lower.contains("error") || lower.contains("fail") || lower.contains("fatal") else { return nil }
            }
            if !trimmed.isEmpty, !line.localizedCaseInsensitiveContains(trimmed) { return nil }
            return line
        }
    }
}

struct StudioDiagnosticsConsoleView: View {
    @Environment(\.locale) private var locale

    let context: MCWorkspaceModuleContext

    @State private var pane = StudioDiagnosticsPane.crashes
    @State private var logText = ""
    @State private var query = ""
    @State private var filter = StudioLogFilter.all.rawValue
    @State private var playToolsInstalled: Bool?

    private var hostChecks: [MCStatusCheck] {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "—"
        let build = info?["CFBundleVersion"] as? String ?? "—"
        let osVersion = ProcessInfo.processInfo.operatingSystemVersionString
        let runtimeKey: String
        let runtimeTone: MCTone
        switch playToolsInstalled {
        case .none:
            runtimeKey = "studio.readiness.checking"
            runtimeTone = .neutral
        case .some(true):
            runtimeKey = "studio.readiness.runtime.installed"
            runtimeTone = .positive
        case .some(false):
            runtimeKey = "studio.readiness.runtime.missing"
            runtimeTone = .critical
        }
        let crashCount = context.dependencies.telemetryStore.recentGlobalCrashes.count
        return [
            MCStatusCheck(
                id: "version", titleKey: "studio.diagnostics.version", detail: "\(version) (\(build))",
                tone: .info, systemImage: "app.badge"
            ),
            MCStatusCheck(
                id: "os", titleKey: "studio.diagnostics.os", detail: osVersion,
                tone: .info, systemImage: "desktopcomputer"
            ),
            MCStatusCheck(
                id: "runtime", titleKey: "studio.readiness.runtime",
                detail: MCLocalizer.localized(runtimeKey, locale: locale),
                tone: runtimeTone, systemImage: "cpu"
            ),
            MCStatusCheck(
                id: "crashes", titleKey: "studio.inspector.crashes.title", detail: "\(crashCount)",
                tone: crashCount > 0 ? .caution : .positive, systemImage: "exclamationmark.octagon"
            )
        ]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: MCSpacing.medium) {
                MCStatusMatrix(checks: hostChecks, minimumColumnWidth: 210)
                Picker("studio.diagnostics.pane", selection: $pane) {
                    ForEach(StudioDiagnosticsPane.allCases, id: \.self) { item in
                        Label(LocalizedStringKey(item.titleKey), systemImage: item.systemImage).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 320)
            }
            .padding([.horizontal, .top], MCSpacing.canvas)
            .padding(.bottom, MCSpacing.small)
            switch pane {
            case .crashes:
                StudioCrashAttributionView(bundleID: nil)
            case .log:
                logConsole
            }
        }
        .background { MCCanvasBackdrop(tone: .info) }
        .task {
            refresh()
            playToolsInstalled = await Task.detached(priority: .utility) {
                (try? PlayTools.isInstalled()) ?? false
            }.value
        }
        .accessibilityIdentifier("studio.diagnostics")
    }

    private var logConsole: some View {
        let lines = StudioLogFilter.lines(in: logText, filter: StudioLogFilter(rawValue: filter) ?? .all, query: query)
        return VStack(spacing: 0) {
            MCCommandSearchBar(
                text: $query,
                promptKey: "studio.diagnostics.log.search",
                chips: StudioLogFilter.allCases.map { MCFilterChip(id: $0.rawValue, titleKey: $0.titleKey) },
                selection: $filter
            ) {
                Button { refresh() } label: { Label("studio.diagnostics.refresh", systemImage: "arrow.clockwise") }
                Button { copyLog() } label: { Label("menubar.log.copy", systemImage: "document.on.document") }
            }
            .labelStyle(.iconOnly)
            .padding(.horizontal, MCSpacing.medium)
            .padding(.vertical, MCSpacing.small)
            Divider().opacity(0.5)
            if lines.isEmpty {
                MCEmptyState(systemImage: "text.alignleft", titleKey: "studio.diagnostics.log.empty", tone: .neutral)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                            Text(verbatim: line)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(Self.tone(for: line).map(\.color) ?? Color.primary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .textSelection(.enabled)
                    .padding(MCSpacing.medium)
                }
            }
        }
        .mcSurface(.sunken, cornerRadius: MCRadius.card)
        .padding([.horizontal, .bottom], MCSpacing.canvas)
    }

    private static func tone(for line: String) -> MCTone? {
        let lower = line.lowercased()
        if lower.contains("error") || lower.contains("fatal") || lower.contains("fail") { return .critical }
        if lower.contains("warn") { return .caution }
        return nil
    }

    private func copyLog() {
        context.dependencies.log.logdata.copyToClipBoard()
        context.dependencies.toastVM.showToast(
            toastType: .notice,
            toastDetails: MCLocalizer.localized("toast.logsCopied", locale: locale)
        )
    }

    private func refresh() {
        let full = context.dependencies.log.logdata
        logText = String(full.suffix(40_000))
    }
}
