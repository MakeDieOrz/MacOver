//
//  StudioMCPExtensionsCards.swift
//  PlayCover
//
//  Per-app custom MCP Extension commands, AI prompt copying, import/export, and test runs.
//

import PlayCoverMCP
import SwiftUI

struct StudioMCPExtensionsCards: View {
    @Environment(MCPExtensionStore.self) private var extensionStore
    @Environment(MCPHostCoordinator.self) private var mcpCoordinator
    @Environment(\.locale) private var locale

    let app: PlayApp

    @State private var showEditorSheet = false
    @State private var statusMessage: String?
    @State private var statusIsError = false
    @State private var runningCommandName: String?

    private var bundleID: String { app.info.bundleIdentifier }
    private var manifest: MCPAppExtensionManifest? { extensionStore.manifest(for: bundleID) }
    private var commands: [MCPAppExtensionCommand] { manifest?.commands ?? [] }

    var body: some View {
        MCMasonryLayout(minColumnWidth: 340) {
            guideAndActionsCard
            commandsCard
        }
        .sheet(isPresented: $showEditorSheet) {
            MCPExtensionEditorSheet(bundleID: bundleID, appName: app.name, store: extensionStore)
        }
    }

    private var guideAndActionsCard: some View {
        MCSettingCard(
            titleKey: "mcp.ext.guide.title",
            subtitleKey: "mcp.ext.guide.subtitle",
            systemImage: "sparkles.rectangle.stack",
            tone: commands.isEmpty ? .neutral : .info
        ) {
            VStack(alignment: .leading, spacing: 0) {
                MCNoteRow("mcp.ext.guide.body")

                HStack(spacing: MCSpacing.small) {
                    Button {
                        MCPExtensionUIHelper.copyAuthoringPrompt(for: app, locale: locale)
                        statusIsError = false
                        statusMessage = MCLocalizer.localized("mcp.ext.promptCopiedToast", locale: locale)
                    } label: {
                        Label("mcp.ext.copyPrompt", systemImage: "wand.and.stars")
                    }
                    .buttonStyle(.mcProminent)

                    Button {
                        importManifest()
                    } label: {
                        Label("mcp.ext.import", systemImage: "square.and.arrow.down")
                    }
                    .buttonStyle(.mcSecondary)

                    Button {
                        exportManifest()
                    } label: {
                        Label("mcp.ext.export", systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(.mcSecondary)
                    .disabled(commands.isEmpty)

                    Button {
                        showEditorSheet = true
                    } label: {
                        Label("mcp.ext.editJSON", systemImage: "curlybraces")
                    }
                    .buttonStyle(.mcSecondary)
                }
                .padding(.top, MCSpacing.small)
            }

            if let statusMessage, !statusMessage.isEmpty {
                MCNoteRow(verbatim: statusMessage, tone: statusIsError ? .critical : .positive)
            }
        }
    }

    private var commandsCard: some View {
        MCSettingCard(
            titleKey: "mcp.ext.commands.title",
            systemImage: "terminal"
        ) {
            if commands.isEmpty {
                MCNoteRow("mcp.ext.commands.empty")
            } else {
                ForEach(commands) { cmd in
                    VStack(alignment: .leading, spacing: MCSpacing.xSmall) {
                        HStack(spacing: MCSpacing.small) {
                            Text(verbatim: cmd.title)
                                .font(.callout.weight(.semibold))
                            MCStatusPill(verbatim: cmd.name, tone: cmd.enabled ? .info : .neutral, compact: true)
                            Spacer(minLength: 0)
                            Button {
                                runTest(cmd.name)
                            } label: {
                                if runningCommandName == cmd.name {
                                    ProgressView().controlSize(.mini)
                                } else {
                                    Label("mcp.ext.testRun", systemImage: "play.fill")
                                }
                            }
                            .buttonStyle(.mcSecondary)
                            .controlSize(.small)
                            .disabled(!app.isRunning || runningCommandName != nil || !cmd.enabled)

                            Button(role: .destructive) {
                                deleteCommand(cmd.name)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel(Text(verbatim: cmd.title))
                        }

                        Text(verbatim: cmd.description)
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        HStack(spacing: MCSpacing.large) {
                            Toggle(
                                "mcp.ext.enabled",
                                isOn: Binding(
                                    get: { cmd.enabled },
                                    set: { val in
                                        performMutation {
                                            try extensionStore.setCommandEnabled(
                                                val,
                                                name: cmd.name,
                                                bundleID: bundleID
                                            )
                                        }
                                    }
                                )
                            )
                            Toggle(
                                "mcp.ext.requireConfirm",
                                isOn: Binding(
                                    get: { cmd.requiresConfirmation },
                                    set: { val in
                                        performMutation {
                                            try extensionStore.setCommandRequiresConfirmation(
                                                val,
                                                name: cmd.name,
                                                bundleID: bundleID
                                            )
                                        }
                                    }
                                )
                            )
                        }
                        .toggleStyle(.switch)
                        .controlSize(.small)
                    }
                    .padding(.vertical, MCSpacing.xSmall)
                }
            }
        }
    }

    private func importManifest() {
        MCPExtensionUIHelper.importExtension(for: bundleID, store: extensionStore) { result in
            switch result {
            case .success(let imported):
                statusIsError = false
                statusMessage = String(
                    format: MCLocalizer.localized("mcp.ext.importedFormat", locale: locale),
                    imported.commands.count
                )
            case .failure(let error):
                statusIsError = true
                statusMessage = error.localizedDescription
            }
        }
    }

    private func exportManifest() {
        MCPExtensionUIHelper.exportExtension(for: bundleID, store: extensionStore) { result in
            switch result {
            case .success(let url):
                statusIsError = false
                statusMessage = url.lastPathComponent
            case .failure(let error):
                statusIsError = true
                statusMessage = error.localizedDescription
            }
        }
    }

    private func runTest(_ commandName: String) {
        runningCommandName = commandName
        Task {
            let result = await mcpCoordinator.runExtensionCommandFromUI(
                bundleID: bundleID,
                commandName: commandName
            )
            runningCommandName = nil
            statusIsError = (result.isError == true)
            if case .text(let msg) = result.content.first {
                statusMessage = msg
            }
        }
    }

    private func deleteCommand(_ commandName: String) {
        performMutation {
            try extensionStore.deleteCommand(name: commandName, bundleID: bundleID)
        }
    }

    private func performMutation(_ operation: () throws -> Void) {
        do {
            try operation()
        } catch {
            statusIsError = true
            statusMessage = error.localizedDescription
            PlayCoverDiagnostics.reportError(error)
        }
    }
}
