//
//  MacOverShellRouter.swift
//  PlayCover
//
//  Root host router for the MacOver 1.1 Studio shell.
//

import SwiftUI

struct MacOverShellRouter: View {
    var autoFetchOnAppear = true
    var registry: MCWorkspaceModuleRegistry = .shared

    @State private var shellState = StudioShellState()

    var body: some View {
        StudioRootView(shell: shellState, registry: registry, autoFetchOnAppear: autoFetchOnAppear)
    }
}

/// Sections appended to Settings ▸ General for Studio workspace slots.
struct StudioGeneralSettingsSections: View {
    var registry: MCWorkspaceModuleRegistry = .shared

    var body: some View {
        ForEach(registry.settingsSlots) { slot in
            Section {
                slot.makeContent()
            } header: {
                Label(LocalizedStringKey(slot.titleKey), systemImage: slot.systemImage)
            }
        }
    }
}
