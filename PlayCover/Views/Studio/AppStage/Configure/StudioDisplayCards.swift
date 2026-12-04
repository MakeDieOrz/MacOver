//
//  StudioDisplayCards.swift
//  PlayCover
//
//  Display configuration cards with an inline window preview.
//

import PlayCoverCore
import SwiftUI

struct StudioDisplayCards: View {
    @Environment(\.locale) private var locale

    @Bindable var settings: AppSettings
    var onOpenStrictMode: (() -> Void)?

    @State private var customWidth = 1920
    @State private var customHeight = 1080
    @State private var customAspectWidth = 16
    @State private var customAspectHeight = 9

    private var isStrict: Bool { settings.settings.strictEmulationMode }

    static let integerFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .none
        formatter.minimum = 1
        formatter.maximum = 16_384
        return formatter
    }()

    static let scalerFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.maximumFractionDigits = 2
        formatter.minimumFractionDigits = 1
        formatter.minimum = 0.25
        formatter.maximum = 8.0
        formatter.decimalSeparator = "."
        return formatter
    }()

    var body: some View {
        MCMasonryLayout(minColumnWidth: 320) {
            resolutionCard
            StudioDisplayPreviewCard(settings: settings)
            scaleCard
            frameRateCard
            windowCard
        }
        .onAppear(perform: loadCustomValues)
        .onChange(of: settings.settings.windowWidth) { _, newWidth in
            if settings.settings.resolution == 5, customWidth != newWidth, newWidth > 0 {
                customWidth = newWidth
            }
        }
        .onChange(of: settings.settings.windowHeight) { _, newHeight in
            if settings.settings.resolution == 5, customHeight != newHeight, newHeight > 0 {
                customHeight = newHeight
            }
        }
        .onChange(of: settings.settings.resolution) { applyDimensions() }
        .onChange(of: settings.settings.aspectRatio) { applyDimensions() }
        .onChange(of: customWidth) { applyDimensions() }
        .onChange(of: customHeight) { applyDimensions() }
        .onChange(of: settings.settings.resizableAspectRatioType) { applyResizableRatio() }
        .onChange(of: settings.settings.resizableAspectRatioWidth) { _, newValue in
            if settings.settings.resizableAspectRatioType == 1, customAspectWidth != newValue, newValue > 0 {
                customAspectWidth = newValue
            }
        }
        .onChange(of: settings.settings.resizableAspectRatioHeight) { _, newValue in
            if settings.settings.resizableAspectRatioType == 1, customAspectHeight != newValue, newValue > 0 {
                customAspectHeight = newValue
            }
        }
        .onChange(of: customAspectWidth) { applyCustomRatio() }
        .onChange(of: customAspectHeight) { applyCustomRatio() }
    }

    private var resolutionCard: some View {
        MCSettingCard(titleKey: "studio.display.resolution", systemImage: "rectangle.dashed") {
            if isStrict {
                strictNote("strict.banner.displayNote")
            }
            MCSettingRow(title: Text(verbatim: MCLocalizer.clean("settings.picker.adaptiveRes", locale: locale))) {
                Picker("settings.picker.adaptiveRes", selection: Binding(
                    get: { settings.settings.effectiveResolution },
                    set: { newValue in
                        guard !isStrict else { return }
                        settings.settings.resolution = newValue
                    }
                )) {
                    ForEach(StudioDisplayController.resolutionOptions, id: \.tag) { option in
                        Text(LocalizedStringKey(option.titleKey)).tag(option.tag)
                    }
                }
                .labelsHidden()
                .fixedSize()
                .help("settings.picker.adaptiveRes.help")
            }
            .disabled(isStrict)
            resolutionDetail
        }
    }

    @ViewBuilder
    private var resolutionDetail: some View {
        let data = settings.settings
        if isStrict {
            let spec = data.strictDeviceDisplaySpec
            let pixels = spec.pixelSize(orientation: data.strictViewportOrientation)
            MCRowDivider()
            valueRow(
                "strict.display.logicalPoints",
                value: "\(data.effectiveWindowWidth) × \(data.effectiveWindowHeight) pt"
            )
            MCRowDivider()
            valueRow(
                "strict.display.nativePixels",
                value: "\(pixels.width) × \(pixels.height) px · \(spec.maxFrameRateHz) Hz"
            )
        } else if data.resolution == 1 {
            let autoRes = AppSettings.autoResolution()
            MCRowDivider()
            valueRow("settings.text.detectedResolution", value: "\(autoRes.width) × \(autoRes.height)")
        } else if (2...4).contains(data.resolution) {
            MCRowDivider()
            MCSettingRow(title: Text(verbatim: MCLocalizer.clean("settings.picker.aspectRatio", locale: locale))) {
                Picker("settings.picker.aspectRatio", selection: $settings.settings.aspectRatio) {
                    Text(verbatim: "4:3").tag(0)
                    Text(verbatim: "16:9").tag(1)
                    Text(verbatim: "16:10").tag(2)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
            }
        } else if data.resolution == 5 {
            MCRowDivider()
            numberRow("settings.text.customWidth", value: $customWidth, range: 320...7680)
            MCRowDivider()
            numberRow("settings.text.customHeight", value: $customHeight, range: 240...4320)
        } else if data.resolution == 6 {
            MCRowDivider()
            MCSettingRow(title: Text(verbatim: MCLocalizer.clean("settings.picker.aspectRatio", locale: locale))) {
                Picker("settings.picker.aspectRatio", selection: $settings.settings.resizableAspectRatioType) {
                    Text("settings.picker.aspectRatio.free").tag(0)
                    Text("settings.picker.aspectRatio.custom").tag(1)
                    Text(verbatim: "4:3").tag(2)
                    Text(verbatim: "16:9").tag(3)
                    Text(verbatim: "16:10").tag(4)
                }
                .labelsHidden()
                .fixedSize()
            }
            if data.resizableAspectRatioType == 1 {
                MCRowDivider()
                MCSettingRow(title: Text(verbatim: MCLocalizer.clean(
                    "settings.picker.aspectRatio.custom",
                    locale: locale
                ))) {
                    HStack(spacing: MCSpacing.xSmall) {
                        integerField($customAspectWidth)
                        Text(verbatim: ":").foregroundStyle(.secondary)
                        integerField($customAspectHeight)
                    }
                }
            }
        }
    }

    private var scaleCard: some View {
        let scaler = Binding<Double>(
            get: { settings.settings.effectiveCustomScaler },
            set: { newValue in
                guard !isStrict, let clamped = StudioDisplayController.clampedScaler(newValue) else { return }
                settings.settings.customScaler = clamped
            }
        )
        return MCSettingCard(titleKey: "studio.display.scale", systemImage: "arrow.up.left.and.arrow.down.right") {
            MCSettingRow(title: Text(verbatim: MCLocalizer.clean("settings.picker.scaler", locale: locale))) {
                HStack(spacing: MCSpacing.xSmall) {
                    TextField("", value: scaler, formatter: Self.scalerFormatter)
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 64)
                        .multilineTextAlignment(.trailing)
                        .monospacedDigit()
                    Stepper("", value: scaler, in: 0.25...8.0, step: 0.1)
                        .labelsHidden()
                }
            }
            .disabled(isStrict)
            MCRowDivider()
            MCBudgetMeter(
                budget: settings.settings.pixelBudget,
                onFitToBudget: isStrict ? nil : { fitted in settings.update { $0.customScaler = fitted } }
            )
            .padding(.vertical, MCSpacing.small)
            if settings.settings.pixelBudget.exceedsMaxTextureEdge {
                MCNoteRow("budget.textureEdgeWarning.help", tone: .caution)
            }
        }
    }

    private var frameRateCard: some View {
        MCSettingCard(titleKey: "studio.display.frameAndCompat", systemImage: "speedometer") {
            MCSettingRow(title: Text(verbatim: MCLocalizer.clean("display.frameRate.title", locale: locale))) {
                Picker("display.frameRate.title", selection: $settings.settings.frameRateTargetMode) {
                    Text("display.frameRate.adaptive").tag(FrameRateTarget.adaptive)
                    Text("display.frameRate.fixed120").tag(FrameRateTarget.fixed120)
                    Text("display.frameRate.fixed60").tag(FrameRateTarget.fixed60)
                    Text("display.frameRate.fixed30").tag(FrameRateTarget.fixed30)
                }
                .labelsHidden()
                .fixedSize()
                .help("display.frameRate.help")
            }
            MCRowDivider()
            MCSettingRow(
                title: Text(verbatim: MCLocalizer.clean("display.windowCompat.title", locale: locale)),
                isLocked: isStrict
            ) {
                Picker("display.windowCompat.title", selection: Binding(
                    get: { settings.settings.effectiveWindowCompatibility },
                    set: { newValue in
                        guard !isStrict else { return }
                        settings.settings.windowCompatibility = newValue
                    }
                )) {
                    Text("display.windowCompat.standard").tag(WindowCompatibilityMode.standard)
                    Text("display.windowCompat.invertedMetrics").tag(WindowCompatibilityMode.invertedMetrics)
                    Text("display.windowCompat.invertedLegacyResize").tag(WindowCompatibilityMode.invertedLegacyResize)
                }
                .labelsHidden()
                .fixedSize()
                .help("display.windowCompat.help")
            }
            .disabled(isStrict)
            MCRowDivider()
            MCSettingRow(
                title: Text(verbatim: MCLocalizer.clean("settings.settings.displayRotation", locale: locale)),
                isLocked: isStrict
            ) {
                Picker("settings.settings.displayRotation", selection: Binding(
                    get: { settings.settings.effectiveDisplayRotation },
                    set: { newValue in
                        guard !isStrict else { return }
                        settings.settings.displayRotation = newValue
                    }
                )) {
                    Text("settings.settings.displayRotation.default").tag(0)
                    Text("settings.settings.displayRotation.portrait").tag(1)
                    Text("settings.settings.displayRotation.landscapeRight").tag(2)
                    Text("settings.settings.displayRotation.portraitUpsideDown").tag(3)
                    Text("settings.settings.displayRotation.flipFix").tag(4)
                }
                .labelsHidden()
                .fixedSize()
            }
            .disabled(isStrict)
        }
    }

    private var windowCard: some View {
        MCSettingCard(titleKey: "studio.display.window", systemImage: "macwindow") {
            MCToggleRow(
                titleKey: "settings.toggle.disableDisplaySleep",
                isOn: $settings.settings.disableTimeout,
                detailKey: "settings.toggle.disableDisplaySleep.help"
            )
            MCRowDivider()
            MCToggleRow(
                titleKey: "settings.toggle.quitOnWindowClose",
                isOn: $settings.settings.quitOnWindowClose,
                detailKey: "settings.toggle.quitOnWindowClose.help"
            )
            MCRowDivider()
            MCToggleRow(titleKey: "settings.toggle.hideTitleBar", isOn: $settings.settings.hideTitleBar)
            MCRowDivider()
            MCToggleRow(titleKey: "settings.toggle.floatingWindow", isOn: $settings.settings.floatingWindow)
        }
    }

    private func strictNote(_ textKey: String) -> some View {
        MCNoteRow(text: Text(LocalizedStringKey(textKey)), tone: .accent, systemImage: "lock.shield.fill") {
            if let onOpenStrictMode {
                Button("strict.openAdvanced", action: onOpenStrictMode)
                    .buttonStyle(.link)
                    .font(.caption)
            }
        }
    }

    private func valueRow(_ titleKey: String, value: String) -> some View {
        MCSettingRow(title: Text(verbatim: MCLocalizer.clean(titleKey, locale: locale))) {
            Text(verbatim: value)
                .font(MCTypography.captionMono)
                .foregroundStyle(.secondary)
        }
    }

    private func numberRow(_ titleKey: String, value: Binding<Int>, range: ClosedRange<Int>) -> some View {
        MCSettingRow(title: Text(verbatim: MCLocalizer.clean(titleKey, locale: locale))) {
            HStack(spacing: MCSpacing.xSmall) {
                integerField(value)
                Stepper("", value: value, in: range, step: 16)
                    .labelsHidden()
            }
        }
    }

    private func integerField(_ value: Binding<Int>) -> some View {
        TextField("", value: value, formatter: Self.integerFormatter)
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .frame(width: 68)
            .multilineTextAlignment(.trailing)
            .monospacedDigit()
    }

    private func loadCustomValues() {
        let data = settings.settings
        customWidth = max(1, data.windowWidth)
        customHeight = max(1, data.windowHeight)
        if data.resizableAspectRatioType == 1, data.resizableAspectRatioWidth > 0, data.resizableAspectRatioHeight > 0 {
            customAspectWidth = data.resizableAspectRatioWidth
            customAspectHeight = data.resizableAspectRatioHeight
        }
    }

    private func applyDimensions() {
        guard let dims = StudioDisplayController.dimensionUpdate(
            for: settings.settings,
            customWidth: max(1, customWidth),
            customHeight: max(1, customHeight)
        ) else { return }
        settings.update { updated in
            updated.windowWidth = dims.width
            updated.windowHeight = dims.height
        }
    }

    private func applyResizableRatio() {
        guard !isStrict else { return }
        let pair = StudioDisplayController.resizableRatio(
            type: settings.settings.resizableAspectRatioType,
            customWidth: customAspectWidth,
            customHeight: customAspectHeight
        )
        guard settings.settings.resizableAspectRatioWidth != pair.width
            || settings.settings.resizableAspectRatioHeight != pair.height else { return }
        settings.update { updated in
            updated.resizableAspectRatioWidth = pair.width
            updated.resizableAspectRatioHeight = pair.height
        }
    }

    private func applyCustomRatio() {
        guard !isStrict, settings.settings.resizableAspectRatioType == 1 else { return }
        let width = max(1, customAspectWidth)
        let height = max(1, customAspectHeight)
        guard settings.settings.resizableAspectRatioWidth != width
            || settings.settings.resizableAspectRatioHeight != height else { return }
        settings.update { updated in
            updated.resizableAspectRatioWidth = width
            updated.resizableAspectRatioHeight = height
        }
    }
}

/// Inline window schematic and effective display summary.
struct StudioDisplayPreviewCard: View {
    @Environment(\.locale) private var locale

    var settings: AppSettings

    var body: some View {
        let data = settings.settings
        let aspect = min(max(StudioDisplayController.previewAspectRatio(for: data), 0.45), 2.5)
        let isPhone = DeviceProfileOption.isIPhone(data.effectiveIOSDeviceModel)
        MCSettingCard(titleKey: "inspector.previewTitle", systemImage: "eye", tone: .info) {
            ZStack {
                RoundedRectangle(cornerRadius: MCRadius.tile, style: .continuous)
                    .fill(Color.primary.opacity(0.05))
                RoundedRectangle(cornerRadius: MCRadius.control, style: .continuous)
                    .fill(Color.accentColor.opacity(0.18))
                    .overlay(
                        RoundedRectangle(cornerRadius: MCRadius.control, style: .continuous)
                            .strokeBorder(Color.accentColor, lineWidth: 1.5)
                    )
                    .overlay {
                        Image(systemName: isPhone ? "iphone" : "ipad.landscape")
                            .font(.title2)
                            .foregroundStyle(Color.accentColor)
                    }
                    .aspectRatio(aspect, contentMode: .fit)
                    .padding(MCSpacing.medium)
            }
            .frame(height: 140)
            .accessibilityHidden(true)
            row("settings.picker.iosDevice", value: DeviceProfileOption.displayName(for: data.effectiveIOSDeviceModel))
            MCRowDivider()
            row(
                "settings.picker.adaptiveRes",
                value: "\(data.effectiveWindowWidth)×\(data.effectiveWindowHeight) @ "
                    + String(format: "%.1f×", data.effectiveCustomScaler)
            )
            MCRowDivider()
            row("device.layoutTitle", value: MCLocalizer.localized(
                isPhone ? "device.layout.compact" : "device.layout.regular",
                locale: locale
            ))
        }
    }

    private func row(_ titleKey: String, value: String) -> some View {
        MCSettingRow(title: Text(verbatim: MCLocalizer.clean(titleKey, locale: locale))) {
            Text(verbatim: value)
                .font(MCTypography.captionMono)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
        }
    }
}
