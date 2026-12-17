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
                    MCSettingRow("settings.mcp.connectedBridges") {
                        Text(mcpCoordinator.connectedBridgeBundleIDs.joined(separator: ", "))
                            .font(MCTypography.captionMono)
                            .foregroundStyle(.blue)
                    }
                }
                if let error = mcpCoordinator.lastError, !error.isEmpty {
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
                MCPIntegrationActionButtons(
                    copiedConfig: $copiedConfig,
                    copiedSkillPrompt: $copiedSkillPrompt,
                    exportMessage: $exportMessage,
                    copyFeedbackResetTask: $copyFeedbackResetTask,
                    skillPromptResetTask: $skillPromptResetTask
                )
                .padding(.vertical, MCSpacing.xSmall)

                if let exportMessage {
                    MCNoteRow(verbatim: exportMessage, tone: .info)
                }
                MCNoteRow("settings.mcp.skillSymlinkHint", tone: .neutral)
            }

            MCSettingCard(titleKey: "mcp.ext.console.title", systemImage: "sparkles.rectangle.stack") {
                MCSettingRow("mcp.ext.settings.installedCount") {
                    Text(verbatim: "\(extensionStore.sortedManifests.count) / \(extensionStore.totalCommandCount)")
                        .font(MCTypography.captionMono)
                }
                HStack(spacing: MCSpacing.small) {
                    MCPExtensionImportButton(extMessage: $extImportMessage)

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
}

struct MCPExtensionImportButton: View {
    @Environment(MCPExtensionStore.self) private var extensionStore
    @Environment(\.locale) private var locale
    @Binding var extMessage: String?

    var body: some View {
        Button {
            MCPExtensionUIHelper.importExtension(for: nil, store: extensionStore) { result in
                switch result {
                case .success(let imported):
                    extMessage = String(
                        format: MCLocalizer.localized("mcp.ext.importedFormat", locale: locale),
                        imported.commands.count
                    )
                case .failure(let error):
                    extMessage = error.localizedDescription
                }
            }
        } label: {
            Label("mcp.ext.import", systemImage: "square.and.arrow.down")
        }
        .buttonStyle(.mcSecondary)
    }
}

struct MCPIntegrationActionButtons: View {
    @Environment(\.locale) private var locale
    @Binding var copiedConfig: Bool
    @Binding var copiedSkillPrompt: Bool
    @Binding var exportMessage: String?
    @Binding var copyFeedbackResetTask: Task<Void, Never>?
    @Binding var skillPromptResetTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: MCSpacing.small) {
            HStack(spacing: MCSpacing.small) {
                Button {
                    MCPIntegrationActions.copyMCPConfig()
                    scheduleReset(flag: $copiedConfig, task: $copyFeedbackResetTask)
                } label: {
                    Label(
                        copiedConfig ? "settings.mcp.copied" : "settings.mcp.copyConfig",
                        systemImage: copiedConfig ? "checkmark" : "doc.on.doc"
                    )
                }
                Button {
                    MCPIntegrationActions.copySkillPrompt()
                    scheduleReset(flag: $copiedSkillPrompt, task: $skillPromptResetTask)
                } label: {
                    Label(
                        copiedSkillPrompt ? "settings.mcp.skillPromptCopied" : "settings.mcp.copySkillPrompt",
                        systemImage: copiedSkillPrompt ? "checkmark" : "sparkles"
                    )
                }
            }
            HStack(spacing: MCSpacing.small) {
                Button {
                    MCPIntegrationActions.linkAgentSkill(locale: locale) { exportMessage = $0 }
                } label: {
                    Label("settings.mcp.linkSkill", systemImage: "link")
                }
                Button {
                    MCPIntegrationActions.exportAgentPlugin(locale: locale) { exportMessage = $0 }
                } label: {
                    Label("settings.mcp.exportPlugin", systemImage: "square.and.arrow.up")
                }
            }
        }
        .buttonStyle(.mcSecondary)
    }

    private func scheduleReset(flag: Binding<Bool>, task: Binding<Task<Void, Never>?>) {
        task.wrappedValue?.cancel()
        flag.wrappedValue = true
        task.wrappedValue = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            flag.wrappedValue = false
        }
    }
}

@MainActor
enum MCPIntegrationActions {
    static func cliPath() -> String {
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/macover-mcp")
        return FileManager.default.fileExists(atPath: bundled.path)
            ? bundled.path
            : "/Applications/MacOver.app/Contents/MacOS/macover-mcp"
    }

    static func skillsDirectoryURL() -> URL {
        MCPAgentSkillLinker.resolveSkillsDirectory(in: Bundle.main.bundleURL)
    }

    static func copyMCPConfig() {
        let payload: [String: Any] = ["mcpServers": ["macover": ["command": cliPath(), "args": [String]()]]]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]),
              let json = String(bytes: data, encoding: .utf8) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(json, forType: .string)
    }

    static func copySkillPrompt() {
        let prompt = MCPAgentSkillLinker.installPrompt(skillsDirectoryPath: skillsDirectoryURL().path)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(prompt, forType: .string)
    }

    static func linkAgentSkill(locale: Locale, onStatus: @escaping @MainActor (String) -> Void) {
        let skillsDir = skillsDirectoryURL()
        let skillEntry = skillsDir
            .appendingPathComponent(MCPAgentSkillLinker.defaultSkillName, isDirectory: true)
            .appendingPathComponent("SKILL.md")
        guard FileManager.default.fileExists(atPath: skillEntry.path) else {
            onStatus(MCLocalizer.localized("settings.mcp.skillsMissing", locale: locale))
            return
        }
        let config = MCFilePanels.OpenConfig(
            message: MCLocalizer.localized("settings.mcp.linkSkillPanelMessage", locale: locale),
            canChooseFiles: false,
            canChooseDirectories: true,
            canCreateDirectories: true,
            showsHiddenFiles: true
        )
        let bundleURL = Bundle.main.bundleURL
        MCFilePanels.openSingle(config) { targetDir in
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
                    let msg = String(
                        format: MCLocalizer.localized("settings.mcp.skillLinkedFormat", locale: locale),
                        linkURL.path,
                        sourcePath
                    )
                    await MainActor.run { onStatus(msg) }
                } catch {
                    await MainActor.run { onStatus(error.localizedDescription) }
                }
            }
        }
    }

    static func exportAgentPlugin(locale: Locale, onStatus: @escaping @MainActor (String) -> Void) {
        guard let sourceDir = Bundle.main.resourceURL?
            .appendingPathComponent("AgentPlugin", isDirectory: true)
            .appendingPathComponent("macover-cover-use", isDirectory: true),
              FileManager.default.fileExists(atPath: sourceDir.path) else {
            onStatus(MCLocalizer.localized("settings.mcp.exportPluginMissing", locale: locale))
            return
        }
        let executablePath = cliPath()
        let bundleURL = Bundle.main.bundleURL
        let config = MCFilePanels.SaveConfig(nameFieldStringValue: "macover-cover-use")
        MCFilePanels.save(config) { destination in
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
                    await MainActor.run { onStatus(destination.path) }
                } catch {
                    await MainActor.run { onStatus(error.localizedDescription) }
                }
            }
        }
    }
}
