//
//  PlayCoverSettingsView.swift
//  PlayCover
//

import AppKit
import MacOverVPhone
import Sparkle
import SwiftUI
import UniformTypeIdentifiers

struct PlayCoverSettingsView: View {
    var updaterViewModel: UpdaterViewModel?
    private var selectedCategoryBinding: Binding<StudioSettingsCategory>?

    @Environment(StoreVM.self) private var storeVM
    @State private var localCategory: StudioSettingsCategory = .general

    init(
        updaterViewModel: UpdaterViewModel? = nil,
        selectedCategory: Binding<StudioSettingsCategory>? = nil
    ) {
        self.updaterViewModel = updaterViewModel
        self.selectedCategoryBinding = selectedCategory
    }

    private var activeCategory: Binding<StudioSettingsCategory> {
        selectedCategoryBinding ?? $localCategory
    }

    var body: some View {
        GeometryReader { proxy in
            let isCompact = proxy.size.width < 780
            if isCompact {
                VStack(spacing: 0) {
                    compactCategoryBar
                    Divider().opacity(0.5)
                    detailScrollArea
                }
            } else {
                HStack(spacing: 0) {
                    categorySidebar
                        .frame(width: 196)
                    Divider().opacity(0.5)
                    detailScrollArea
                }
            }
        }
        .background { MCCanvasBackdrop(tone: .neutral) }
        .accessibilityIdentifier("studio.settings")
    }

    private var categorySidebar: some View {
        VStack(alignment: .leading, spacing: MCSpacing.xxSmall) {
            ForEach(StudioSettingsCategory.allCases) { category in
                let isSelected = activeCategory.wrappedValue == category
                Button {
                    withAnimation(.snappy(duration: 0.18)) {
                        activeCategory.wrappedValue = category
                    }
                } label: {
                    HStack(spacing: MCSpacing.small) {
                        Image(systemName: category.systemImage)
                            .frame(width: 18)
                        Text(LocalizedStringKey(category.titleKey))
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        if category == .updates, updaterViewModel?.availableGitHubRelease != nil {
                            Circle()
                                .fill(Color.accentColor)
                                .frame(width: 6, height: 6)
                        }
                    }
                    .font(.callout.weight(isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, MCSpacing.small)
                    .padding(.vertical, MCSpacing.xSmall)
                    .background(
                        RoundedRectangle(cornerRadius: MCRadius.control, style: .continuous)
                            .fill(isSelected ? Color.accentColor.opacity(0.14) : Color.clear)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
                .accessibilityIdentifier("settings.category.\(category.rawValue)")
            }
            Spacer(minLength: 0)
        }
        .padding(MCSpacing.medium)
    }

    private var compactCategoryBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: MCSpacing.xxSmall) {
                ForEach(StudioSettingsCategory.allCases) { category in
                    let isSelected = activeCategory.wrappedValue == category
                    Button {
                        withAnimation(.snappy(duration: 0.18)) {
                            activeCategory.wrappedValue = category
                        }
                    } label: {
                        Label(LocalizedStringKey(category.titleKey), systemImage: category.systemImage)
                            .font(.caption.weight(isSelected ? .semibold : .regular))
                            .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                            .padding(.horizontal, MCSpacing.small)
                            .padding(.vertical, MCSpacing.xSmall)
                            .background(
                                Capsule().fill(isSelected ? Color.accentColor.opacity(0.14) : Color.clear)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, MCSpacing.large)
            .padding(.vertical, MCSpacing.small)
        }
    }

    private var detailScrollArea: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: MCSpacing.large) {
                let current = activeCategory.wrappedValue
                MCSectionHeader(titleKey: current.titleKey, systemImage: current.systemImage)
                categoryContent(current)
            }
            .padding(MCSpacing.xLarge)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollEdgeEffectStyle(.soft, for: .top)
    }

    @ViewBuilder
    private func categoryContent(_ category: StudioSettingsCategory) -> some View {
        switch category {
        case .general:
            GeneralSettingsTab()
        case .apps:
            MCMasonryLayout(minColumnWidth: 340, spacing: MCSpacing.large) {
                InstallSettings()
                UninstallSettings()
            }
        case .sources:
            IPASourceSettings()
                .environment(storeVM)
        case .runtime:
            MCRuntimeSettingsTab()
        case .security:
            KeyCoverSettings()
        case .mcp:
            MCPSettingsView()
        case .updates:
            if let updaterViewModel {
                UpdateSettings(updaterViewModel: updaterViewModel)
            } else {
                MCEmptyState(
                    systemImage: "arrow.down.circle",
                    titleKey: "preferences.tab.updates",
                    tone: .neutral
                )
            }
        }
    }
}

private struct GeneralSettingsTab: View {
    @AppStorage("showMenuBarExtra") private var showMenuBarExtra = true

    var body: some View {
        MCMasonryLayout(minColumnWidth: 340, spacing: MCSpacing.large) {
            MCSettingCard(titleKey: "settings.general.appearance", systemImage: "macwindow") {
                MCNoteRow("settings.general.glassNote", tone: .neutral, systemImage: "sparkles")
                MCRowDivider()
                MCToggleRow(titleKey: "settings.general.menuBarExtra", isOn: $showMenuBarExtra)
            }

            StudioGeneralSettingsSections()
        }
    }
}

private struct MCRuntimeSettingsTab: View {
    @Environment(MCContainerRuntimeCoordinator.self) private var runtime
    @Environment(\.locale) private var locale
    @AppStorage(AppDelegate.stopContainersOnQuitKey) private var stopContainersOnQuit = true
    @State private var report: MCHostPreflightReport?
    @State private var showPreflightInspector = false

    var body: some View {
        MCMasonryLayout(minColumnWidth: 340, spacing: MCSpacing.large) {
            MCSettingCard(titleKey: "runtime.preflight.title", systemImage: "checkmark.shield.fill") {
                MCSettingRow("runtime.engine.catalyst.title") {
                    Text("runtime.engine.catalyst.badge")
                        .fontWeight(.medium)
                        .foregroundStyle(.green)
                }
                MCRowDivider()
                MCSettingRow("runtime.preflight.researchGuests") {
                    if let report {
                        Text(LocalizedStringKey(report.researchGuestsAllowed ? "state.enabled" : "state.disabled"))
                            .fontWeight(.medium)
                            .foregroundStyle(report.researchGuestsAllowed ? .green : .orange)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                }
                MCRowDivider()
                MCSettingRow("runtime.preflight.vphoneBundle") {
                    if let report {
                        Text(
                            verbatim: report.bundle?.bundlePath
                                ?? MCLocalizer.localized("runtime.preflight.bundleMissing", locale: locale)
                        )
                        .font(MCTypography.captionMono)
                        .foregroundStyle(report.bundle != nil ? Color.primary : Color.orange)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                }
                MCRowDivider()
                HStack(spacing: MCSpacing.small) {
                    Button("runtime.preflight.openInspector") {
                        showPreflightInspector = true
                    }
                    .buttonStyle(.mcProminent)

                    Button("containers.toolchain.selectBundle") {
                        chooseBundle()
                    }
                    .buttonStyle(.mcSecondary)

                    Button("containers.cli.copyCommand") {
                        runtime.cliSymlinkCommand.copyToClipBoard()
                    }
                    .buttonStyle(.mcSecondary)
                }
                .padding(.top, MCSpacing.xSmall)
            }

            MCSettingCard(
                titleKey: "containers.tab.containers",
                subtitleKey: "settings.runtime.stopContainersOnQuit.note",
                systemImage: "shippingbox.fill"
            ) {
                MCToggleRow(titleKey: "settings.runtime.stopContainersOnQuit", isOn: $stopContainersOnQuit)
            }
        }
        .task(id: showPreflightInspector) {
            let service = MCHostPreflightService()
            report = await service.check(runCLIPreflight: false)
        }
        .sheet(isPresented: $showPreflightInspector) {
            MCHostPreflightView(isPresented: $showPreflightInspector)
        }
    }

    private func chooseBundle() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.bundle, .unixExecutable]
        if panel.runModal() == .OK, let url = panel.url {
            Task {
                await runtime.selectBundle(at: url)
                let service = MCHostPreflightService()
                report = await service.check(runCLIPreflight: false)
            }
        }
    }
}
