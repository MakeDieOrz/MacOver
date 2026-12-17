//
//  StudioCrashAttributionView.swift
//  PlayCover
//
//  .ips crash attribution: categorised list beside a detail pane with blamed binary,
//  termination reason and top frames.
//

import AppKit
import PlayCoverTelemetry
import SwiftUI

enum StudioCrashModel {
    static func titleKey(_ category: CrashCategory) -> String {
        "studio.crash.category.\(category.rawValue)"
    }

    static func tone(_ category: CrashCategory) -> MCTone {
        switch category {
        case .playToolsHook, .codesigning, .jetsamMemory: return .critical
        case .userPlugin, .guestApp: return .caution
        case .unknown: return .neutral
        }
    }

    static func summary(_ crash: IPSCrashSummary) -> String {
        ([
            "\(crash.processName) — \(crash.timestamp.formatted(date: .numeric, time: .standard))",
            "\(crash.exceptionType) (\(crash.signal))",
            "\(crash.terminationNamespace): \(crash.terminationReason)",
            "\(NSLocalizedString("studio.crash.blamed", comment: "")): \(crash.blamedBinary)"
        ] + crash.topFrames.prefix(8)).joined(separator: "\n")
    }
}

struct StudioCrashAttributionView: View {
    @Environment(PlayCoverDependencies.self) private var dependencies

    /// nil = all recent crashes across apps.
    var bundleID: String?

    @State private var selectedID: String?
    @State private var isRefreshing = false

    private var crashes: [IPSCrashSummary] {
        let store = dependencies.telemetryStore
        return bundleID.map { store.crashes(for: $0) } ?? store.recentGlobalCrashes
    }

    var body: some View {
        let crashes = crashes
        Group {
            if crashes.isEmpty {
                MCEmptyState(
                    systemImage: "checkmark.seal",
                    titleKey: "studio.crashes.empty.title",
                    messageKey: "studio.crashes.empty",
                    tone: .positive
                ) {
                    refreshButton
                }
            } else {
                GeometryReader { proxy in
                    let selected = crashes.first { $0.id == selectedID } ?? crashes.first
                    if proxy.size.width >= 720 {
                        HStack(alignment: .top, spacing: MCSpacing.medium) {
                            list(crashes, selected: selected).frame(width: min(320, proxy.size.width * 0.4))
                            ScrollView {
                                detail(selected)
                            }
                        }
                        .padding(MCSpacing.xLarge)
                    } else {
                        ScrollView {
                            VStack(spacing: MCSpacing.medium) {
                                list(crashes, selected: selected)
                                detail(selected)
                            }
                            .padding(MCSpacing.large)
                        }
                    }
                }
            }
        }
        .task(id: bundleID) { await refresh() }
        .accessibilityIdentifier("stage.crashes")
    }

    private func list(_ crashes: [IPSCrashSummary], selected: IPSCrashSummary?) -> some View {
        VStack(alignment: .leading, spacing: MCSpacing.small) {
            HStack {
                Text("studio.inspector.crashes.title").font(MCTypography.sectionTitle)
                Spacer()
                refreshButton
            }
            ScrollView {
                LazyVStack(spacing: MCSpacing.xxSmall) {
                    ForEach(crashes) { crash in
                        Button {
                            selectedID = crash.id
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: MCSpacing.xSmall) {
                                    MCStatusPill(
                                        StudioCrashModel.titleKey(crash.category),
                                        tone: StudioCrashModel.tone(crash.category),
                                        compact: true
                                    )
                                    Spacer(minLength: 0)
                                    Text(verbatim: crash.timestamp.formatted(date: .abbreviated, time: .shortened))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Text(verbatim: "\(crash.processName) · \(crash.exceptionType)")
                                    .font(MCTypography.captionMono)
                                    .lineLimit(1)
                            }
                            .padding(MCSpacing.small)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .mcSurface(.flat, cornerRadius: MCRadius.control, isSelected: crash.id == selected?.id)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func detail(_ crash: IPSCrashSummary?) -> some View {
        if let crash {
            MCSettingCard(
                titleKey: StudioCrashModel.titleKey(crash.category),
                subtitleKey: "studio.crash.explain.\(crash.category.rawValue)",
                systemImage: "exclamationmark.octagon",
                tone: StudioCrashModel.tone(crash.category)
            ) {
                row("studio.crash.process", crash.processName)
                row("studio.crash.exception", "\(crash.exceptionType) · \(crash.signal)")
                row("studio.crash.termination", "\(crash.terminationNamespace) · \(crash.terminationReason)")
                row("studio.crash.blamed", crash.blamedBinary)
                VStack(alignment: .leading, spacing: 0) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("studio.crash.frames")
                            .font(MCTypography.eyebrow)
                            .textCase(.uppercase)
                            .foregroundStyle(.secondary)
                        ForEach(Array(crash.topFrames.prefix(12).enumerated()), id: \.offset) { index, frame in
                            Text(verbatim: "\(index)  \(frame)")
                                .font(.system(size: 10, design: .monospaced))
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                        }
                    }
                    .padding(.vertical, MCSpacing.small)
                    HStack(spacing: MCSpacing.small) {
                        Button {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: crash.filePath)])
                        } label: {
                            Label("playapp.showInFinder", systemImage: "folder")
                        }
                        Button {
                            StudioCrashModel.summary(crash).copyToClipBoard()
                            dependencies.toastVM.showToast(
                                toastType: .notice,
                                toastDetails: NSLocalizedString("studio.crash.copied", comment: "")
                            )
                        } label: {
                            Label("studio.crash.copySummary", systemImage: "doc.on.doc")
                        }
                    }
                    .buttonStyle(.mcSecondary)
                }
            }
        }
    }

    private func row(_ titleKey: String, _ value: String) -> some View {
        MCSettingRow(titleKey) {
            Text(verbatim: value)
                .font(MCTypography.captionMono)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
    }

    private var refreshButton: some View {
        Button {
            Task { await refresh() }
        } label: {
            if isRefreshing {
                ProgressView().controlSize(.small)
            } else {
                Label("studio.diagnostics.refresh", systemImage: "arrow.clockwise")
            }
        }
        .buttonStyle(.mcSecondary)
        .disabled(isRefreshing)
    }

    private func refresh() async {
        guard !ProcessInfo.isRunningUnitTests else { return }
        isRefreshing = true
        _ = await dependencies.telemetryEngine.refreshCrashes(for: bundleID, limit: 20)
        isRefreshing = false
    }
}
