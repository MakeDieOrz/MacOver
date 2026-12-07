//
//  StudioMCPConsoleView.swift
//  PlayCover
//
//  MCP Server console: server state, bridge sessions, permissions, security, client
//  integration and a live (read-only) tool-call activity stream.
//

import AppKit
import PlayCoverMCP
import SwiftUI

struct StudioMCPConsoleView: View {
    @Environment(MCPHostCoordinator.self) private var coordinator
    @Environment(MCPPreferences.self) private var preferences
    @Environment(MCPExtensionStore.self) private var extensionStore
    @Environment(AppsVM.self) private var appsVM
    @Environment(\.locale) private var locale

    let context: MCWorkspaceModuleContext

    @State private var copied = false
    @State private var copiedSkillPrompt = false
    @State private var exportMessage: String?
    @State private var extStatusMessage: String?
    @State private var activityToolFilter = "all"
    @State private var skillPromptResetTask: Task<Void, Never>?

    var body: some View {
        ScrollView {
            MCMasonryLayout(minColumnWidth: 360) {
                serverCard
                sessionsCard
                extensionsCard
                activityCard
                permissionCard
                securityCard
                integrationCard
            }
            .padding(MCSpacing.canvas)
        }
        .scrollEdgeEffectStyle(.soft, for: .top)
        .background { MCCanvasBackdrop(tone: coordinator.isRunning ? .info : .neutral) }
        .onAppear { coordinator.refreshAXTrustStatus(prompt: false) }
        .onDisappear {
            skillPromptResetTask?.cancel()
            skillPromptResetTask = nil
        }
        .accessibilityIdentifier("studio.mcp")
    }

    private var serverCard: some View {
        MCSettingCard(
            titleKey: "settings.mcp.serverSection",
            subtitleKey: "settings.mcp.serverNote",
            systemImage: "server.rack",
            tone: coordinator.isRunning ? .positive : .neutral
        ) {
            MCToggleRow(
                titleKey: "settings.mcp.enableServer",
                isOn: Binding(get: { preferences.isEnabled }, set: { coordinator.setEnabled($0) })
            )
            MCRowDivider()
            MCSettingRow("settings.mcp.statusLabel") {
                if coordinator.isRunning, let port = coordinator.daemonPort {
                    HStack(spacing: MCSpacing.xSmall) {
                        MCStatusPill(
                            verbatim: "127.0.0.1:\(port)",
                            tone: .positive,
                            systemImage: "dot.radiowaves.left.and.right"
                        )
                        Button {
                            "127.0.0.1:\(port)".copyToClipBoard()
                        } label: {
                            Image(systemName: "doc.on.doc")
                        }
                        .buttonStyle(.borderless)
                        .help("action.copy")
                        .accessibilityLabel(Text("action.copy"))
                    }
                } else {
                    MCStatusPill("settings.mcp.statusStopped", tone: .neutral)
                }
            }
            if let bridgePort = coordinator.bridgePort {
                MCRowDivider()
                MCSettingRow("studio.mcp.bridgePort") {
                    Text(verbatim: ":\(bridgePort)").font(MCTypography.tabularStrong)
                }
            }
            if let error = coordinator.lastError, !error.isEmpty {
                MCNoteRow(verbatim: error, tone: .critical)
            }
        }
    }

    private var sessionsCard: some View {
        MCSettingCard(titleKey: "settings.mcp.connectedBridges", systemImage: "point.3.connected.trianglepath.dotted") {
            if coordinator.connectedBridgeBundleIDs.isEmpty {
                MCNoteRow("studio.mcp.noSessions")
            } else {
                ForEach(coordinator.connectedBridgeBundleIDs, id: \.self) { bundleID in
                    let app = appsVM.apps.first { $0.info.bundleIdentifier == bundleID }
                    HStack(spacing: MCSpacing.small) {
                        if let app {
                            AppIconView(app: app, size: 22, cornerRadius: 5)
                        }
                        VStack(alignment: .leading, spacing: 1) {
                            Text(verbatim: app?.name ?? bundleID).font(.callout.weight(.medium))
                            Text(verbatim: bundleID).font(MCTypography.captionMono).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        if let app {
                            Button("studio.drawer.openStage") { context.openWorkbench(app, StudioStageTabID.run) }
                                .buttonStyle(.mcSecondary)
                        }
                    }
                    .padding(.vertical, MCSpacing.xSmall)
                }
            }
        }
    }

    private var activityCard: some View {
        let toolNames = Array(Set(coordinator.recentToolCalls.map(\.tool))).sorted()
        let filteredCalls = coordinator.recentToolCalls.filter {
            activityToolFilter == "all" || $0.tool == activityToolFilter
        }
        return MCSettingCard(
            titleKey: "studio.mcp.activity",
            subtitleKey: "studio.mcp.activity.subtitle",
            systemImage: "list.bullet.clipboard"
        ) {
            HStack(spacing: MCSpacing.small) {
                Picker("", selection: $activityToolFilter) {
                    Text("mitm.monitor.filter.all").tag("all")
                    ForEach(toolNames, id: \.self) { name in
                        Text(verbatim: name).tag(name)
                    }
                }
                .labelsHidden()
                .fixedSize()
                Spacer(minLength: 0)
                Button("mitm.monitor.clear", role: .destructive) {
                    coordinator.clearRecentToolCalls()
                    activityToolFilter = "all"
                }
                .buttonStyle(.mcSecondary)
                .disabled(coordinator.recentToolCalls.isEmpty)
            }
            .controlSize(.small)
            .padding(.bottom, MCSpacing.small)

            if filteredCalls.isEmpty {
                MCNoteRow("studio.mcp.noActivity")
            } else {
                ForEach(filteredCalls.reversed()) { call in
                    HStack(spacing: MCSpacing.small) {
                        Image(systemName: call.isError ? "xmark.octagon.fill" : "checkmark.circle.fill")
                            .foregroundStyle(call.isError ? MCTone.critical.color : MCTone.positive.color)
                            .accessibilityHidden(true)
                        Text(verbatim: call.tool).font(MCTypography.tabularStrong)
                        if let operation = call.operation, !operation.isEmpty {
                            MCStatusPill(verbatim: operation, tone: .info, compact: true)
                        }
                        if let bundleID = call.bundleID {
                            Text(verbatim: bundleID)
                                .font(MCTypography.captionMono)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                        Text(verbatim: String(format: "%.0f ms", call.durationMs))
                            .font(MCTypography.captionMono)
                            .foregroundStyle(.secondary)
                        Text(verbatim: call.startedAt.formatted(date: .omitted, time: .standard))
                            .font(MCTypography.captionMono)
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.vertical, 2)
                }
            }
        }
    }

    private var permissionCard: some View {
        MCSettingCard(
            titleKey: "settings.mcp.accessibilitySection",
            subtitleKey: "settings.mcp.axNote",
            systemImage: "accessibility",
            tone: coordinator.axTrusted ? .positive : .caution
        ) {
            MCSettingRow("settings.mcp.axPermission") {
                MCStatusPill(
                    coordinator.axTrusted ? "settings.mcp.axGranted" : "settings.mcp.axNotGranted",
                    tone: coordinator.axTrusted ? .positive : .caution
                )
            }
            MCRowDivider()
            HStack(spacing: MCSpacing.small) {
                if !coordinator.axTrusted {
                    Button("settings.mcp.grantAX") { coordinator.refreshAXTrustStatus(prompt: true) }
                        .buttonStyle(.mcProminent)
                }
                Button("settings.mcp.refresh") { coordinator.refreshAXTrustStatus(prompt: false) }
                    .buttonStyle(.mcSecondary)
                Button("settings.mcp.openSystemSettings") {
                    let privacyURL = "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
                    if let url = URL(string: privacyURL) {
                        NSWorkspace.shared.open(url)
                    }
                }
                .buttonStyle(.mcSecondary)
            }
            .padding(.top, MCSpacing.small)
            if !coordinator.axTrusted {
                MCRowDivider()
                MCNoteRow("settings.mcp.axResignHint")
            }
        }
    }

    private var securityCard: some View {
        @Bindable var preferences = preferences
        return MCSettingCard(
            titleKey: "settings.mcp.securitySection",
            subtitleKey: "settings.mcp.securityNote",
            systemImage: "lock.shield",
            tone: preferences.allowSensitiveHeaders ? .caution : .positive
        ) {
            MCToggleRow(titleKey: "settings.mcp.allowSensitiveHeaders", isOn: $preferences.allowSensitiveHeaders)
        }
    }

    private var integrationCard: some View {
        MCSettingCard(
            titleKey: "settings.mcp.integrationSection",
            subtitleKey: "mcp.ext.console.quickStepsSubtitle",
            systemImage: "puzzlepiece.extension"
        ) {
            MCNoteRow("mcp.ext.console.quickStepsBody")
            MCNoteRow("settings.mcp.skillSymlinkHint")
            MCRowDivider()
            VStack(alignment: .leading, spacing: MCSpacing.small) {
                HStack(spacing: MCSpacing.small) {
                    Button(action: copyConfig) {
                        Label(
                            copied ? "settings.mcp.copied" : "settings.mcp.copyConfig",
                            systemImage: copied ? "checkmark" : "doc.on.doc"
                        )
                    }
                    Button(action: copySkillPrompt) {
                        Label(
                            copiedSkillPrompt ? "settings.mcp.skillPromptCopied" : "settings.mcp.copySkillPrompt",
                            systemImage: copiedSkillPrompt ? "checkmark" : "sparkles"
                        )
                    }
                }
                HStack(spacing: MCSpacing.small) {
                    Button(action: linkSkill) {
                        Label("settings.mcp.linkSkill", systemImage: "link")
                    }
                    Button(action: exportPlugin) {
                        Label("settings.mcp.exportPlugin", systemImage: "square.and.arrow.up")
                    }
                }
            }
            .buttonStyle(.mcSecondary)
            if let exportMessage {
                MCNoteRow(verbatim: exportMessage)
            }
        }
    }

    private var extensionsCard: some View {
        let manifests = extensionStore.sortedManifests
        return MCSettingCard(
            titleKey: "mcp.ext.console.title",
            subtitleKey: "mcp.ext.console.subtitle",
            systemImage: "sparkles.rectangle.stack"
        ) {
            if manifests.isEmpty {
                MCNoteRow("mcp.ext.console.empty")
            } else {
                ForEach(manifests, id: \.bundleID) { manifest in
                    let app = appsVM.apps.first { $0.info.bundleIdentifier == manifest.bundleID }
                    HStack(spacing: MCSpacing.small) {
                        if let app {
                            AppIconView(app: app, size: 22, cornerRadius: 5)
                        }
                        VStack(alignment: .leading, spacing: 1) {
                            Text(verbatim: app?.name ?? manifest.displayName ?? manifest.bundleID)
                                .font(.callout.weight(.medium))
                            Text(verbatim: manifest.bundleID)
                                .font(MCTypography.captionMono)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        MCStatusPill(
                            verbatim: "\(manifest.commands.count)",
                            tone: .info,
                            compact: true
                        )
                        if let app {
                            Button("mcp.ext.console.manage") {
                                context.openWorkbench(app, StudioConfigureSection.mcpExtensions.rawValue)
                            }
                            .buttonStyle(.mcSecondary)
                            .controlSize(.small)
                        }
                    }
                    .padding(.vertical, MCSpacing.xSmall)
                }
            }
            MCRowDivider()
            HStack(spacing: MCSpacing.small) {
                Button {
                    MCPExtensionUIHelper.importExtension(for: nil, store: extensionStore) { result in
                        switch result {
                        case .success(let imported):
                            extStatusMessage = String(
                                format: MCLocalizer.localized("mcp.ext.importedFormat", locale: locale),
                                imported.commands.count
                            )
                        case .failure(let error):
                            extStatusMessage = error.localizedDescription
                        }
                    }
                } label: {
                    Label("mcp.ext.import", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.mcSecondary)
                Spacer(minLength: 0)
            }
            if let extStatusMessage {
                MCNoteRow(verbatim: extStatusMessage)
            }
        }
    }

    private static func cliPath() -> String {
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/macover-mcp")
        return FileManager.default.fileExists(atPath: bundled.path)
            ? bundled.path
            : "/Applications/MacOver.app/Contents/MacOS/macover-mcp"
    }

    private static func skillsDirectoryURL() -> URL {
        MCPAgentSkillLinker.resolveSkillsDirectory(in: Bundle.main.bundleURL)
    }

    private func copyConfig() {
        let payload: [String: Any] = ["mcpServers": ["macover": ["command": Self.cliPath(), "args": [String]()]]]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]),
              let json = String(data: data, encoding: .utf8) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(json, forType: .string)
        copied = true
        Task {
            try? await Task.sleep(for: .seconds(2))
            copied = false
        }
    }

    private func copySkillPrompt() {
        let prompt = MCPAgentSkillLinker.installPrompt(skillsDirectoryPath: Self.skillsDirectoryURL().path)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(prompt, forType: .string)
        skillPromptResetTask?.cancel()
        copiedSkillPrompt = true
        skillPromptResetTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            copiedSkillPrompt = false
        }
    }

    private func linkSkill() {
        let skillsDir = Self.skillsDirectoryURL()
        let skillEntry = skillsDir
            .appendingPathComponent(MCPAgentSkillLinker.defaultSkillName, isDirectory: true)
            .appendingPathComponent("SKILL.md")
        guard FileManager.default.fileExists(atPath: skillEntry.path) else {
            exportMessage = MCLocalizer.localized("settings.mcp.skillsMissing", locale: locale)
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.showsHiddenFiles = true
        panel.message = MCLocalizer.localized("settings.mcp.linkSkillPanelMessage", locale: locale)
        panel.begin { response in
            guard response == .OK, let targetDir = panel.url else { return }
            Task { @MainActor in
                do {
                    let linkURL = try MCPAgentSkillLinker.linkSkill(
                        from: skillsDir,
                        into: targetDir,
                        protectedBundleURL: Bundle.main.bundleURL
                    )
                    let sourcePath = skillsDir
                        .appendingPathComponent(MCPAgentSkillLinker.defaultSkillName, isDirectory: true)
                        .standardizedFileURL
                        .path
                    exportMessage = String(
                        format: MCLocalizer.localized("settings.mcp.skillLinkedFormat", locale: locale),
                        linkURL.path,
                        sourcePath
                    )
                } catch {
                    exportMessage = error.localizedDescription
                }
            }
        }
    }

    private func exportPlugin() {
        guard let source = Bundle.main.resourceURL?
            .appendingPathComponent("AgentPlugin", isDirectory: true)
            .appendingPathComponent("macover-cover-use", isDirectory: true),
              FileManager.default.fileExists(atPath: source.path) else {
            exportMessage = MCLocalizer.localized("settings.mcp.exportPluginMissing", locale: locale)
            return
        }
        let executable = Self.cliPath()
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "macover-cover-use"
        panel.begin { response in
            guard response == .OK, let destination = panel.url else { return }
            Task { @MainActor in
                do {
                    try MCPAgentPluginExporter.export(
                        from: source,
                        to: destination,
                        executablePath: executable,
                        protectedBundleURL: Bundle.main.bundleURL
                    )
                    exportMessage = destination.path
                } catch {
                    exportMessage = error.localizedDescription
                }
            }
        }
    }
}
