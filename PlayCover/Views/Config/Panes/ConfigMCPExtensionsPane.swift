//
//  ConfigMCPExtensionsPane.swift
//  PlayCover
//
//  Classic configuration pane for per-app custom MCP Extension commands.
//

import PlayCoverMCP
import SwiftUI

struct ConfigMCPExtensionsPane: View {
    @Environment(MCPExtensionStore.self) private var extensionStore
    @Environment(MCPHostCoordinator.self) private var mcpCoordinator
    @Environment(\.locale) private var locale

    let app: PlayApp

    @State private var showEditorSheet = false
    @State private var statusMessage: String?
    @State private var statusIsError = false
    @State private var runningCommandName: String?

    private var bundleID: String { app.info.bundleIdentifier }
    private var commands: [MCPAppExtensionCommand] {
        extensionStore.manifest(for: bundleID)?.commands ?? []
    }

    var body: some View {
        Form {
            Section("mcp.ext.guide.title") {
                Text("mcp.ext.guide.body")
                    .font(.callout)
                    .foregroundStyle(.secondary)

                HStack(spacing: 10) {
                    Button {
                        MCPExtensionUIHelper.copyAuthoringPrompt(for: app, locale: locale)
                        statusIsError = false
                        statusMessage = MCLocalizer.localized("mcp.ext.promptCopiedToast", locale: locale)
                    } label: {
                        Label("mcp.ext.copyPrompt", systemImage: "wand.and.stars")
                    }
                    .buttonStyle(.borderedProminent)

                    Button {
                        importManifest()
                    } label: {
                        Label("mcp.ext.import", systemImage: "square.and.arrow.down")
                    }

                    Button {
                        exportManifest()
                    } label: {
                        Label("mcp.ext.export", systemImage: "square.and.arrow.up")
                    }
                    .disabled(commands.isEmpty)

                    Button {
                        showEditorSheet = true
                    } label: {
                        Label("mcp.ext.editJSON", systemImage: "curlybraces")
                    }
                }

                if let statusMessage, !statusMessage.isEmpty {
                    Text(verbatim: statusMessage)
                        .font(.caption)
                        .foregroundStyle(statusIsError ? .red : .green)
                }
            }

            Section("mcp.ext.commands.title") {
                if commands.isEmpty {
                    Text("mcp.ext.commands.empty")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(commands) { cmd in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 8) {
                                Text(verbatim: cmd.title)
                                    .fontWeight(.semibold)
                                Text(verbatim: cmd.name)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button {
                                    runTest(cmd.name)
                                } label: {
                                    if runningCommandName == cmd.name {
                                        ProgressView().controlSize(.small)
                                    } else {
                                        Label("mcp.ext.testRun", systemImage: "play.fill")
                                    }
                                }
                                .controlSize(.small)
                                .disabled(!app.isRunning || runningCommandName != nil || !cmd.enabled)

                                Button(role: .destructive) {
                                    performExtensionMutation {
                                        try extensionStore.deleteCommand(name: cmd.name, bundleID: bundleID)
                                    }
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.borderless)
                            }

                            Text(verbatim: cmd.description)
                                .font(.caption)
                                .foregroundStyle(.secondary)

                            HStack(spacing: 16) {
                                Toggle(
                                    "mcp.ext.enabled",
                                    isOn: Binding(
                                        get: { cmd.enabled },
                                        set: { val in
                                            performExtensionMutation {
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
                                            performExtensionMutation {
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
                            .controlSize(.small)
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $showEditorSheet) {
            MCPExtensionEditorSheet(bundleID: bundleID, appName: app.name, store: extensionStore)
        }
    }

    private func performExtensionMutation(_ operation: () throws -> Void) {
        do {
            try operation()
        } catch {
            statusIsError = true
            statusMessage = error.localizedDescription
            PlayCoverDiagnostics.reportError(error)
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
}
