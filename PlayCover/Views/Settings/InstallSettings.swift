//
//  InstallSettings.swift
//  PlayCover
//

import SwiftUI

struct InstallSettings: View {
    @Environment(InstallPreferences.self) var installPreferences

    var body: some View {
        @Bindable var installPreferences = installPreferences
        MCSettingCard(titleKey: "preferences.tab.install", systemImage: "arrow.down.app") {
            MCSettingRow("settings.applicationCategoryType") {
                Picker("", selection: $installPreferences.defaultAppType) {
                    ForEach(LSApplicationCategoryType.allCases, id: \.rawValue) { value in
                        Text(value.localizedName).tag(value)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(maxWidth: 200)
            }
            MCToggleRow(
                titleKey: "preferences.toggle.showAppStorePopup",
                isOn: $installPreferences.showAppStorePopup
            )
            MCToggleRow(
                titleKey: "preferences.toggle.showInstallPopup",
                isOn: $installPreferences.showInstallPopup
            )
            MCToggleRow(
                titleKey: "preferences.toggle.alwaysInstallPlayTools",
                isOn: $installPreferences.alwaysInstallPlayTools,
                isLocked: installPreferences.showInstallPopup
            )
        }
    }
}
