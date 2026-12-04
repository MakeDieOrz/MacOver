//
//  StudioInfoTab.swift
//  PlayCover
//
//  Info: bundle facts, category (re-signs), file actions, maintenance and danger zone.
//

import SwiftUI

struct StudioInfoTab: View {
    @Environment(PlayCoverDependencies.self) private var dependencies
    @Environment(AppNavigationState.self) private var navState
    @Environment(\.locale) private var locale

    let context: MCStageContext

    @State private var category: LSApplicationCategoryType?
    @State private var showClearPreferences = false
    @State private var showClearPlayChain = false

    private var app: PlayApp { context.app }
    private var isActiveOrBusy: Bool { app.isRunning || app.isBusy }
    private var blockingTask: StudioBlockingTask { context.blockingTask.wrappedValue }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: MCSpacing.medium) {
                if isActiveOrBusy {
                    MCNoteRow(text: Text("config.runningLock.infoNote"), tone: .caution) {
                        if app.isRunning {
                            Button("action.quit", role: .destructive) {
                                Task { await app.terminate() }
                            }
                            .controlSize(.small)
                        }
                    }
                    .padding(.horizontal, MCSpacing.medium)
                    .mcSurface(.flat, tone: .caution, cornerRadius: MCRadius.control)
                }
                MCMasonryLayout(minColumnWidth: 340) {
                    factsCard
                    categoryCard
                    maintenanceCard
                    dangerCard
                }
            }
            .padding(MCSpacing.xLarge)
        }
        .scrollEdgeEffectStyle(.soft, for: .top)
        .onAppear { category = app.info.applicationCategoryType }
        .alert("alert.app.preferences", isPresented: $showClearPreferences) {
            Button("button.Proceed", role: .destructive) {
                guard !isActiveOrBusy else { return }
                let targetApp = app
                Task.detached(priority: .userInitiated) {
                    targetApp.deletePreferences()
                }
            }
            Button("button.Cancel", role: .cancel) {}
        }
        .alert("alert.app.clearPlayChain", isPresented: $showClearPlayChain) {
            Button("button.Proceed", role: .destructive) {
                guard !isActiveOrBusy else { return }
                let targetApp = app
                let targetBundleID = app.info.bundleIdentifier
                Task.detached(priority: .userInitiated) {
                    targetApp.clearPlayChain()
                    StudioMaintenanceController.removeResidualPlayChainArtifacts(for: targetBundleID)
                }
            }
            Button("button.Cancel", role: .cancel) {}
        }
    }

    private var factsCard: some View {
        MCSettingCard(titleKey: "settings.tab.info", systemImage: "info.circle") {
            fact("settings.info.displayName", app.info.displayName)
            MCRowDivider()
            fact("settings.info.bundleName", app.info.bundleName)
            MCRowDivider()
            fact("settings.info.bundleIdentifier", app.info.bundleIdentifier, mono: true)
            MCRowDivider()
            fact("settings.info.bundleVersion", app.info.bundleVersion, mono: true)
            MCRowDivider()
            fact("settings.info.executableName", app.info.executableName, mono: true)
            MCRowDivider()
            fact("settings.info.minimumOSVersion", app.info.minimumOSVersion, mono: true)
            MCRowDivider()
            MCSettingRow(title: Text(verbatim: MCLocalizer.clean("settings.info.playTools", locale: locale))) {
                MCStatusPill(
                    app.hasPlayToolsCached ? "button.Yes" : "button.No",
                    tone: app.hasPlayToolsCached ? .positive : .caution,
                    compact: true
                )
            }
            MCRowDivider()
            fact("settings.info.url", app.info.url.relativePath, mono: true)
            MCRowDivider()
            fact(
                "settings.info.alias",
                PlayApp.aliasDirectory.appendingPathComponent(app.info.bundleIdentifier).path,
                mono: true
            )
        }
        .textSelection(.enabled)
    }

    private var categoryCard: some View {
        MCSettingCard(
            titleKey: "settings.applicationCategoryType",
            subtitleKey: "studio.info.categoryNote",
            systemImage: "tag"
        ) {
            MCSettingRow("settings.applicationCategoryType") {
                HStack(spacing: MCSpacing.xSmall) {
                    if blockingTask == .applicationCategoryType {
                        ProgressView().controlSize(.small)
                    }
                    Picker("settings.applicationCategoryType", selection: Binding(
                        get: { category ?? app.info.applicationCategoryType },
                        set: { applyCategory($0) }
                    )) {
                        ForEach(LSApplicationCategoryType.allCases, id: \.rawValue) { value in
                            Text(verbatim: value.localizedName).tag(value)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 200)
                }
            }
            .disabled(isActiveOrBusy || blockingTask != .none)
        }
    }

    private var maintenanceCard: some View {
        MCSettingCard(titleKey: "studio.info.maintenance", systemImage: "wrench.adjustable") {
            HStack(spacing: MCSpacing.small) {
                Button { app.openAppCache() } label: { Label("playapp.openCache", systemImage: "folder") }
                Button { app.showInFinder() } label: { Label("playapp.showInFinder", systemImage: "magnifyingglass") }
            }
            .buttonStyle(.mcSecondary)
            .padding(.vertical, MCSpacing.small)
            MCRowDivider()
            VStack(alignment: .leading, spacing: MCSpacing.small) {
                Button("playapp.clearCache") {
                    Task { await Uninstaller.clearCachePopup(app, dependencies: dependencies) }
                }
                Button("playapp.clearPreferences") { showClearPreferences = true }
                Button("playapp.clearPlayChain") { showClearPlayChain = true }
            }
            .buttonStyle(.mcSecondary)
            .disabled(isActiveOrBusy || blockingTask != .none)
            .padding(.top, MCSpacing.small)
        }
    }

    private var dangerCard: some View {
        MCSettingCard(
            titleKey: "studio.info.danger",
            subtitleKey: "studio.info.dangerNote",
            systemImage: "trash",
            tone: .critical
        ) {
            HStack {
                Spacer(minLength: 0)
                Button(role: .destructive) {
                    guard !isActiveOrBusy else { return }
                    Task {
                        if await Uninstaller.uninstallPopup(app, dependencies: dependencies) {
                            navState.closeConfiguration()
                        }
                    }
                } label: {
                    Label("playapp.delete", systemImage: "trash")
                }
                .buttonStyle(.mcProminent(tint: .red))
                .disabled(isActiveOrBusy || blockingTask != .none)
            }
        }
    }

    private func fact(_ key: String, _ value: String, mono: Bool = false) -> some View {
        MCSettingRow(title: Text(verbatim: MCLocalizer.clean(key, locale: locale))) {
            Text(verbatim: value)
                .font(mono ? MCTypography.captionMono : MCTypography.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .truncationMode(.middle)
                .multilineTextAlignment(.trailing)
                .help(value)
        }
    }

    private func applyCategory(_ newCategory: LSApplicationCategoryType) {
        guard app.info.applicationCategoryType != newCategory, !isActiveOrBusy else { return }
        category = newCategory
        context.blockingTask.wrappedValue = .applicationCategoryType
        app.info.applicationCategoryType = newCategory
        PlayApp.invalidateVerifiedBundleStamp(for: app.url)
        let executableURL = app.executable
        let bundleURL = app.url
        let blocking = context.blockingTask
        Task {
            do {
                try await Task.detached(priority: .userInitiated) {
                    try Shell.signApp(executableURL)
                    PlayApp.invalidateVerifiedBundleStamp(for: bundleURL)
                }.value
            } catch {
                PlayCoverDiagnostics.reportError(error)
            }
            blocking.wrappedValue = .none
        }
    }
}
