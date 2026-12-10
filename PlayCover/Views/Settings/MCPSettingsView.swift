import AppKit
import PlayCoverMCP
import SwiftUI

struct MCPSettingsView: View {
    @Environment(MCPHostCoordinator.self) private var mcpCoordinator
    @Environment(MCPPreferences.self) private var mcpPreferences
    @Environment(MCPExtensionStore.self) private var extensionStore
    @Environment(\.locale) private var locale

    @State private var copiedConfig = false
    @State private var copiedSkillPrompt = false
    @State private var exportMessage: String?
    @State private var extImportMessage: String?
    @State private var copyFeedbackResetTask: Task<Void, Never>?
    @State private var skillPromptResetTask: Task<Void, Never>?

    var body: some View {
        @Bindable var prefs = mcpPreferences

        MCMasonryLayout(minColumnWidth: 340, spacing: MCSpacing.large) {
            MCSettingCard(
                titleKey: "settings.mcp.serverSection",
                subtitleKey: "settings.mcp.serverNote",
                systemImage: "server.rack",
                tone: mcpCoordinator.isRunning ? .positive : .neutral
            ) {
                MCToggleRow(
                    titleKey: "settings.mcp.enableServer",
                    isOn: Binding(
                        get: { prefs.isEnabled },
                        set: { mcpCoordinator.setEnabled($0) }
                    )
                )
                MCRowDivider()
                MCSettingRow("settings.mcp.statusLabel") {
                    if mcpCoordinator.isRunning, let port = mcpCoordinator.daemonPort {
                        Text("127.0.0.1:\(port)")
                            .font(MCTypography.captionMono)
                            .foregroundStyle(.green)
                    } else {
                        Text("settings.mcp.statusStopped")
                            .font(MCTypography.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                if !mcpCoordinator.connectedBridgeBundleIDs.isEmpty {
                    MCRowDivider()
                    MCSettingRow("settings.mcp.connectedBridges") {
                        Text(mcpCoordinator.connectedBridgeBundleIDs.joined(separator: ", "))
                            .font(MCTypography.captionMono)
                            .foregroundStyle(.blue)
                    }
                }
                if let error = mcpCoordinator.lastError, !error.isEmpty {
                    MCRowDivider()
                    MCNoteRow(verbatim: error, tone: .critical)
                }
            }

            MCSettingCard(
                titleKey: "settings.mcp.accessibilitySection",
                subtitleKey: "settings.mcp.axNote",
                systemImage: "hand.raised",
                tone: mcpCoordinator.axTrusted ? .positive : .caution
            ) {
                MCSettingRow("settings.mcp.axPermission") {
                    HStack(spacing: MCSpacing.xSmall) {
                        Text(mcpCoordinator.axTrusted ? "settings.mcp.axGranted" : "settings.mcp.axNotGranted")
                            .fontWeight(.medium)
                            .foregroundStyle(mcpCoordinator.axTrusted ? .green : .orange)

                        if !mcpCoordinator.axTrusted {
                            Button("settings.mcp.grantAX") {
                                _ = mcpCoordinator.refreshAXTrustStatus(prompt: true)
                            }
                            .buttonStyle(.mcProminent)
                        }

                        Button("settings.mcp.refresh") {
                            _ = mcpCoordinator.refreshAXTrustStatus(prompt: false)
                        }
                        .buttonStyle(.mcSecondary)
                    }
                }
                MCRowDivider()
                HStack {
                    Button("settings.mcp.openSystemSettings") {
                        if let url = URL(
                            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
                        ) {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .buttonStyle(.mcSecondary)
                    Spacer(minLength: 0)
                }
                .padding(.vertical, MCSpacing.xSmall)

                if !mcpCoordinator.axTrusted {
                    MCRowDivider()
                    MCNoteRow("settings.mcp.axResignHint", tone: .neutral)
                }
            }

            MCSettingCard(
                titleKey: "settings.mcp.securitySection",
                subtitleKey: "settings.mcp.securityNote",
                systemImage: "shield.lefthalf.filled"
            ) {
                MCToggleRow(
                    titleKey: "settings.mcp.allowSensitiveHeaders",
                    isOn: $prefs.allowSensitiveHeaders
                )
            }

            MCSettingCard(
                titleKey: "settings.mcp.integrationSection",
                subtitleKey: "mcp.ext.console.quickStepsBody",
                systemImage: "puzzlepiece.extension"
            ) {
                VStack(alignment: .leading, spacing: MCSpacing.small) {
                    HStack(spacing: MCSpacing.small) {
                        Button {
                            copyMCPConfigToPasteboard()
                        } label: {
                            Label(
                                copiedConfig ? "settings.mcp.copied" : "settings.mcp.copyConfig",
                                systemImage: copiedConfig ? "checkmark" : "doc.on.doc"
                            )
                        }
                        .buttonStyle(.mcSecondary)

                        Button {
                            copySkillPromptToPasteboard()
                        } label: {
                            Label(
                                copiedSkillPrompt ? "settings.mcp.skillPromptCopied" : "settings.mcp.copySkillPrompt",
                                systemImage: copiedSkillPrompt ? "checkmark" : "sparkles"
                            )
                        }
                        .buttonStyle(.mcSecondary)
                    }

                    HStack(spacing: MCSpacing.small) {
                        Button {
                            linkAgentSkill()
                        } label: {
                            Label("settings.mcp.linkSkill", systemImage: "link")
                        }
                        .buttonStyle(.mcSecondary)

                        Button {
                            exportAgentPlugin()
                        } label: {
                            Label("settings.mcp.exportPlugin", systemImage: "square.and.arrow.up")
                        }
                        .buttonStyle(.mcSecondary)
                    }
                }
                .padding(.vertical, MCSpacing.xSmall)

                if let exportMessage {
                    MCRowDivider()
                    MCNoteRow(verbatim: exportMessage, tone: .info)
                }
                MCRowDivider()
                MCNoteRow("settings.mcp.skillSymlinkHint", tone: .neutral)
            }

            MCSettingCard(titleKey: "mcp.ext.console.title", systemImage: "sparkles.rectangle.stack") {
                MCSettingRow("mcp.ext.settings.installedCount") {
                    Text(verbatim: "\(extensionStore.sortedManifests.count) / \(extensionStore.totalCommandCount)")
                        .font(MCTypography.captionMono)
                }
                MCRowDivider()
                HStack(spacing: MCSpacing.small) {
                    Button {
                        MCPExtensionUIHelper.importExtension(for: nil, store: extensionStore) { result in
                            switch result {
                            case .success(let imported):
                                extImportMessage = String(
                                    format: MCLocalizer.localized("mcp.ext.importedFormat", locale: locale),
                                    imported.commands.count
                                )
                            case .failure(let error):
                                extImportMessage = error.localizedDescription
                            }
                        }
                    } label: {
                        Label("mcp.ext.import", systemImage: "square.and.arrow.down")
                    }
                    .buttonStyle(.mcSecondary)

                    Button {
                        try? FileManager.default.createDirectory(
                            at: extensionStore.rootURL,
                            withIntermediateDirectories: true
                        )
                        NSWorkspace.shared.open(extensionStore.rootURL)
                    } label: {
                        Label("mcp.ext.settings.openFolder", systemImage: "folder")
                    }
                    .buttonStyle(.mcSecondary)
                }
                .padding(.top, MCSpacing.xSmall)

                if let extImportMessage {
                    MCRowDivider()
                    MCNoteRow(verbatim: extImportMessage, tone: .info)
                }
            }
        }
        .onAppear {
            _ = mcpCoordinator.refreshAXTrustStatus(prompt: false)
        }
        .onDisappear {
            copyFeedbackResetTask?.cancel()
            copyFeedbackResetTask = nil
            skillPromptResetTask?.cancel()
            skillPromptResetTask = nil
        }
    }

    private func mcpCliExecutablePath() -> String {
        let bundled = Bundle.main.bundleURL
            .appendingPathComponent("Contents/MacOS/macover-mcp")
        if FileManager.default.fileExists(atPath: bundled.path) {
            return bundled.path
        }
        return "/Applications/MacOver.app/Contents/MacOS/macover-mcp"
    }

    private func skillsDirectoryURL() -> URL {
        MCPAgentSkillLinker.resolveSkillsDirectory(in: Bundle.main.bundleURL)
    }

    private func copyMCPConfigToPasteboard() {
        let payload: [String: Any] = [
            "mcpServers": [
                "macover": [
                    "command": mcpCliExecutablePath(),
                    "args": []
                ]
            ]
        ]
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]),
           let json = String(bytes: data, encoding: .utf8) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(json, forType: .string)
            copyFeedbackResetTask?.cancel()
            copiedConfig = true
            copyFeedbackResetTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard !Task.isCancelled else { return }
                copiedConfig = false
            }
        }
    }

    private func copySkillPromptToPasteboard() {
        let prompt = MCPAgentSkillLinker.installPrompt(skillsDirectoryPath: skillsDirectoryURL().path)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(prompt, forType: .string)
        skillPromptResetTask?.cancel()
        copiedSkillPrompt = true
        skillPromptResetTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            copiedSkillPrompt = false
        }
    }

    private func linkAgentSkill() {
        let skillsDir = skillsDirectoryURL()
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
            let bundleURL = Bundle.main.bundleURL
            Task {
                do {
                    let linkURL = try await Task.detached(priority: .userInitiated) {
                        try MCPAgentSkillLinker.linkSkill(
                            from: skillsDir,
                            into: targetDir,
                            protectedBundleURL: bundleURL
                        )
                    }.value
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

    private func exportAgentPlugin() {
        guard let sourceDir = Bundle.main.resourceURL?
            .appendingPathComponent("AgentPlugin", isDirectory: true)
            .appendingPathComponent("macover-cover-use", isDirectory: true),
              FileManager.default.fileExists(atPath: sourceDir.path) else {
            exportMessage = NSLocalizedString(
                "settings.mcp.exportPluginMissing",
                value: "Built-in agent plugin directory not found in MacOver.app Resources.",
                comment: ""
            )
            return
        }

        let executablePath = mcpCliExecutablePath()
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "macover-cover-use"
        panel.begin { response in
            guard response == .OK, let destination = panel.url else { return }
            let bundleURL = Bundle.main.bundleURL
            Task {
                do {
                    try await Task.detached(priority: .userInitiated) {
                        try MCPAgentPluginExporter.export(
                            from: sourceDir,
                            to: destination,
                            executablePath: executablePath,
                            protectedBundleURL: bundleURL
                        )
                    }.value
                    exportMessage = destination.path
                } catch {
                    exportMessage = error.localizedDescription
                }
            }
        }
    }
}
