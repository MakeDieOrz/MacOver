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
    @State private var pendingDeleteOrphanBundleID: String?
    @State private var activityToolFilter = "all"
    @State private var copyFeedbackResetTask: Task<Void, Never>?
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
            copyFeedbackResetTask?.cancel()
            copyFeedbackResetTask = nil
            skillPromptResetTask?.cancel()
            skillPromptResetTask = nil
        }
        .alert(
            "mcp.ext.console.deleteOrphan",
            isPresented: Binding(
                get: { pendingDeleteOrphanBundleID != nil },
                set: { if !$0 { pendingDeleteOrphanBundleID = nil } }
            )
        ) {
            Button("button.Cancel", role: .cancel) {
                pendingDeleteOrphanBundleID = nil
            }
            Button("containers.action.remove", role: .destructive) {
                if let bundleID = pendingDeleteOrphanBundleID {
                    pendingDeleteOrphanBundleID = nil
                    do {
                        try extensionStore.deleteManifest(for: bundleID)
                    } catch {
                        extStatusMessage = error.localizedDescription
                    }
                }
            }
        } message: {
            Text(
                String(
                    format: MCLocalizer.localized("mcp.ext.console.deleteOrphan.message", locale: locale),
                    pendingDeleteOrphanBundleID ?? ""
                )
            )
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
                VStack(alignment: .leading, spacing: 0) {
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
            VStack(alignment: .leading, spacing: 0) {
                MCNoteRow("mcp.ext.console.quickStepsBody")
                MCNoteRow("settings.mcp.skillSymlinkHint")
            }
            VStack(alignment: .leading, spacing: MCSpacing.small) {
                MCPIntegrationActionButtons(
                    copiedConfig: $copied,
                    copiedSkillPrompt: $copiedSkillPrompt,
                    exportMessage: $exportMessage,
                    copyFeedbackResetTask: $copyFeedbackResetTask,
                    skillPromptResetTask: $skillPromptResetTask
                )
                if let exportMessage {
                    MCNoteRow(verbatim: exportMessage)
                }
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
                VStack(alignment: .leading, spacing: 0) {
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
                            } else {
                                Button(role: .destructive) {
                                    pendingDeleteOrphanBundleID = manifest.bundleID
                                } label: {
                                    Label("mcp.ext.console.deleteOrphan", systemImage: "trash")
                                }
                                .buttonStyle(.mcSecondary)
                                .controlSize(.small)
                            }
                        }
                        .padding(.vertical, MCSpacing.xSmall)
                    }
                }
            }
            HStack(spacing: MCSpacing.small) {
                MCPExtensionImportButton(extMessage: $extStatusMessage)
                Spacer(minLength: 0)
            }
            if let extStatusMessage {
                MCNoteRow(verbatim: extStatusMessage)
            }
        }
    }
}
