//
//  UninstallSettings.swift
//  PlayCover
//

import SwiftUI

struct UninstallSettings: View {
    @Environment(UninstallPreferences.self) var uninstallPreferences
    @Environment(AppsVM.self) var appsVM

    @State private var showPruneFileAlert = false

    var body: some View {
        @Bindable var uninstallPreferences = uninstallPreferences
        MCSettingCard(
            titleKey: "preferences.tab.uninstall",
            subtitleKey: "preferences.whenUninstalling",
            systemImage: "trash.square",
            tone: .caution
        ) {
            MCToggleRow(titleKey: "preferences.toggle.showUninstall", isOn: $uninstallPreferences.showUninstallPopup)
            MCRowDivider()
            MCToggleRow(titleKey: "preferences.toggle.clearAppData", isOn: $uninstallPreferences.clearAppData)
            MCRowDivider()
            MCToggleRow(titleKey: "preferences.toggle.removeKeymap", isOn: $uninstallPreferences.removeAppKeymap)
            MCRowDivider()
            MCToggleRow(titleKey: "preferences.toggle.removeSetting", isOn: $uninstallPreferences.removeAppSettings)
            MCRowDivider()
            MCToggleRow(
                titleKey: "preferences.toggle.removeNetworkRules",
                isOn: $uninstallPreferences.removeAppNetworkRules
            )
            MCRowDivider()
            MCToggleRow(
                titleKey: "preferences.toggle.removeEntitlements",
                isOn: $uninstallPreferences.removeAppEntitlements
            )
            MCRowDivider()
            MCToggleRow(titleKey: "preferences.toggle.removePlayChain", isOn: $uninstallPreferences.removePlayChain)
            MCRowDivider()
            HStack {
                Spacer(minLength: 0)
                Button("preferences.button.pruneFiles", role: .destructive) {
                    showPruneFileAlert = true
                }
                .buttonStyle(.mcSecondary)
            }
            .padding(.top, MCSpacing.small)
        }
        .alert("preferences.prune.alert", isPresented: $showPruneFileAlert) {
            Button("preferences.button.pruneFiles", role: .destructive) {
                Uninstaller.pruneFiles(appsVM: appsVM)
            }
            Button("button.Cancel", role: .cancel) {}
                .keyboardShortcut(.defaultAction)
        } message: {
            Text("preferences.prune.message")
        }
    }
}
