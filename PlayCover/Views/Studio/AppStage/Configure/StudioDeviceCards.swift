//
//  StudioDeviceCards.swift
//  PlayCover
//
//  Device profile and reported-iOS cards.
//

import PlayCoverCore
import SwiftUI

struct StudioDeviceCards: View {
    @Environment(\.locale) private var locale

    @Bindable var settings: AppSettings
    var onOpenStrictMode: (() -> Void)?

    private var currentModel: String { settings.settings.iosDeviceModel }
    private var effectiveModel: String { settings.settings.effectiveIOSDeviceModel }
    private var isStrict: Bool { settings.settings.strictEmulationMode }
    private var isCompat13: Bool { settings.settings.reportedIOSVersionMode == .compat13_7 }

    private var isModelInPicker: Bool {
        let shown = isCompat13
            ? DeviceProfileOption.allModern + DeviceProfileOption.ios13CompatibleModels
            : DeviceProfileOption.allModern
        return shown.contains(where: { $0.model == currentModel })
    }

    var body: some View {
        MCMasonryLayout(minColumnWidth: 320) {
            profileCard
            reportedIOSCard
        }
    }

    private var profileCard: some View {
        MCSettingCard(titleKey: "studio.device.profile", systemImage: "ipad.landscape") {
            if DeviceProfileOption.isLegacyModel(currentModel) && !isCompat13 {
                MCNoteRow(
                    text: Text(verbatim: MCLocalizer.format(
                        "device.legacyBanner",
                        locale: locale,
                        DeviceProfileOption.displayName(for: currentModel)
                    )),
                    tone: .caution
                ) {
                    Button("device.upgradeToM1") { settings.update { $0.iosDeviceModel = "iPad13,8" } }
                        .buttonStyle(.mcProminent(tint: .orange, height: 26))
                }
                MCRowDivider()
            }
            MCSettingRow(title: Text(verbatim: MCLocalizer.clean("settings.picker.iosDevice", locale: locale))) {
                Picker("settings.picker.iosDevice", selection: $settings.settings.iosDeviceModel) {
                    Section("device.modernGroup") {
                        ForEach(DeviceProfileOption.modernIPads) { option in
                            Text(option.label).tag(option.model)
                        }
                    }
                    Section("device.iphoneGroup") {
                        ForEach(DeviceProfileOption.modernIPhones) { option in
                            Text(option.label).tag(option.model)
                        }
                    }
                    if isCompat13 {
                        Section("device.ios13Group") {
                            ForEach(DeviceProfileOption.ios13CompatibleModels) { option in
                                Text(option.label).tag(option.model)
                            }
                        }
                    }
                    if !isModelInPicker {
                        Divider()
                        Text(DeviceProfileOption.displayName(for: currentModel)).tag(currentModel)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 240)
            }
            MCRowDivider()
            MCSettingRow(title: Text(verbatim: MCLocalizer.clean("device.layoutTitle", locale: locale))) {
                let isPhone = DeviceProfileOption.isIPhone(effectiveModel)
                Label(
                    LocalizedStringKey(isPhone ? "device.layout.compact" : "device.layout.regular"),
                    systemImage: isPhone ? "iphone" : "ipad.landscape"
                )
                .font(.callout)
                .foregroundStyle(.secondary)
            }
            if DeviceProfileOption.isMSeriesIPad(effectiveModel) {
                MCNoteRow("device.mSeriesNotice", systemImage: "cpu")
            }
        }
    }

    private var reportedIOSCard: some View {
        MCSettingCard(
            titleKey: "device.reportedIOS.title",
            subtitleKey: "device.reportedIOS.help",
            systemImage: "apple.logo"
        ) {
            MCSettingRow(title: Text(verbatim: MCLocalizer.clean("device.reportedIOS.title", locale: locale))) {
                Picker("device.reportedIOS.title", selection: $settings.settings.reportedIOSVersionMode) {
                    Text("device.reportedIOS.automatic").tag(ReportedIOSVersionMode.automatic)
                    Text("device.reportedIOS.followHost").tag(ReportedIOSVersionMode.followHost)
                    Text("device.reportedIOS.compat18_3").tag(ReportedIOSVersionMode.compat18_3)
                    Text("device.reportedIOS.compat13_7").tag(ReportedIOSVersionMode.compat13_7)
                }
                .labelsHidden()
                .fixedSize()
            }
            if isCompat13 {
                if let minOS = settings.settings.originalMinimumOSVersion,
                   ReportedIOSVersionMode.isMinimumOSVersion(minOS, higherThan: 13, minor: 7) {
                    MCNoteRow(
                        verbatim: MCLocalizer.format("device.ios13MinOSWarning", locale: locale, minOS),
                        tone: .caution
                    )
                }
                if !DeviceProfileOption.supportsIOS13(currentModel) {
                    MCNoteRow(
                        text: Text(verbatim: MCLocalizer.format(
                            "device.ios13ModelMismatch",
                            locale: locale,
                            DeviceProfileOption.displayName(for: currentModel)
                        )),
                        tone: .caution,
                        systemImage: "info.circle.fill"
                    ) {
                        Button("device.switchToIOS13Model") {
                            let isPhone = DeviceProfileOption.isIPhone(currentModel)
                            let model = DeviceProfileOption.recommendedIOS13Model(isIPhone: isPhone)
                            settings.update { $0.iosDeviceModel = model }
                        }
                        .buttonStyle(.mcProminent(tint: .orange, height: 26))
                    }
                }
            }
            MCRowDivider()
            MCToggleRow(
                titleKey: "restart.field.notch",
                isOn: Binding(
                    get: { settings.settings.effectiveNotch },
                    set: { newValue in
                        guard !isStrict else { return }
                        settings.settings.notch = newValue
                    }
                ),
                isLocked: isStrict
            )
            if isStrict {
                MCNoteRow(text: Text("strict.notchLockedNote"), systemImage: "lock.fill") {
                    if let onOpenStrictMode {
                        Button("strict.openAdvanced", action: onOpenStrictMode)
                            .buttonStyle(.link)
                            .font(.caption)
                    }
                }
            }
        }
    }
}
