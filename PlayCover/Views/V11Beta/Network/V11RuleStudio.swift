//
//  V11RuleStudio.swift
//  PlayCover
//
//  Network rule studio: add/allow, search, inline edit, enable/disable, reorder, import/export.
//

import AppKit
import PlayCoverCore
import SwiftUI
import UniformTypeIdentifiers

struct V11RuleStudio: View {
    @Environment(\.locale) private var locale

    @Bindable var settings: AppSettings

    @State private var newRule = ""
    @State private var query = ""
    @State private var editingIndex: Int?
    @State private var editingText = ""
    @State private var showClearConfirm = false

    private var rules: [String] { settings.settings.blockedURLPatterns }

    var body: some View {
        let stats = V11RuleListController.stats(rules)
        MCSettingCard(titleKey: "v11.network.rules.title", systemImage: "line.3.horizontal.decrease.circle") {
            MCToggleRow(
                titleKey: "settings.network.enable",
                isOn: $settings.settings.enableNetworkRules,
                requiresRestart: true
            )
            MCRowDivider()
            MCToggleRow(
                titleKey: "settings.network.mock200",
                isOn: $settings.settings.networkBlockMock200,
                isLocked: !settings.settings.enableNetworkRules
            )
            MCRowDivider()
            MCSettingRow("config.pane.network") {
                Text(verbatim: MCLocalizer.format(
                    "settings.network.stats",
                    locale: locale,
                    stats.block,
                    stats.allow,
                    stats.disabled
                ))
                    .font(MCTypography.captionMono)
                    .foregroundStyle(.secondary)
            }
            MCRowDivider()
            addBar
            searchBar
            ForEach(V11RuleListController.filtered(rules, query: query), id: \.offset) { item in
                MCRowDivider()
                ruleRow(index: item.offset, rule: item.element)
            }
        }
        .alert("confirm.clearNetworkRules.title", isPresented: $showClearConfirm) {
            Button("button.Cancel", role: .cancel) {}
            Button("settings.network.clear", role: .destructive) {
                editingIndex = nil
                settings.update { $0.blockedURLPatterns.removeAll() }
            }
        }
    }

    private var addBar: some View {
        let trimmed = newRule.trimmingCharacters(in: .whitespacesAndNewlines)
        let invalid = V11RuleListController.isInvalidInput(newRule)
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
            }
            .controlSize(.small)
            if invalid {
                MCNoteRow("config.network.invalidRule", tone: .critical)
            }
        }
        .padding(.vertical, MCSpacing.small)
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
                    .disabled(V11RuleListController.replacing(at: index, with: editingText, in: rules) == nil)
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
                        settings.update { data in
                            data.blockedURLPatterns = V11RuleListController.settingEnabled(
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
                    V11RuleListController.badgeKey(for: meta),
                    tone: !meta.isEnabled ? .neutral : (meta.isAllow ? .positive : .critical),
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
                    settings.update { data in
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
                Button("v11.network.rules.moveUp", systemImage: "arrow.up") { move(index, by: -1) }
                    .disabled(index == 0 || !query.isEmpty)
                Button("v11.network.rules.moveDown", systemImage: "arrow.down") { move(index, by: 1) }
                    .disabled(index >= rules.count - 1 || !query.isEmpty)
            }
        }
    }

    private func add(forceAllow: Bool) {
        settings.update { data in
            data.blockedURLPatterns = V11RuleListController.adding(
                newRule,
                forceAllow: forceAllow,
                to: data.blockedURLPatterns
            )
        }
        newRule = ""
    }

    private func addRaw(_ text: String) {
        settings.update { data in
            data.blockedURLPatterns = V11RuleListController.adding(text, to: data.blockedURLPatterns)
        }
    }

    private func move(_ index: Int, by offset: Int) {
        settings.update { data in
            data.blockedURLPatterns = V11RuleListController.moving(from: index, by: offset, in: data.blockedURLPatterns)
        }
    }

    private func startEdit(_ index: Int, _ rule: String) {
        editingIndex = index
        editingText = rule
    }

    private func commitEdit(_ index: Int) {
        guard let updated = V11RuleListController.replacing(at: index, with: editingText, in: rules) else { return }
        settings.update { $0.blockedURLPatterns = updated }
        editingIndex = nil
        editingText = ""
    }

    private func importFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        var types: [UTType] = [.plainText, .text, .data]
        for ext in ["conf", "list"] {
            if let type = UTType(filenameExtension: ext) { types.append(type) }
        }
        panel.allowedContentTypes = types
        panel.begin { response in
            guard response == .OK, let url = panel.url, let content = try? String(
                contentsOf: url,
                encoding: .utf8
            ) else {
                return
            }
            Task { @MainActor in addRaw(content) }
        }
    }

    private func exportFile() {
        let bundleID = settings.info.bundleIdentifier
        let content = V11RuleListController.exportContent(bundleID: bundleID, rules: rules)
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(bundleID)-network-rules.conf"
        panel.allowedContentTypes = [UTType(filenameExtension: "conf") ?? .plainText, .plainText]
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            try? content.write(to: url, atomically: true, encoding: .utf8)
        }
    }
}

/// App Stage Network tab: live traffic, proxy/MITM, certificates and rules for one app.
struct V11StageNetworkTab: View {
    @Environment(MITMProxyCoordinator.self) private var mitm

    let context: MCStageContext

    private var bundleID: String { context.app.info.bundleIdentifier }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: MCSpacing.large) {
                VStack(alignment: .leading, spacing: MCSpacing.small) {
                    MCSectionHeader(titleKey: "v11.network.pane.traffic", systemImage: "waveform.path")
                    V11TrafficBrowser(
                        entries: mitm.entries(for: bundleID).reversed(),
                        bundleID: bundleID,
                        compact: true
                    )
                    .frame(height: 440)
                    .mcSurface(.raised, cornerRadius: MCRadius.card)
                }
                MCMasonryLayout(minColumnWidth: 360) {
                    V11ProxySettingsCard(app: context.app, settings: context.settings)
                    V11CertificateShelf(app: context.app, settings: context.settings)
                    V11RuleStudio(settings: context.settings)
                }
                .disabled(!context.hasPlayTools.wrappedValue)
            }
            .padding(MCSpacing.xLarge)
        }
        .scrollEdgeEffectStyle(.soft, for: .top)
    }
}
