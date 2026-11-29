//
//  MacOverShellRouter.swift
//  PlayCover
//
//  Live switch between the shipping 1.0.x Classic interface and the 1.1 Beta Preview.
//  This is the only entry point the host window needs; everything 1.1 lives behind it.
//

import SwiftUI

struct MacOverShellRouter: View {
    @Environment(PlayCoverDependencies.self) private var dependencies

    var autoFetchOnAppear = true
    var registry: MCWorkspaceModuleRegistry = .shared

    /// Owned here (not by the 1.1 root) so 1.1 navigation survives Classic ⇄ 1.1 round trips.
    @State private var shellState = V11ShellState()

    var body: some View {
        switch dependencies.uiPreferences.uiMode {
        case .classic10x:
            RootSplitView(autoFetchOnAppear: autoFetchOnAppear)
        case .nextGen11Beta:
            V11RootView(shell: shellState, registry: registry, autoFetchOnAppear: autoFetchOnAppear)
        }
    }
}

/// Inline segmented switcher used in the 1.1 sidebar footer.
struct V11InterfaceModeSwitcher: View {
    @Bindable var preferences: UIPreferences

    var body: some View {
        HStack(spacing: MCSpacing.xSmall) {
            Image(systemName: "rectangle.2.swap")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Picker("uiMode.picker.title", selection: $preferences.uiMode) {
                Text("uiMode.classic10x.short").tag(AppUIMode.classic10x)
                Text("uiMode.nextGen11Beta.short").tag(AppUIMode.nextGen11Beta)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
        }
        .help("uiMode.picker.help")
    }
}

/// Menu content (View menu and menu bar extra): a checkmarked picker plus a toggle shortcut.
struct V11InterfaceModeMenu: View {
    @Bindable var preferences: UIPreferences

    var body: some View {
        Picker("uiMode.picker.title", selection: $preferences.uiMode) {
            ForEach(AppUIMode.allCases) { mode in
                Text(LocalizedStringKey(mode.titleKey)).tag(mode)
            }
        }
        .pickerStyle(.inline)
        Button(
            preferences.uiMode.isNextGen ? "uiMode.switchToClassic" : "uiMode.switchToNextGen",
            systemImage: "rectangle.2.swap"
        ) {
            preferences.toggleMode()
        }
        .keyboardShortcut("u", modifiers: [.command, .control])
    }
}

/// Sections appended to Settings ▸ General: interface mode plus any module settings slots.
struct V11GeneralSettingsSections: View {
    @Environment(PlayCoverDependencies.self) private var dependencies
    var registry: MCWorkspaceModuleRegistry = .shared

    var body: some View {
        @Bindable var preferences = dependencies.uiPreferences
        Section {
            Picker("uiMode.picker.title", selection: $preferences.uiMode) {
                ForEach(AppUIMode.allCases) { mode in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(LocalizedStringKey(mode.titleKey))
                        Text(LocalizedStringKey(mode.subtitleKey))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .tag(mode)
                }
            }
            .pickerStyle(.radioGroup)
            Text("uiMode.settings.note")
                .font(.callout)
                .foregroundStyle(.secondary)
        } header: {
            Text("uiMode.settings.section")
        }

        ForEach(registry.settingsSlots) { slot in
            Section {
                slot.makeContent()
            } header: {
                Label(LocalizedStringKey(slot.titleKey), systemImage: slot.systemImage)
            }
        }
    }
}
