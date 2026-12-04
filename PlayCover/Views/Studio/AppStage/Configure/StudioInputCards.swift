//
//  StudioInputCards.swift
//  PlayCover
//
//  Keyboard & mouse switches plus a native keymap manager.
//

import SwiftUI

struct StudioInputCards: View {
    @Environment(\.locale) private var locale

    var app: PlayApp
    @Bindable var settings: AppSettings

    @State private var keymapVM: KeymapViewVM
    @State private var newKeymapName = ""
    @State private var renamingURL: URL?
    @State private var renameText = ""
    @State private var pendingReset: String?
    @State private var pendingDelete: String?

    init(app: PlayApp, settings: AppSettings) {
        self.app = app
        self.settings = settings
        _keymapVM = State(initialValue: KeymapViewVM(app: app, loadCacheImmediately: false))
    }

    private func validate(_ name: String) -> StudioKeymapNameValidation {
        StudioKeymapController.validate(name) { app.keymapping.hasKeymap(name: $0) }
    }

    var body: some View {
        MCMasonryLayout(minColumnWidth: 320) {
            switchesCard
            keymapsCard
        }
        .onAppear { keymapVM.ensureLoaded() }
        .alert("confirm.resetKeymap.title", isPresented: isPresented($pendingReset)) {
            Button("button.Cancel", role: .cancel) { pendingReset = nil }
            Button("button.Reset", role: .destructive) {
                if let name = pendingReset { app.keymapping.reset(name: name) }
                pendingReset = nil
            }
        } message: {
            Text(verbatim: pendingReset ?? "")
        }
        .alert("confirm.deleteKeymap.title", isPresented: isPresented($pendingDelete)) {
            Button("button.Cancel", role: .cancel) { pendingDelete = nil }
            Button("settings.deleteKm", role: .destructive) {
                if let name = pendingDelete { deleteKeymap(name) }
                pendingDelete = nil
            }
        } message: {
            Text(verbatim: pendingDelete ?? "")
        }
    }

    private var switchesCard: some View {
        MCSettingCard(titleKey: "settings.tab.km", systemImage: "keyboard") {
            MCToggleRow(
                titleKey: "settings.toggle.km",
                isOn: $settings.settings.keymapping,
                detailKey: "settings.toggle.km.help"
            )
            MCRowDivider()
            MCToggleRow(
                titleKey: "settings.toggle.autoKM",
                isOn: $settings.settings.noKMOnInput,
                detailKey: "settings.toggle.autoKM.help"
            )
            MCRowDivider()
            MCToggleRow(
                titleKey: "settings.toggle.enableScrollWheel",
                isOn: $settings.settings.enableScrollWheel,
                detailKey: "settings.toggle.enableScrollWheel.help"
            )
            MCRowDivider()
            MCToggleRow(
                titleKey: "settings.toggle.rightClickLongPress",
                isOn: $settings.settings.rightClickLongPress,
                detailKey: "settings.toggle.rightClickLongPress.help"
            )
            MCRowDivider()
            MCToggleRow(
                titleKey: "settings.toggle.disableBuiltinMouse",
                isOn: $settings.settings.disableBuiltinMouse,
                detailKey: "settings.toggle.disableBuiltinMouse.help"
            )
            MCRowDivider()
            MCSettingRow(title: Text(verbatim: MCLocalizer.format(
                "settings.slider.mouseSensitivity",
                locale: locale,
                settings.settings.sensitivity
            ))) {
                Slider(value: $settings.settings.sensitivity, in: 0...100)
                    .frame(maxWidth: 200)
                    .disabled(!settings.settings.keymapping)
            }
        }
    }

    private var keymapsCard: some View {
        let validation = validate(newKeymapName)
        return MCSettingCard(titleKey: "playapp.keymap", systemImage: "keyboard.badge.ellipsis") {
            HStack(spacing: MCSpacing.small) {
                TextField("", text: $newKeymapName, prompt: Text("input.newKeymapPlaceholder"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { if validation == .valid { createKeymap() } }
                StudioKeymapValidationIcon(state: validation)
                Button("input.create") { createKeymap() }
                    .disabled(validation != .valid)
                Button("input.importNamed") { importKeymap() }
                    .disabled(validation != .valid)
            }
            .controlSize(.small)
            .padding(.bottom, MCSpacing.small)
            ForEach(keymapVM.keymapURLS, id: \.self) { url in
                MCRowDivider()
                keymapRow(url)
            }
        }
    }

    @ViewBuilder
    private func keymapRow(_ url: URL) -> some View {
        let name = StudioKeymapController.displayName(for: url)
        let isDefault = url == keymapVM.defaultKm
        if renamingURL == url {
            let validation = validate(renameText)
            HStack(spacing: MCSpacing.small) {
                TextField("", text: $renameText, prompt: Text("keymap.sheet.name"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { if validation == .valid { commitRename(name) } }
                StudioKeymapValidationIcon(state: validation)
                Button { commitRename(name) } label: { Image(systemName: "checkmark.circle.fill") }
                    .buttonStyle(.borderless)
                    .disabled(validation != .valid)
                    .accessibilityLabel(Text("button.OK"))
                Button {
                    renamingURL = nil
                    renameText = ""
                } label: {
                    Image(systemName: "xmark.circle")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(Text("button.Cancel"))
            }
            .padding(.vertical, MCSpacing.xSmall)
        } else {
            HStack(spacing: MCSpacing.small) {
                Text(verbatim: name)
                    .fontWeight(isDefault ? .semibold : .regular)
                    .lineLimit(1)
                if isDefault {
                    MCStatusPill("keymap.default", tone: .positive, compact: true)
                }
                Spacer(minLength: MCSpacing.small)
                if !isDefault {
                    Button("settings.defaultKm") { keymapVM.setDefaultKeymap(keymap: url) }
                        .controlSize(.small)
                }
                iconButton("pencil", help: "settings.renameKm") {
                    renamingURL = url
                    renameText = name
                }
                iconButton("square.and.arrow.up", help: "playapp.exportKm") { app.keymapping.exportKeymap(name: name) }
                iconButton("arrow.counterclockwise", help: "settings.resetKm") { pendingReset = name }
                if !isDefault {
                    iconButton("trash", help: "settings.deleteKm") { pendingDelete = name }
                }
            }
            .padding(.vertical, MCSpacing.xSmall)
        }
    }

    private func iconButton(_ systemImage: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
        }
        .buttonStyle(.borderless)
        .help(LocalizedStringKey(help))
        .accessibilityLabel(Text(LocalizedStringKey(help)))
    }

    private func isPresented(_ value: Binding<String?>) -> Binding<Bool> {
        Binding(get: { value.wrappedValue != nil }, set: { if !$0 { value.wrappedValue = nil } })
    }

    private func createKeymap() {
        if app.keymapping.createEmptyKeymap(name: newKeymapName) {
            newKeymapName = ""
            keymapVM.reloadKeymapCache()
        } else {
            PlayCoverDiagnostics.reportError(MCLocalizer.localized("alert.errorKmCreated", locale: locale))
        }
    }

    private func importKeymap() {
        let target = newKeymapName
        app.keymapping.importKeymap(name: target) { success in
            keymapVM.reloadKeymapCache()
            if success {
                newKeymapName = ""
            } else {
                PlayCoverDiagnostics.reportError(MCLocalizer.localized("alert.errorImportKm", locale: locale))
            }
        }
    }

    private func commitRename(_ previous: String) {
        let next = renameText
        renamingURL = nil
        renameText = ""
        if app.keymapping.renameKeymap(prevName: previous, newName: next) {
            keymapVM.reloadKeymapCache()
        } else {
            PlayCoverDiagnostics.reportError(MCLocalizer.localized("alert.errorRenameKm", locale: locale))
        }
    }

    private func deleteKeymap(_ name: String) {
        if !app.keymapping.deleteKeymap(name: name) {
            PlayCoverDiagnostics.reportError(MCLocalizer.format("settings.deleteKmFailed", locale: locale, name))
        }
        keymapVM.reloadKeymapCache()
    }
}

private struct StudioKeymapValidationIcon: View {
    let state: StudioKeymapNameValidation

    var body: some View {
        switch state {
        case .empty:
            EmptyView()
        case .valid:
            icon("checkmark.circle.fill", tone: .positive, help: "preferences.popover.valid.keymap")
        case .duplicate:
            icon("exclamationmark.circle.fill", tone: .caution, help: "preferences.popover.duplicate.keymap")
        case .malformed:
            icon("xmark.circle.fill", tone: .critical, help: "preferences.popover.malformed.keymap")
        }
    }

    private func icon(_ systemImage: String, tone: MCTone, help: String) -> some View {
        Image(systemName: systemImage)
            .foregroundStyle(tone.color)
            .help(LocalizedStringKey(help))
            .accessibilityLabel(Text(LocalizedStringKey(help)))
    }
}
