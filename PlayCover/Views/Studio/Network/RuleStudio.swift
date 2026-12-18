//
//  RuleStudio.swift
//  PlayCover
//
//  Network rule studio: add/allow, search, inline edit, enable/disable, reorder, import/export.
//

import AppKit
import PlayCoverCore
import SwiftUI
import UniformTypeIdentifiers

struct RuleStudio: View {
    @Environment(MITMProxyCoordinator.self) private var mitm
    @Environment(\.locale) private var locale

    @Bindable var settings: AppSettings

    @State private var newRule = ""
    @State private var query = ""
    @State private var editingIndex: Int?
    @State private var editingText = ""
    @State private var showClearConfirm = false
    @State private var showDryRun = false
    @State private var dryRunMethod = "GET"
    @State private var dryRunURL = "https://api.example.com/v1/config"

    private var bundleID: String { settings.info.bundleIdentifier }
    private var rules: [String] { settings.settings.blockedURLPatterns }

    var body: some View {
        let stats = StudioRuleListController.stats(rules)
        MCSettingCard(titleKey: "studio.network.rules.title", systemImage: "line.3.horizontal.decrease.circle") {
            MCToggleRow(
                titleKey: "settings.network.enable",
                isOn: $settings.settings.enableNetworkRules,
                requiresRestart: true
            )
            MCToggleRow(
                titleKey: "settings.network.mock200",
                isOn: $settings.settings.networkBlockMock200,
                isLocked: !settings.settings.enableNetworkRules
            )
            MCSettingRow("config.pane.network") {
                HStack(spacing: MCSpacing.xSmall) {
                    Text(verbatim: MCLocalizer.format(
                        "settings.network.stats",
                        locale: locale,
                        stats.block,
                        stats.allow,
                        stats.disabled
                    ))
                    .font(MCTypography.captionMono)
                    .foregroundStyle(.secondary)
                    if stats.mitm + stats.noMitm > 0 {
                        MCStatusPill(verbatim: "MITM \(stats.mitm)/\(stats.noMitm)", tone: .info, compact: true)
                    }
                }
            }
            VStack(alignment: .leading, spacing: 0) {
                addBar
                searchBar
                dryRunSection
            }
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(StudioRuleListController.filtered(rules, query: query), id: \.offset) { item in
                    ruleRow(index: item.offset, rule: item.element)
                }
            }
        }
        .alert("confirm.clearNetworkRules.title", isPresented: $showClearConfirm) {
            Button("button.Cancel", role: .cancel) {}
            Button("settings.network.clear", role: .destructive) {
                editingIndex = nil
                updateRules { $0.blockedURLPatterns.removeAll() }
            }
        }
        .onChange(of: bundleID) {
            editingIndex = nil
            editingText = ""
            newRule = ""
            showClearConfirm = false
        }
    }

    private var addBar: some View {
        let trimmed = newRule.trimmingCharacters(in: .whitespacesAndNewlines)
        let invalid = StudioRuleListController.isInvalidInput(newRule)
        let canAdd = !trimmed.isEmpty && !invalid
        return VStack(alignment: .leading, spacing: MCSpacing.xxSmall) {
            HStack(spacing: MCSpacing.small) {
                TextField("", text: $newRule, prompt: Text("settings.network.placeholder"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .font(MCTypography.captionMono)
                    .onSubmit { if canAdd { add(forceAllow: false) } }
                Button("settings.network.add") { add(forceAllow: false) }
                    .disabled(!canAdd)
                Button("settings.network.addAllow") { add(forceAllow: true) }
                    .disabled(!canAdd)
                Menu {
                    Button("settings.network.badge.mitm") { addWithDirective(.mitm) }
                    Button("settings.network.badge.noMitm") { addWithDirective(.noMitm) }
                } label: {
                    Text(verbatim: "MITM ▾")
                }
                .menuIndicator(.hidden)
                .fixedSize()
                .disabled(!canAdd)
            }
            .controlSize(.small)
            if invalid {
                MCNoteRow("config.network.invalidRule", tone: .critical)
            }
        }
        .padding(.vertical, MCSpacing.small)
    }

    private var dryRunSection: some View {
        DisclosureGroup(isExpanded: $showDryRun) {
            VStack(alignment: .leading, spacing: MCSpacing.small) {
                HStack(spacing: MCSpacing.xSmall) {
                    Picker("", selection: $dryRunMethod) {
                        ForEach(["GET", "POST", "PUT", "DELETE"], id: \.self) { m in
                            Text(verbatim: m).tag(m)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 78)
                    TextField("", text: $dryRunURL, prompt: Text(verbatim: "https://api.example.com/v1/test"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .font(MCTypography.captionMono)
                }
                .controlSize(.small)

                let trimmedURL = dryRunURL.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmedURL.isEmpty {
                    let result = mitm.dryRunRules(
                        method: dryRunMethod,
                        urlString: trimmedURL,
                        settings: settings.settings
                    )
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: MCSpacing.xSmall) {
                            MCStatusPill(
                                verbatim: result.mitmDecrypt ? "MITM" : "BYPASS",
                                tone: result.mitmDecrypt ? .info : .neutral,
                                compact: true
                            )
                            MCStatusPill(
                                verbatim: result.action ?? result.decision.uppercased(),
                                tone: result.decision == "block"
                                    ? .critical
                                    : (result.decision == "allow" ? .positive : .neutral),
                                compact: true
                            )
                            if let matched = result.matchedRule ?? result.mitmMatchedRule {
                                Text(verbatim: matched)
                                    .font(MCTypography.captionMono)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }
                        if !result.matchedRewriteRuleNames.isEmpty {
                            Text(verbatim: MCLocalizer.format(
                                "studio.network.rules.rewritesMatched",
                                locale: locale,
                                result.matchedRewriteRuleNames.joined(separator: ", ")
                            ))
                            .font(MCTypography.captionMono)
                            .foregroundStyle(MCTone.info.color)
                        }
                    }
                }
            }
            .padding(.top, MCSpacing.xSmall)
        } label: {
            Label("studio.network.rules.dryRun", systemImage: "play.circle")
                .font(MCTypography.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.bottom, MCSpacing.small)
    }

    private var searchBar: some View {
        HStack(spacing: MCSpacing.small) {
            HStack(spacing: MCSpacing.xSmall) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField("", text: $query, prompt: Text("settings.network.search"))
                    .labelsHidden()
                    .textFieldStyle(.plain)
            }
            .padding(.horizontal, MCSpacing.small)
            .padding(.vertical, MCSpacing.xxSmall)
            .mcSurface(.sunken, cornerRadius: MCRadius.control)
            Menu {
                Button("settings.network.paste") {
                    if let pasted = NSPasteboard.general.string(forType: .string) { addRaw(pasted) }
                }
                Button("settings.network.copyAll") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(rules.joined(separator: "\n"), forType: .string)
                }
                .disabled(rules.isEmpty)
                Divider()
                Button("settings.network.importFile", action: importFile)
                Button("settings.network.exportFile", action: exportFile)
                    .disabled(rules.isEmpty)
                Divider()
                Button("settings.network.clear", role: .destructive) { showClearConfirm = true }
                    .disabled(rules.isEmpty)
            } label: {
                Label("settings.network.actions", systemImage: "ellipsis.circle")
            }
            .menuIndicator(.hidden)
            .fixedSize()
        }
        .padding(.bottom, MCSpacing.small)
    }

    @ViewBuilder
    private func ruleRow(index: Int, rule: String) -> some View {
        let meta = NetworkRuleParser.classifyRule(rule)
        if editingIndex == index {
            HStack(spacing: MCSpacing.small) {
                TextField("", text: $editingText)
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .font(MCTypography.captionMono)
                    .onSubmit { commitEdit(index) }
                Button { commitEdit(index) } label: { Image(systemName: "checkmark.circle.fill") }
                    .buttonStyle(.borderless)
                    .disabled(StudioRuleListController.replacing(at: index, with: editingText, in: rules) == nil)
                    .accessibilityLabel(Text("button.OK"))
                Button { editingIndex = nil } label: { Image(systemName: "xmark.circle") }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(Text("button.Cancel"))
            }
            .padding(.vertical, MCSpacing.xSmall)
        } else {
            HStack(spacing: MCSpacing.small) {
                Toggle("", isOn: Binding(
                    get: { meta.isEnabled },
                    set: { enabled in
                        updateRules { data in
                            data.blockedURLPatterns = StudioRuleListController.settingEnabled(
                                enabled,
                                at: index,
                                in: data.blockedURLPatterns
                            )
                        }
                    }
                ))
                .toggleStyle(.checkbox)
                .labelsHidden()
                .accessibilityLabel(Text(verbatim: meta.body))
                MCStatusPill(
                    StudioRuleListController.badgeKey(for: meta),
                    tone: StudioRuleListController.badgeTone(for: meta),
                    compact: true
                )
                Text(LocalizedStringKey(meta.kindKey))
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                Text(verbatim: meta.body)
                    .font(MCTypography.captionMono)
                    .strikethrough(!meta.isEnabled)
                    .foregroundStyle(meta.isEnabled ? .primary : .secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(rule)
                    .onTapGesture(count: 2) { startEdit(index, rule) }
                Spacer(minLength: MCSpacing.xxSmall)
                Button { startEdit(index, rule) } label: { Image(systemName: "pencil") }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(Text(verbatim: meta.body))
                Button(role: .destructive) {
                    if editingIndex == index { editingIndex = nil }
                    updateRules { data in
                        if data.blockedURLPatterns.indices.contains(index) { data.blockedURLPatterns.remove(at: index) }
                    }
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(Text(verbatim: meta.body))
            }
            .padding(.vertical, MCSpacing.xxSmall)
            .contextMenu {
                Button("studio.network.rules.moveUp", systemImage: "arrow.up") { move(index, by: -1) }
                    .disabled(index == 0 || !query.isEmpty)
                Button("studio.network.rules.moveDown", systemImage: "arrow.down") { move(index, by: 1) }
                    .disabled(index >= rules.count - 1 || !query.isEmpty)
            }
        }
    }

    private func add(forceAllow: Bool) {
        updateRules { data in
            data.blockedURLPatterns = StudioRuleListController.adding(
                newRule,
                forceAllow: forceAllow,
                to: data.blockedURLPatterns
            )
        }
        newRule = ""
    }

    private func addWithDirective(_ directive: NetworkRuleParser.Directive) {
        updateRules { data in
            data.blockedURLPatterns = StudioRuleListController.addingWithDirective(
                newRule,
                directive: directive,
                to: data.blockedURLPatterns
            )
        }
        newRule = ""
    }

    private func addRaw(_ text: String) {
        updateRules { data in
            data.blockedURLPatterns = StudioRuleListController.adding(text, to: data.blockedURLPatterns)
        }
    }

    private func move(_ index: Int, by offset: Int) {
        updateRules { data in
            data.blockedURLPatterns = StudioRuleListController.moving(
                from: index, by: offset, in: data.blockedURLPatterns
            )
        }
    }

    private func startEdit(_ index: Int, _ rule: String) {
        editingIndex = index
        editingText = rule
    }

    private func commitEdit(_ index: Int) {
        guard let updated = StudioRuleListController.replacing(at: index, with: editingText, in: rules) else { return }
        updateRules { $0.blockedURLPatterns = updated }
        editingIndex = nil
        editingText = ""
    }

    private func updateRules(_ mutate: (inout AppSettingsData) -> Void) {
        settings.update(mutate)
        _ = settings.flush()
        let snapshot = settings.settings
        Task { @MainActor in
            await mitm.updateLiveConfiguration(for: bundleID, settings: snapshot)
        }
    }

    private func importFile() {
        let types: [UTType] = [.plainText, .text, .data]
            + ["conf", "list"].compactMap { UTType(filenameExtension: $0) }
        MCFilePanels.openSingle(MCFilePanels.OpenConfig(allowedContentTypes: types)) { url in
            Task {
                do {
                    let content = try await Task.detached(priority: .userInitiated) {
                        try String(contentsOf: url, encoding: .utf8)
                    }.value
                    addRaw(content)
                } catch {
                    PlayCoverDiagnostics.reportError(error)
                }
            }
        }
    }

    private func exportFile() {
        let bundleID = settings.info.bundleIdentifier
        let content = StudioRuleListController.exportContent(bundleID: bundleID, rules: rules)
        let config = MCFilePanels.SaveConfig(
            nameFieldStringValue: "\(bundleID)-network-rules.conf",
            allowedContentTypes: [UTType(filenameExtension: "conf") ?? .plainText, .plainText]
        )
        MCFilePanels.save(config) { url in
            Task {
                do {
                    try await Task.detached(priority: .userInitiated) {
                        try content.write(to: url, atomically: true, encoding: .utf8)
                    }.value
                } catch {
                    PlayCoverDiagnostics.reportError(error)
                }
            }
        }
    }
}

private struct StudioStageLiveTrafficSection: View {
    @Environment(MITMProxyCoordinator.self) private var mitm

    let bundleID: String

    var body: some View {
        VStack(alignment: .leading, spacing: MCSpacing.small) {
            MCSectionHeader(titleKey: "studio.network.pane.traffic", systemImage: "waveform.path")
            StudioTrafficBrowser(
                entries: mitm.entries(for: bundleID).reversed(),
                captureRevision: mitm.captureRevisions[bundleID, default: 0],
                bundleID: bundleID,
                compact: true
            )
            .frame(height: 440)
            .mcSurface(.raised, cornerRadius: MCRadius.card)
        }
    }
}

/// App Stage Network tab: live traffic, proxy/MITM, certificates and rules for one app.
struct StudioStageNetworkTab: View {
    let context: MCStageContext

    private var bundleID: String { context.app.info.bundleIdentifier }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: MCSpacing.large) {
                StudioStageLiveTrafficSection(bundleID: bundleID)
                MCMasonryLayout(minColumnWidth: 360) {
                    StudioProxySettingsCard(app: context.app, settings: context.settings)
                    StudioCertificateShelf(app: context.app, settings: context.settings)
                    RuleStudio(settings: context.settings)
                    RewriteStudio(app: context.app, settings: context.settings)
                }
                .disabled(!context.hasPlayTools.wrappedValue)
            }
            .padding(MCSpacing.xLarge)
        }
        .scrollEdgeEffectStyle(.soft, for: .top)
    }
}
