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
    @State private var testRunCommand: MCPAppExtensionCommand?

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
        .sheet(item: $testRunCommand) { command in
            MCPExtensionTestRunSheet(command: command) { args in
                testRunCommand = nil
                runTest(command.name, args: args)
            } onCancel: {
                testRunCommand = nil
            }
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
                                if let params = cmd.params, !params.isEmpty {
                                    testRunCommand = cmd
                                } else {
                                    runTest(cmd.name, args: [:])
                                }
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

    private func runTest(_ commandName: String, args: [String: MCPJSONValue]) {
        runningCommandName = commandName
        Task {
            let result = await mcpCoordinator.runExtensionCommandFromUI(
                bundleID: bundleID,
                commandName: commandName,
                args: args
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

private struct MCPExtensionTestRunSheet: View {
    let command: MCPAppExtensionCommand
    let onRun: ([String: MCPJSONValue]) -> Void
    let onCancel: () -> Void

    @State private var stringValues: [String: String]
    @State private var boolValues: [String: Bool]

    init(
        command: MCPAppExtensionCommand,
        onRun: @escaping ([String: MCPJSONValue]) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.command = command
        self.onRun = onRun
        self.onCancel = onCancel
        var initialStrings: [String: String] = [:]
        var initialBools: [String: Bool] = [:]
        for param in command.params ?? [] {
            switch param.type {
            case .boolean:
                if case .bool(let flag)? = param.defaultValue {
                    initialBools[param.name] = flag
                } else {
                    initialBools[param.name] = false
                }
            case .number:
                switch param.defaultValue {
                case .int(let intVal):
                    initialStrings[param.name] = String(intVal)
                case .double(let dblVal):
                    initialStrings[param.name] = String(dblVal)
                default:
                    initialStrings[param.name] = ""
                }
            case .string:
                if case .string(let text)? = param.defaultValue {
                    initialStrings[param.name] = text
                } else {
                    initialStrings[param.name] = ""
                }
            }
        }
        _stringValues = State(initialValue: initialStrings)
        _boolValues = State(initialValue: initialBools)
    }

    private var canSubmit: Bool {
        for param in command.params ?? [] where param.required == true {
            if param.type == .boolean {
                continue
            }
            let raw = (stringValues[param.name] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if raw.isEmpty {
                return false
            }
            if param.type == .number, Double(raw) == nil {
                return false
            }
        }
        return true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MCSpacing.medium) {
            Text("mcp.ext.testRun.title")
                .font(.headline)
            Text(verbatim: "\(command.title) (\(command.name))")
                .font(.callout)
                .foregroundStyle(.secondary)

            ForEach(command.params ?? []) { param in
                VStack(alignment: .leading, spacing: 4) {
                    if param.type == .boolean {
                        Toggle(
                            isOn: Binding(
                                get: { boolValues[param.name] ?? false },
                                set: { boolValues[param.name] = $0 }
                            )
                        ) {
                            Text(verbatim: param.name)
                        }
                    } else {
                        Text(verbatim: param.required == true ? "\(param.name) *" : param.name)
                            .font(.caption.weight(.medium))
                        TextField(
                            "",
                            text: Binding(
                                get: { stringValues[param.name] ?? "" },
                                set: { stringValues[param.name] = $0 }
                            )
                        )
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                    }
                    if let desc = param.description, !desc.isEmpty {
                        Text(verbatim: desc)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            HStack {
                Button("button.Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("mcp.ext.testRun.run") {
                    var encoded: [String: MCPJSONValue] = [:]
                    for param in command.params ?? [] {
                        switch param.type {
                        case .boolean:
                            encoded[param.name] = .bool(boolValues[param.name] ?? false)
                        case .number:
                            let raw = (stringValues[param.name] ?? "")
                                .trimmingCharacters(in: .whitespacesAndNewlines)
                            if let intVal = Int(raw) {
                                encoded[param.name] = .int(intVal)
                            } else if let num = Double(raw) {
                                encoded[param.name] = .double(num)
                            }
                        case .string:
                            let raw = stringValues[param.name] ?? ""
                            if !raw.isEmpty || param.required == true {
                                encoded[param.name] = .string(raw)
                            }
                        }
                    }
                    onRun(encoded)
                }
                .buttonStyle(.mcProminent)
                .disabled(!canSubmit)
            }
        }
        .padding()
        .frame(minWidth: 420)
    }
}
