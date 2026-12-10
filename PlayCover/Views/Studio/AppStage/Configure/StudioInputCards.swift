//
//  StudioInputCards.swift
//  PlayCover
//
//  Keyboard & mouse switches plus a native keymap manager.
//

import AppKit
import PlayCoverKeymapping
import PlayCoverLumine
import SwiftUI
import UniformTypeIdentifiers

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
    @State private var annotatingKeymapName: String?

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
            controllerCard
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
        .sheet(isPresented: isPresented($annotatingKeymapName)) {
            if let name = annotatingKeymapName {
                StudioKeymapSemanticsSheet(app: app, keymapName: name)
            }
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

    private var controllerCard: some View {
        MCSettingCard(titleKey: "settings.controller.title", systemImage: "gamecontroller") {
            MCToggleRow(
                titleKey: "settings.controller.frameAligned",
                isOn: $settings.settings.controllerFrameAlignedInput,
                detailKey: "settings.controller.frameAligned.help"
            )
            MCRowDivider()
            MCSettingRow(title: Text("settings.controller.responseCurve")) {
                Picker("", selection: $settings.settings.controllerResponseCurve) {
                    ForEach(ControllerResponseCurve.allCases, id: \.self) { curve in
                        Text(LocalizedStringKey(curve.localizedKey)).tag(curve)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(maxWidth: 180)
            }
            MCRowDivider()
            controllerPercentSlider(
                "settings.controller.leftDeadzone",
                value: $settings.settings.controllerLeftDeadzone,
                range: 0.0...0.45
            )
            MCRowDivider()
            controllerPercentSlider(
                "settings.controller.rightDeadzone",
                value: $settings.settings.controllerRightDeadzone,
                range: 0.0...0.45
            )
            MCRowDivider()
            controllerPercentSlider(
                "settings.controller.triggerThreshold",
                value: $settings.settings.controllerTriggerThreshold,
                range: 0.05...0.95
            )
            MCRowDivider()
            controllerScalarSlider(
                "settings.controller.cameraSensitivityX",
                value: $settings.settings.controllerCameraSensitivityX
            )
            MCRowDivider()
            controllerScalarSlider(
                "settings.controller.cameraSensitivityY",
                value: $settings.settings.controllerCameraSensitivityY
            )
            MCRowDivider()
            MCToggleRow(
                titleKey: "settings.controller.invertCameraY",
                isOn: $settings.settings.controllerInvertCameraY
            )
        }
        .disabled(!settings.settings.keymapping)
    }

    private func controllerPercentSlider(
        _ key: String,
        value: Binding<Float>,
        range: ClosedRange<Float>
    ) -> some View {
        MCSettingRow(title: Text(verbatim: MCLocalizer.format(key, locale: locale, value.wrappedValue * 100))) {
            Slider(value: value, in: range)
                .frame(maxWidth: 200)
        }
    }

    private func controllerScalarSlider(
        _ key: String,
        value: Binding<Float>
    ) -> some View {
        MCSettingRow(title: Text(verbatim: MCLocalizer.format(key, locale: locale, value.wrappedValue))) {
            Slider(value: value, in: 1.0...24.0)
                .frame(maxWidth: 200)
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
                iconButton("tag", help: "lumine.keymap.annotateButton") {
                    annotatingKeymapName = name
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

private enum KeymapControlKind {
    case button(Int)
    case draggable(Int)
    case joystick(Int)
    case mouseArea(Int)

    var label: String {
        switch self {
        case .button: return "Key"
        case .draggable: return "Drag"
        case .joystick: return "Stick"
        case .mouseArea: return "Mouse"
        }
    }
}

private struct KeymapControlItem: Identifiable {
    let id: String
    let kind: KeymapControlKind
    let keyName: String
    let xNorm: Double
    let yNorm: Double
}

struct StudioKeymapSemanticsSheet: View {
    @Environment(\.dismiss) private var dismiss

    let app: PlayApp
    let keymapName: String

    @State private var editedKeymap = Keymap()
    @State private var screenshotImage: NSImage?
    @State private var selectedEntryID: String?
    @State private var statusMessage: String?
    @State private var isErrorStatus = false
    @State private var isCapturing = false
    @State private var showPromptPreview = true

    private var controlItems: [KeymapControlItem] {
        var items: [KeymapControlItem] = []
        for (idx, btn) in editedKeymap.buttonModels.enumerated() {
            items.append(KeymapControlItem(
                id: "btn-\(idx)",
                kind: .button(idx),
                keyName: btn.keyName,
                xNorm: normalizeCoord(btn.transform.xCoord),
                yNorm: normalizeCoord(btn.transform.yCoord)
            ))
        }
        for (idx, drag) in editedKeymap.draggableButtonModels.enumerated() {
            items.append(KeymapControlItem(
                id: "drag-\(idx)",
                kind: .draggable(idx),
                keyName: drag.keyName,
                xNorm: normalizeCoord(drag.transform.xCoord),
                yNorm: normalizeCoord(drag.transform.yCoord)
            ))
        }
        for (idx, joy) in editedKeymap.joystickModel.enumerated() {
            items.append(KeymapControlItem(
                id: "joy-\(idx)",
                kind: .joystick(idx),
                keyName: joy.keyName,
                xNorm: normalizeCoord(joy.transform.xCoord),
                yNorm: normalizeCoord(joy.transform.yCoord)
            ))
        }
        for (idx, mouse) in editedKeymap.mouseAreaModel.enumerated() {
            items.append(KeymapControlItem(
                id: "mouse-\(idx)",
                kind: .mouseArea(idx),
                keyName: mouse.keyName,
                xNorm: normalizeCoord(mouse.transform.xCoord),
                yNorm: normalizeCoord(mouse.transform.yCoord)
            ))
        }
        return items
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MCSpacing.medium) {
            headerBar
            screenshotToolbar
            if let screenshotImage {
                screenshotOverlayCanvas(screenshotImage)
            }
            if controlItems.isEmpty {
                MCNoteRow("lumine.keymap.emptyControlsNote", tone: .neutral)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: MCSpacing.small) {
                        ForEach(controlItems) { item in
                            controlRow(item)
                        }
                    }
                    .padding(.vertical, 2)
                }
                .frame(minHeight: 180, maxHeight: 260)
            }
            DisclosureGroup("lumine.keymap.promptPreview", isExpanded: $showPromptPreview) {
                let lines = LuminePromptCatalog.extractKeymapSemantics(from: editedKeymap)
                Text(verbatim: lines.isEmpty ? "(none)" : lines.joined(separator: "\n"))
                    .font(MCTypography.captionMono)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 4)
            }
            if let statusMessage, !statusMessage.isEmpty {
                MCNoteRow(verbatim: statusMessage, tone: isErrorStatus ? .critical : .info)
            }
            footerBar
        }
        .padding(MCSpacing.large)
        .frame(minWidth: 660, minHeight: 540)
        .onAppear {
            editedKeymap = app.keymapping.getKeymap(name: keymapName)
        }
    }

    private var headerBar: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("lumine.keymap.sheetTitle")
                    .font(MCTypography.sectionTitle)
                Text(verbatim: "\(app.name) / \(keymapName)")
                    .font(MCTypography.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
    }

    private var screenshotToolbar: some View {
        HStack(spacing: MCSpacing.small) {
            Button {
                captureLiveGameScreenshot()
            } label: {
                if isCapturing {
                    ProgressView().controlSize(.small)
                } else {
                    Label("lumine.keymap.captureScreenshot", systemImage: "camera.viewfinder")
                }
            }
            .disabled(isCapturing)

            Button {
                loadScreenshotFromFile()
            } label: {
                Label("lumine.keymap.loadScreenshotImage", systemImage: "photo")
            }

            if screenshotImage != nil {
                Button(role: .destructive) {
                    screenshotImage = nil
                } label: {
                    Image(systemName: "xmark.circle")
                }
                .buttonStyle(.borderless)
            }
            Spacer(minLength: 0)
        }
    }

    private func screenshotOverlayCanvas(_ image: NSImage) -> some View {
        let ratio = max(0.5, image.size.width / max(1, image.size.height))
        return Image(nsImage: image)
            .resizable()
            .aspectRatio(ratio, contentMode: .fit)
            .overlay {
                GeometryReader { geo in
                    ForEach(controlItems) { item in
                        let isSelected = selectedEntryID == item.id
                        Button {
                            selectedEntryID = item.id
                        } label: {
                            Text(verbatim: item.keyName)
                                .font(.caption2.weight(.bold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .background(
                                    Capsule().fill(
                                        isSelected ? Color.accentColor : Color.black.opacity(0.75)
                                    )
                                )
                                .foregroundStyle(.white)
                                .overlay(
                                    Capsule().stroke(Color.white.opacity(0.85), lineWidth: 1)
                                )
                        }
                        .buttonStyle(.plain)
                        .position(
                            x: geo.size.width * item.xNorm,
                            y: geo.size.height * item.yNorm
                        )
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: MCRadius.control, style: .continuous))
            .frame(maxHeight: 240)
            .frame(maxWidth: .infinity)
    }

    private func controlRow(_ item: KeymapControlItem) -> some View {
        let isSelected = selectedEntryID == item.id
        return HStack(spacing: MCSpacing.small) {
            MCStatusPill(verbatim: "\(item.keyName) (\(item.kind.label))", tone: isSelected ? .accent : .neutral)
                .frame(minWidth: 110, alignment: .leading)
                .onTapGesture { selectedEntryID = item.id }

            TextField(
                "",
                text: bindingForSemantics(item.kind),
                prompt: Text("lumine.keymap.semanticPlaceholder")
            )
            .textFieldStyle(.roundedBorder)
            .onTapGesture { selectedEntryID = item.id }
        }
        .padding(6)
        .background(
            RoundedRectangle(cornerRadius: MCRadius.control, style: .continuous)
                .fill(isSelected ? Color.accentColor.opacity(0.10) : Color.clear)
        )
    }

    private var footerBar: some View {
        HStack {
            Spacer(minLength: 0)
            Button("button.Cancel") {
                dismiss()
            }
            Button("lumine.keymap.save") {
                saveSemantics()
            }
            .buttonStyle(.borderedProminent)
        }
    }

    private func bindingForSemantics(_ kind: KeymapControlKind) -> Binding<String> {
        switch kind {
        case .button(let idx):
            return Binding(
                get: {
                    editedKeymap.buttonModels.indices.contains(idx)
                        ? (editedKeymap.buttonModels[idx].semanticDescription ?? "")
                        : ""
                },
                set: { val in
                    guard editedKeymap.buttonModels.indices.contains(idx) else { return }
                    editedKeymap.buttonModels[idx].semanticDescription = val
                }
            )
        case .draggable(let idx):
            return Binding(
                get: {
                    editedKeymap.draggableButtonModels.indices.contains(idx)
                        ? (editedKeymap.draggableButtonModels[idx].semanticDescription ?? "")
                        : ""
                },
                set: { val in
                    guard editedKeymap.draggableButtonModels.indices.contains(idx) else { return }
                    editedKeymap.draggableButtonModels[idx].semanticDescription = val
                }
            )
        case .joystick(let idx):
            return Binding(
                get: {
                    editedKeymap.joystickModel.indices.contains(idx)
                        ? (editedKeymap.joystickModel[idx].semanticDescription ?? "")
                        : ""
                },
                set: { val in
                    guard editedKeymap.joystickModel.indices.contains(idx) else { return }
                    editedKeymap.joystickModel[idx].semanticDescription = val
                }
            )
        case .mouseArea(let idx):
            return Binding(
                get: {
                    editedKeymap.mouseAreaModel.indices.contains(idx)
                        ? (editedKeymap.mouseAreaModel[idx].semanticDescription ?? "")
                        : ""
                },
                set: { val in
                    guard editedKeymap.mouseAreaModel.indices.contains(idx) else { return }
                    editedKeymap.mouseAreaModel[idx].semanticDescription = val
                }
            )
        }
    }

    private func normalizeCoord(_ raw: CGFloat) -> Double {
        let value = Double(raw)
        let scaled = value > 1.0 ? (value / 100.0) : value
        return min(0.98, max(0.02, scaled))
    }

    private func captureLiveGameScreenshot() {
        statusMessage = nil
        isErrorStatus = false
        let runningPID = NSRunningApplication
            .runningApplications(withBundleIdentifier: app.info.bundleIdentifier)
            .first(where: { !$0.isTerminated })?.processIdentifier
            ?? app.snapshotRunningApplication()?.processIdentifier
        guard let pid = runningPID, pid > 0 else {
            isErrorStatus = true
            statusMessage = String(localized: "lumine.keymap.appNotRunningHint")
            return
        }
        isCapturing = true
        Task {
            defer { isCapturing = false }
            do {
                let captured = try await AXAccessibilityEngine().captureWindowCGImage(pid: pid)
                screenshotImage = NSImage(
                    cgImage: captured.image,
                    size: NSSize(width: captured.image.width, height: captured.image.height)
                )
            } catch {
                isErrorStatus = true
                statusMessage = error.localizedDescription
            }
        }
    }

    private func loadScreenshotFromFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg, .heic]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url, let loaded = NSImage(contentsOf: url) else {
            return
        }
        statusMessage = nil
        isErrorStatus = false
        screenshotImage = loaded
    }

    private func saveSemantics() {
        var cleaned = editedKeymap
        for idx in cleaned.buttonModels.indices {
            let trimmed = cleaned.buttonModels[idx].semanticDescription?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            cleaned.buttonModels[idx].semanticDescription = (trimmed?.isEmpty == true) ? nil : trimmed
        }
        for idx in cleaned.draggableButtonModels.indices {
            let trimmed = cleaned.draggableButtonModels[idx].semanticDescription?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            cleaned.draggableButtonModels[idx].semanticDescription = (trimmed?.isEmpty == true) ? nil : trimmed
        }
        for idx in cleaned.joystickModel.indices {
            let trimmed = cleaned.joystickModel[idx].semanticDescription?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            cleaned.joystickModel[idx].semanticDescription = (trimmed?.isEmpty == true) ? nil : trimmed
        }
        for idx in cleaned.mouseAreaModel.indices {
            let trimmed = cleaned.mouseAreaModel[idx].semanticDescription?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            cleaned.mouseAreaModel[idx].semanticDescription = (trimmed?.isEmpty == true) ? nil : trimmed
        }
        do {
            try app.keymapping.saveKeymapValidated(name: keymapName, map: cleaned)
            dismiss()
        } catch {
            isErrorStatus = true
            statusMessage = error.localizedDescription
        }
    }
}
