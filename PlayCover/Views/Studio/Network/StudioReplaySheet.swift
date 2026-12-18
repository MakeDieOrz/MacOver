//
//  StudioReplaySheet.swift
//  PlayCover
//
//  Edit & Resend sheet for replaying captured MITM requests with custom method, URL,
//  headers, and body overrides.
//

import PlayCoverNetwork
import SwiftUI

struct StudioReplaySheet: View {
    @Environment(MITMProxyCoordinator.self) private var mitm

    let entry: MITMCaptureEntry
    let onDone: (MITMCaptureEntry?) -> Void

    @State private var method: String
    @State private var urlString: String
    @State private var headersText: String
    @State private var bodyText: String
    @State private var isSending = false
    @State private var errorMessage: String?
    @State private var replayedEntry: MITMCaptureEntry?

    private static let methods = ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"]

    init(entry: MITMCaptureEntry, onDone: @escaping (MITMCaptureEntry?) -> Void) {
        self.entry = entry
        self.onDone = onDone
        _method = State(initialValue: entry.method)
        _urlString = State(initialValue: entry.urlString)
        let sorted = entry.requestHeaders
            .filter { $0.key.lowercased() != "content-length" && $0.key.lowercased() != "host" }
            .sorted { $0.key.localizedCaseInsensitiveCompare($1.key) == .orderedAscending }
            .map { "\($0.key): \($0.value)" }
            .joined(separator: "\n")
        _headersText = State(initialValue: sorted)
        if let raw = entry.requestBody, !raw.isEmpty {
            let decoded = HTTPBodyDecoder.decode(raw, headers: entry.requestHeaders)
            _bodyText = State(initialValue: String(data: decoded.data, encoding: .utf8) ?? "")
        } else {
            _bodyText = State(initialValue: "")
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("studio.network.replay.title").font(.headline)
                Spacer()
                if let replayedEntry {
                    MCStatusPill(
                        verbatim: StudioTrafficModel.statusLabel(replayedEntry),
                        tone: StudioTrafficModel.tone(for: replayedEntry),
                        compact: true
                    )
                    Text(verbatim: String(format: "%.0f ms", replayedEntry.durationMs))
                        .font(MCTypography.captionMono)
                        .foregroundStyle(.secondary)
                }
            }
            .padding()
            Divider()

            VStack(alignment: .leading, spacing: MCSpacing.medium) {
                HStack(spacing: MCSpacing.small) {
                    Picker("studio.traffic.method", selection: $method) {
                        ForEach(Self.methods, id: \.self) { m in
                            Text(verbatim: m).tag(m)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 110)

                    TextField("", text: $urlString)
                        .textFieldStyle(.roundedBorder)
                        .font(MCTypography.captionMono)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("mitm.monitor.headers")
                        .font(MCTypography.caption)
                        .foregroundStyle(.secondary)
                    TextEditor(text: $headersText)
                        .font(MCTypography.captionMono)
                        .frame(height: 120)
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.25)))
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("mitm.monitor.body")
                        .font(MCTypography.caption)
                        .foregroundStyle(.secondary)
                    TextEditor(text: $bodyText)
                        .font(MCTypography.captionMono)
                        .frame(height: 140)
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.25)))
                }

                if let errorMessage {
                    MCNoteRow(verbatim: errorMessage, tone: .critical)
                }
            }
            .padding()

            Divider()
            HStack {
                Button(replayedEntry != nil ? "button.Close" : "button.Cancel") {
                    onDone(replayedEntry)
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button {
                    sendReplay()
                } label: {
                    if isSending {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("studio.network.replay.send", systemImage: "paperplane.fill")
                    }
                }
                .buttonStyle(.mcProminent)
                .disabled(isSending || urlString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding()
        }
        .frame(minWidth: 560, idealWidth: 620, minHeight: 460)
    }

    private func sendReplay() {
        isSending = true
        errorMessage = nil
        let parsedHeaders = Self.parseHeaders(headersText)
        let originalByLower: [String: String] = Dictionary(
            entry.requestHeaders.map { ($0.key.lowercased(), $0.value) },
            uniquingKeysWith: { first, _ in first }
        )
        let originalKeys = Set(originalByLower.keys)
        let updatedKeys = Set(parsedHeaders.keys.map { $0.lowercased() })
        let removedKeys = entry.requestHeaders.keys.filter { key in
            let lower = key.lowercased()
            return originalKeys.contains(lower) && !updatedKeys.contains(lower)
        }
        let changedHeaders = parsedHeaders.filter { pair in
            originalByLower[pair.key.lowercased()] != pair.value
        }
        let hadInitialBody = !(entry.requestBody?.isEmpty ?? true)
        let bodyData: Data?
        if !bodyText.isEmpty {
            bodyData = Data(bodyText.utf8)
        } else if hadInitialBody {
            bodyData = Data()
        } else {
            bodyData = nil
        }
        let overrides = MITMReplayOverrides(
            method: method,
            urlString: urlString.trimmingCharacters(in: .whitespacesAndNewlines),
            setHeaders: changedHeaders,
            removeHeaders: removedKeys,
            body: bodyData
        )
        Task { @MainActor in
            do {
                let result = try await mitm.replay(entryID: entry.id, for: entry.bundleID, overrides: overrides)
                replayedEntry = result
                isSending = false
            } catch {
                isSending = false
                errorMessage = error.localizedDescription
            }
        }
    }

    private static func parseHeaders(_ text: String) -> [String: String] {
        var headers: [String: String] = [:]
        for line in text.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let colon = trimmed.firstIndex(of: ":") else { continue }
            let k = String(trimmed[..<colon]).trimmingCharacters(in: .whitespacesAndNewlines)
            let v = String(trimmed[trimmed.index(after: colon)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !k.isEmpty {
                headers[k] = v
            }
        }
        return headers
    }
}
