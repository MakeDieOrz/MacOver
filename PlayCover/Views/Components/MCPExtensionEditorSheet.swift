import AppKit
import PlayCoverMCP
import SwiftUI
import UniformTypeIdentifiers

@MainActor
enum MCPExtensionUIHelper {
    static func copyAuthoringPrompt(for app: PlayApp, locale: Locale) {
        let prompt = MCPExtensionGuide.authoringPrompt(
            bundleID: app.info.bundleIdentifier,
            appName: app.name,
            goal: nil
        )
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(prompt, forType: .string)
        PlayCoverDiagnostics.showToast(
            toastType: .notice,
            toastDetails: MCLocalizer.localized("mcp.ext.promptCopiedToast", locale: locale)
        )
    }

    static func importExtension(
        for bundleID: String?,
        store: MCPExtensionStore,
        onComplete: @escaping (Result<MCPAppExtensionManifest, Error>) -> Void
    ) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                do {
                    let imported = try store.importPackage(from: url, targetBundleID: bundleID)
                    onComplete(.success(imported))
                } catch {
                    onComplete(.failure(error))
                }
            }
        }
    }

    static func exportExtension(
        for bundleID: String,
        store: MCPExtensionStore,
        onComplete: @escaping (Result<URL, Error>) -> Void
    ) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "\(bundleID).macoverext.json"
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                do {
                    try store.exportPackage(for: bundleID, to: url)
                    onComplete(.success(url))
                } catch {
                    onComplete(.failure(error))
                }
            }
        }
    }
}

struct MCPExtensionEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale

    let bundleID: String
    let appName: String
    let store: MCPExtensionStore

    @State private var jsonText: String = ""
    @State private var validationIssues: [String] = []
    @State private var saveError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("mcp.ext.editor.title")
                        .font(.headline)
                    Text(verbatim: "\(appName) (\(bundleID))")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("mcp.ext.editor.format") {
                    formatAndValidate()
                }
                .controlSize(.small)
            }

            TextEditor(text: $jsonText)
                .font(.system(.callout, design: .monospaced))
                .frame(minHeight: 320)
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.secondary.opacity(0.25))
                )
                .onChange(of: jsonText) { _, _ in
                    validateCurrentText()
                }

            if let saveError {
                Text(verbatim: saveError)
                    .font(.caption)
                    .foregroundStyle(.red)
            } else if !validationIssues.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(validationIssues.prefix(4), id: \.self) { issue in
                        Text(verbatim: "• \(issue)")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
            } else {
                Text("mcp.ext.editor.valid")
                    .font(.caption)
                    .foregroundStyle(.green)
            }

            HStack {
                Spacer()
                Button("button.Cancel", role: .cancel) {
                    dismiss()
                }
                Button("mcp.ext.editor.save") {
                    saveManifest()
                }
                .buttonStyle(.borderedProminent)
                .disabled(!validationIssues.isEmpty)
            }
        }
        .padding(20)
        .frame(minWidth: 640, minHeight: 480)
        .onAppear {
            loadInitialJSON()
        }
    }

    private func loadInitialJSON() {
        let initial = store.manifest(for: bundleID) ?? MCPAppExtensionManifest(
            bundleID: bundleID,
            displayName: appName,
            commands: [
                MCPAppExtensionCommand(
                    name: "sample_command",
                    title: "Sample Command",
                    description: "Describe what this custom command does.",
                    steps: [
                        MCPExtensionStep(
                            action: .tap,
                            target: MCPExtensionTarget(text: "Continue", area: .bottom)
                        )
                    ]
                )
            ]
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(initial),
           let str = String(data: data, encoding: .utf8) {
            jsonText = str
        }
        validateCurrentText()
    }

    private func decodeDraft() -> MCPAppExtensionManifest? {
        guard let data = jsonText.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(MCPAppExtensionManifest.self, from: data)
    }

    private func validateCurrentText() {
        saveError = nil
        guard let data = jsonText.data(using: .utf8) else {
            validationIssues = ["Invalid UTF-8 text"]
            return
        }
        do {
            var manifest = try JSONDecoder().decode(MCPAppExtensionManifest.self, from: data)
            if manifest.bundleID.isEmpty {
                manifest.bundleID = bundleID
            }
            var issues = MCPExtensionValidator.validate(manifest)
            if manifest.bundleID != bundleID {
                issues.insert("bundleID must match '\(bundleID)'", at: 0)
            }
            validationIssues = issues
        } catch {
            validationIssues = ["JSON decode error: \(error.localizedDescription)"]
        }
    }

    private func formatAndValidate() {
        validateCurrentText()
        guard let manifest = decodeDraft() else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(manifest),
           let formatted = String(data: data, encoding: .utf8) {
            jsonText = formatted
        }
    }

    private func saveManifest() {
        validateCurrentText()
        guard validationIssues.isEmpty, var manifest = decodeDraft() else { return }
        if manifest.bundleID.isEmpty {
            manifest.bundleID = bundleID
        }
        do {
            try store.saveManifest(manifest)
            dismiss()
        } catch {
            saveError = error.localizedDescription
        }
    }
}
