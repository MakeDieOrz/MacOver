//
//  StudioStoreView.swift
//  PlayCover
//
//  IPA Store & Sources: catalog telemetry, keyboard-first filter bar, dense catalog list.
//

import SwiftUI

enum StudioStoreScope: String, CaseIterable {
    case all
    case notInstalled
    case installed
    case updates

    var titleKey: String { "studio.store.scope.\(rawValue)" }
}

/// Install state of a catalog entry relative to the local library.
enum StudioCatalogState {
    case notInstalled
    case older
    case same
    case newer

    init(entry: SourceAppsData, installed: PlayApp?) {
        guard let installed else {
            self = .notInstalled
            return
        }
        switch entry.version.compare(installed.info.bundleVersion, options: .numeric) {
        case .orderedAscending: self = .older
        case .orderedSame: self = .same
        case .orderedDescending: self = .newer
        }
    }

    var titleKey: String {
        switch self {
        case .notInstalled: return "studio.store.state.notInstalled"
        case .older: return "ipaLibrary.version.older"
        case .same: return "ipaLibrary.version.same"
        case .newer: return "ipaLibrary.version.newer"
        }
    }

    var tone: MCTone {
        switch self {
        case .notInstalled: return .neutral
        case .older: return .caution
        case .same: return .positive
        case .newer: return .info
        }
    }

    func matches(_ scope: StudioStoreScope) -> Bool {
        switch scope {
        case .all: return true
        case .notInstalled: return self == .notInstalled
        case .installed: return self != .notInstalled
        case .updates: return self == .newer
        }
    }
}

struct StudioStoreView: View {
    @Environment(PlayCoverDependencies.self) private var dependencies
    @Environment(StoreVM.self) private var storeVM
    @Environment(AppsVM.self) private var appsVM
    @Environment(DownloadVM.self) private var downloadVM
    @Environment(URLObservable.self) private var urlObserved
    @Environment(AppNavigationState.self) private var navState

    let sourceID: UUID?

    @State private var scope = StudioStoreScope.all.rawValue
    @State private var addSourcePresented = false
    @State private var isConnected: Bool?

    private var activeSource: SourceJSON? {
        guard let sourceID else { return nil }
        return storeVM.getEnabledSources().first(where: { $0.id == sourceID })
    }

    private var baseApps: [SourceAppsData] {
        activeSource?.data ?? storeVM.sourcesApps
    }

    private var hasEnabledConfiguredSources: Bool {
        storeVM.sourcesList.contains(where: \.isEnabled)
    }

    private var isResolvingSources: Bool {
        if let sourceID {
            return storeVM.sourcesList.contains { $0.id == sourceID && $0.isEnabled && $0.status == .checking }
        }
        return storeVM.sourcesList.contains { $0.isEnabled && $0.status == .checking }
    }

    private var isInitialLoading: Bool {
        if isConnected == nil {
            return true
        }
        return isConnected == true && hasEnabledConfiguredSources && baseApps.isEmpty && isResolvingSources
    }

    private var installedByBundleID: [String: PlayApp] {
        var map: [String: PlayApp] = [:]
        map.reserveCapacity(appsVM.apps.count)
        for app in appsVM.apps {
            let bid = app.info.bundleIdentifier
            if !bid.isEmpty, map[bid] == nil {
                map[bid] = app
            }
        }
        return map
    }

    private func state(for entry: SourceAppsData, installedByID: [String: PlayApp]) -> StudioCatalogState {
        StudioCatalogState(entry: entry, installed: installedByID[entry.bundleID])
    }

    private struct StoreCatalogSummary {
        let chips: [MCFilterChip]
        let installedCount: Int
        let updatesCount: Int
        let visibleEntries: [(entry: SourceAppsData, state: StudioCatalogState)]
    }

    private func computeSummary(installedByID: [String: PlayApp]) -> StoreCatalogSummary {
        let query = navState.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedScope = StudioStoreScope(rawValue: scope) ?? .all
        var notInstalledCount = 0
        var installedCount = 0
        var updatesCount = 0
        var visibleEntries: [(entry: SourceAppsData, state: StudioCatalogState)] = []
        let sources = baseApps
        visibleEntries.reserveCapacity(sources.count)

        for entry in sources {
            let catState = state(for: entry, installedByID: installedByID)
            if catState == .notInstalled {
                notInstalledCount += 1
            } else {
                installedCount += 1
                if catState == .newer {
                    updatesCount += 1
                }
            }
            if catState.matches(resolvedScope),
               query.isEmpty
               || entry.name.localizedCaseInsensitiveContains(query)
               || entry.bundleID.localizedCaseInsensitiveContains(query) {
                visibleEntries.append((entry, catState))
            }
        }

        let scopeCounts: [StudioStoreScope: Int] = [
            .all: sources.count,
            .notInstalled: notInstalledCount,
            .installed: installedCount,
            .updates: updatesCount
        ]
        let chipList = StudioStoreScope.allCases.map { item in
            MCFilterChip(
                id: item.rawValue,
                titleKey: item.titleKey,
                count: scopeCounts[item, default: 0]
            )
        }
        return StoreCatalogSummary(
            chips: chipList,
            installedCount: installedCount,
            updatesCount: updatesCount,
            visibleEntries: visibleEntries
        )
    }

    var body: some View {
        @Bindable var navState = navState
        let installedMap = installedByBundleID
        let summary = computeSummary(installedByID: installedMap)
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: MCSpacing.medium) {
                telemetryStrip(installed: summary.installedCount, updates: summary.updatesCount)
                MCCommandSearchBar(
                    text: $navState.searchText,
                    promptKey: "studio.store.searchPrompt",
                    chips: summary.chips,
                    selection: $scope
                ) {
                    Button {
                        addSourcePresented = true
                    } label: {
                        Label("studio.store.sources.manage", systemImage: "shippingbox")
                    }
                    .popover(isPresented: $addSourcePresented, arrowEdge: .bottom) {
                        StudioSourceManagerPopover(isPresented: $addSourcePresented)
                            .environment(storeVM)
                            .environment(urlObserved)
                    }
                    Button {
                        Task { await checkConnectivity(resolveSources: true) }
                    } label: {
                        Label("playapp.refreshSources", systemImage: "arrow.clockwise")
                    }
                    .labelStyle(.iconOnly)
                    .help("playapp.refreshSources")
                }
            }
            .padding(.horizontal, MCSpacing.xLarge)
            .padding(.vertical, MCSpacing.medium)
            Divider().opacity(0.5)
            content(visibleEntries: summary.visibleEntries, installedByID: installedMap)
        }
        .background { MCCanvasBackdrop(tone: .info) }
        .task { await checkConnectivity(resolveSources: false) }
        .onChange(of: urlObserved.type) {
            if urlObserved.type == .source { addSourcePresented = true }
        }
        .onAppear {
            if urlObserved.type == .source { addSourcePresented = true }
        }
    }

    private func telemetryStrip(installed: Int, updates: Int) -> some View {
        let enabled = storeVM.sourcesList.filter(\.isEnabled).count
        let columns = [GridItem(.adaptive(minimum: 140), spacing: MCSpacing.small)]
        return LazyVGrid(columns: columns, spacing: MCSpacing.small) {
            MCTelemetryTile(metric: MCMetric(
                id: "sources", titleKey: "studio.store.metric.sources", value: "\(enabled)",
                unit: "/\(storeVM.sourcesList.count)", tone: .info, systemImage: "shippingbox"
            ))
            MCTelemetryTile(metric: MCMetric(
                id: "catalog", titleKey: "studio.store.metric.catalog", value: "\(baseApps.count)",
                tone: .accent, systemImage: "square.stack.3d.up"
            ))
            MCTelemetryTile(metric: MCMetric(
                id: "installed", titleKey: "studio.store.metric.installed", value: "\(installed)",
                tone: .positive, systemImage: "checkmark.circle"
            ))
            MCTelemetryTile(metric: MCMetric(
                id: "updates", titleKey: "studio.store.metric.updates", value: "\(updates)",
                tone: updates > 0 ? .info : .neutral, systemImage: "arrow.up.circle"
            ))
        }
    }

    @ViewBuilder
    private func content(
        visibleEntries: [(entry: SourceAppsData, state: StudioCatalogState)],
        installedByID: [String: PlayApp]
    ) -> some View {
        if isInitialLoading {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if isConnected == false {
            MCEmptyState(
                systemImage: "wifi.slash",
                titleKey: "ipaLibrary.noNetworkConnection.toast",
                messageKey: "ipaLibrary.noNetworkConnection.required",
                tone: .caution
            ) {
                Button("button.Reload") { Task { await checkConnectivity(resolveSources: true) } }
                    .buttonStyle(.mcProminent)
            }
        } else if !hasEnabledConfiguredSources && storeVM.getEnabledSources().isEmpty {
            MCEmptyState(
                systemImage: "tray",
                titleKey: "ipaLibrary.noSources.title",
                messageKey: "ipaLibrary.noSources.subtitle"
            ) {
                Button("ipaLibrary.noSources.button") { addSourcePresented = true }
                    .buttonStyle(.mcProminent)
            }
        } else if baseApps.isEmpty {
            MCEmptyState(
                systemImage: "tray",
                titleKey: "ipaLibrary.noSources.title",
                messageKey: "ipaLibrary.noSources.subtitle"
            ) {
                HStack(spacing: MCSpacing.small) {
                    Button("button.Reload") { Task { await checkConnectivity(resolveSources: true) } }
                        .buttonStyle(.mcProminent)
                    Button("studio.store.sources.manage") { addSourcePresented = true }
                        .buttonStyle(.mcSecondary)
                }
            }
        } else if visibleEntries.isEmpty {
            MCEmptyState(
                systemImage: "line.3.horizontal.decrease.circle",
                titleKey: "studio.library.noMatches.title",
                messageKey: "studio.library.noMatches.message",
                tone: .neutral
            )
        } else {
            ScrollView {
                LazyVStack(spacing: MCSpacing.xxSmall) {
                    ForEach(visibleEntries, id: \.entry) { item in
                        StudioCatalogRow(
                            entry: item.entry,
                            state: item.state,
                            isSelected: navState.selectedStoreApp == item.entry,
                            onSelect: { navState.selectedStoreApp = item.entry },
                            onDownload: {
                                startDownload(
                                    for: item.entry,
                                    catalogState: item.state,
                                    installedByID: installedByID
                                )
                            }
                        )
                    }
                }
                .padding(.horizontal, MCSpacing.large)
                .padding(.vertical, MCSpacing.medium)
            }
            .scrollEdgeEffectStyle(.soft, for: .top)
        }
    }

    private func checkConnectivity(resolveSources: Bool) async {
        if ProcessInfo.isRunningUnitTests {
            isConnected = true
            return
        }
        let connected = await NetworkVM.isConnectedToNetworkAsync()
        isConnected = connected
        if connected && resolveSources {
            storeVM.resolveSources()
        }
    }

    private func startDownload(
        for entry: SourceAppsData,
        catalogState: StudioCatalogState? = nil,
        installedByID: [String: PlayApp]? = nil
    ) {
        guard let url = URL(string: entry.link), url.isValidRemoteWebURL() else { return }
        guard !downloadVM.inProgress else {
            PlayCoverDiagnostics.reportError(PlayCoverError.waitDownload)
            return
        }
        let resolvedState = catalogState ?? state(for: entry, installedByID: installedByID ?? installedByBundleID)
        let warning: String? = resolvedState == .notInstalled ? nil : resolvedState.titleKey
        let deps = dependencies
        Task {
            let resolvedURL = await RedirectHandler.resolveDirectDownloadURL(for: url)
            await MainActor.run {
                DownloadApp(url: resolvedURL, app: entry, warning: warning, dependencies: deps).start()
            }
        }
    }
}

private struct StudioCatalogRow: View {
    @Environment(DownloadVM.self) private var downloadVM
    @Environment(PlayCoverDependencies.self) private var dependencies

    let entry: SourceAppsData
    let state: StudioCatalogState
    let isSelected: Bool
    let onSelect: () -> Void
    let onDownload: () -> Void

    @State private var isHovered = false

    private var isDownloading: Bool {
        downloadVM.inProgress && downloadVM.storeAppData == entry
    }

    var body: some View {
        HStack(spacing: MCSpacing.medium) {
            StoreAppIconView(app: entry, size: 32, cornerRadius: 8)
            VStack(alignment: .leading, spacing: 1) {
                Text(entry.name)
                    .fontWeight(.medium)
                    .lineLimit(1)
                Text(verbatim: entry.bundleID)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: MCSpacing.small)
            if isDownloading {
                MCMeterBar(value: downloadVM.progress, tone: .accent).frame(width: 64)
            }
            Text(verbatim: entry.version)
                .font(MCTypography.tabular)
                .foregroundStyle(.secondary)
                .frame(minWidth: 48, alignment: .trailing)
            MCStatusPill(state.titleKey, tone: state.tone, compact: true)
            Button(action: onDownload) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.title3)
                    .foregroundStyle(Color.accentColor)
            }
            .buttonStyle(.plain)
            .disabled(downloadVM.inProgress)
            .help("store.downloadInstall")
            .accessibilityLabel(Text("store.downloadInstall"))
        }
        .padding(.horizontal, MCSpacing.medium)
        .padding(.vertical, MCSpacing.small)
        .background(
            RoundedRectangle(cornerRadius: MCRadius.control, style: .continuous)
                .fill(isSelected ? Color.accentColor.opacity(0.14) : (isHovered ? Color.primary.opacity(0.05) : .clear))
        )
        .contentShape(RoundedRectangle(cornerRadius: MCRadius.control, style: .continuous))
        .onHover { isHovered = $0 }
        .gesture(TapGesture(count: 2).onEnded {
            onSelect()
            onDownload()
        })
        .simultaneousGesture(TapGesture().onEnded { onSelect() })
        .contextMenu {
            Button("store.downloadInstall", systemImage: "arrow.down.circle") { onDownload() }
                .disabled(downloadVM.inProgress)
            Divider()
            Button("action.copy", systemImage: "doc.on.doc") {
                entry.bundleID.copyToClipBoard()
                dependencies.toastVM.showToast(
                    toastType: .notice,
                    toastDetails: "\(NSLocalizedString("action.copy", comment: "")): \(entry.bundleID)"
                )
            }
            if let lookupURL = URL(string: entry.itunesLookup),
               lookupURL.isValidRemoteWebURL(requireHTTPS: true) {
                Button("ipaLibrary.info.itunes", systemImage: "arrow.up.right.square") {
                    NSWorkspace.shared.open(lookupURL)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(entry.name))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }
}
