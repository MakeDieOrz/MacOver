//
//  StudioLibraryView.swift
//  PlayCover
//
//  1.1 App Library: command/filter bar, pinned running rack, Card Grid or Telemetry Table.
//

import MacOverVPhone
import SwiftUI

struct StudioLibraryView: View {
    @Environment(AppsVM.self) private var appsVM
    @Environment(AppNavigationState.self) private var navState
    @Environment(MCContainerRuntimeCoordinator.self) private var containerRuntime

    @Bindable var shell: StudioShellState

    @State private var clearPrefsApp: PlayApp?
    @State private var clearPlayChainApp: PlayApp?

    private let gridColumns = [GridItem(.adaptive(minimum: 208, maximum: 280), spacing: MCSpacing.medium)]

    private var scopedApps: [PlayApp] {
        appsVM.filteredApps.filter { shell.resolvedScope.includes($0) }
    }

    private var filteredContainerApps: [MCInstalledContainerAppRecord] {
        let query = navState.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            return containerRuntime.installedApps
        }
        return containerRuntime.installedApps.filter { app in
            app.name.localizedCaseInsensitiveContains(query)
                || app.bundleIdentifier.localizedCaseInsensitiveContains(query)
                || app.containerName.localizedCaseInsensitiveContains(query)
        }
    }

    private var scopedContainerApps: [MCInstalledContainerAppRecord] {
        filteredContainerApps.filter { app in
            shell.resolvedScope.includesContainerApp(app, container: containerRuntime.container(for: app))
        }
    }

    private var visibleScopes: [StudioLibraryScope] {
        let showRuntimeScopes = containerRuntime.isVPhoneInstalled || !containerRuntime.installedApps.isEmpty
        if showRuntimeScopes {
            return StudioLibraryScope.allCases
        }
        return StudioLibraryScope.allCases.filter { $0 != .container && $0 != .native }
    }

    private var chips: [MCFilterChip] {
        visibleScopes.map { scope in
            let nativeCount = appsVM.filteredApps.filter { scope.includes($0) }.count
            let containerCount = filteredContainerApps.filter { app in
                scope.includesContainerApp(app, container: containerRuntime.container(for: app))
            }.count
            return MCFilterChip(
                id: scope.rawValue,
                titleKey: scope.titleKey,
                systemImage: scope.systemImage,
                count: nativeCount + containerCount
            )
        }
    }

    var body: some View {
        @Bindable var navState = navState
        VStack(spacing: 0) {
            MCCommandSearchBar(
                text: $navState.searchText,
                promptKey: "studio.library.searchPrompt",
                chips: chips,
                selection: $shell.libraryScope
            ) {
                HStack(spacing: MCSpacing.small) {
                    if containerRuntime.isVPhoneInstalled {
                        Button {
                            navState.pendingImportIPATrigger = UUID()
                        } label: {
                            Label("studio.library.importNative", systemImage: "plus.app")
                        }
                        .buttonStyle(.mcSecondary)

                        Button {
                            navState.isInstallContainerIPASheetShown = true
                        } label: {
                            Label("studio.library.installToContainer", systemImage: "shippingbox.fill")
                        }
                        .buttonStyle(.mcProminent)
                    } else {
                        Button {
                            navState.pendingImportIPATrigger = UUID()
                        } label: {
                            Label("playapp.importIPA", systemImage: "plus.app")
                        }
                        .buttonStyle(.mcProminent)
                    }

                    Picker("sidebar.layoutPicker", selection: $shell.libraryLayout) {
                        Label("studio.library.layout.cards", systemImage: "square.grid.2x2")
                            .tag(StudioLibraryLayout.cards)
                        Label("studio.library.layout.telemetry", systemImage: "tablecells")
                            .tag(StudioLibraryLayout.telemetry)
                    }
                    .pickerStyle(.segmented)
                    .labelStyle(.iconOnly)
                    .labelsHidden()
                    .fixedSize()
                }
            }
            .padding(.horizontal, MCSpacing.xLarge)
            .padding(.vertical, MCSpacing.medium)

            Divider().opacity(0.5)

            if containerRuntime.isBusy, let busyAction = containerRuntime.busyAction {
                HStack(spacing: MCSpacing.small) {
                    ProgressView().controlSize(.small)
                    Text(verbatim: busyAction)
                        .font(MCTypography.caption)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, MCSpacing.xLarge)
                .padding(.vertical, MCSpacing.xSmall)
                .background(Color.accentColor.opacity(0.08))
            } else if let error = containerRuntime.lastError, !error.isEmpty {
                HStack(spacing: MCSpacing.small) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                    Text(verbatim: error)
                        .font(MCTypography.caption)
                        .lineLimit(2)
                    Spacer(minLength: 0)
                    Button("button.Dismiss") {
                        containerRuntime.lastError = nil
                    }
                    .buttonStyle(.plain)
                    .font(MCTypography.caption)
                }
                .padding(.horizontal, MCSpacing.xLarge)
                .padding(.vertical, MCSpacing.xSmall)
                .background(Color.red.opacity(0.10))
            }

            content
        }
        .background { MCCanvasBackdrop() }
        .onChange(of: navState.searchText) { _, newQuery in
            appsVM.searchText = newQuery
            appsVM.applyFilter()
        }
        .onAppear {
            appsVM.searchText = navState.searchText
            appsVM.applyFilter()
            normalizeLibraryScopeIfNeeded()
        }
        .onChange(of: containerRuntime.isVPhoneInstalled) { _, _ in
            normalizeLibraryScopeIfNeeded()
        }
        .onChange(of: containerRuntime.installedApps.isEmpty) { _, _ in
            normalizeLibraryScopeIfNeeded()
        }
        .alert("alert.app.preferences", isPresented: Binding(
            get: { clearPrefsApp != nil },
            set: { if !$0 { clearPrefsApp = nil } }
        )) {
            Button("button.Proceed", role: .destructive) {
                if let target = clearPrefsApp, !target.isRunning, !target.isBusy {
                    Task.detached(priority: .userInitiated) {
                        target.deletePreferences()
                    }
                }
                clearPrefsApp = nil
            }
            Button("button.Cancel", role: .cancel) { clearPrefsApp = nil }
        }
        .alert("alert.app.clearPlayChain", isPresented: Binding(
            get: { clearPlayChainApp != nil },
            set: { if !$0 { clearPlayChainApp = nil } }
        )) {
            Button("button.Proceed", role: .destructive) {
                if let target = clearPlayChainApp, !target.isRunning, !target.isBusy {
                    let bundleID = target.info.bundleIdentifier
                    Task.detached(priority: .userInitiated) {
                        target.clearPlayChain()
                        StudioMaintenanceController.removeResidualPlayChainArtifacts(for: bundleID)
                    }
                }
                clearPlayChainApp = nil
            }
            Button("button.Cancel", role: .cancel) { clearPlayChainApp = nil }
        }
    }

    @ViewBuilder
    private var content: some View {
        if appsVM.updatingApps && appsVM.apps.isEmpty && containerRuntime.installedApps.isEmpty {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if appsVM.apps.isEmpty && containerRuntime.installedApps.isEmpty {
            MCEmptyState(
                systemImage: "square.and.arrow.down.on.square",
                titleKey: "playapp.noSources.title",
                messageKey: "studio.library.empty.message"
            ) {
                if containerRuntime.isVPhoneInstalled {
                    HStack(spacing: MCSpacing.small) {
                        Button {
                            navState.isInstallContainerIPASheetShown = true
                        } label: {
                            Label("studio.library.installToContainer", systemImage: "shippingbox.fill")
                        }
                        .buttonStyle(.borderedProminent)

                        Button {
                            navState.pendingImportIPATrigger = UUID()
                        } label: {
                            Label("studio.library.importNative", systemImage: "plus.app")
                        }
                        .buttonStyle(.bordered)
                    }
                } else {
                    Button {
                        navState.pendingImportIPATrigger = UUID()
                    } label: {
                        Label("playapp.importIPA", systemImage: "plus.app")
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        } else if scopedApps.isEmpty && scopedContainerApps.isEmpty {
            MCEmptyState(
                systemImage: "line.3.horizontal.decrease.circle",
                titleKey: "studio.library.noMatches.title",
                messageKey: "studio.library.noMatches.message",
                tone: .neutral
            )
        } else if shell.libraryLayout == .telemetry {
            StudioTelemetryTable(
                apps: scopedApps,
                containerApps: scopedContainerApps,
                shell: shell,
                onClearPreferences: { clearPrefsApp = $0 },
                onClearPlayChain: { clearPlayChainApp = $0 }
            )
        } else {
            cardGrid
        }
    }

    private var cardGrid: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: MCSpacing.large) {
                    if shell.resolvedScope == .all, appsVM.apps.contains(where: { $0.isRunning || $0.isBusy }) {
                        VStack(alignment: .leading, spacing: MCSpacing.small) {
                            MCSectionHeader(titleKey: "studio.library.pinnedRunning", systemImage: "pin.fill")
                            StudioRunningAppsRack(shell: shell, showsEmptyState: false)
                        }
                    }
                    LazyVGrid(columns: gridColumns, spacing: MCSpacing.medium) {
                        ForEach(scopedContainerApps) { app in
                            StudioContainerAppCard(
                                app: app,
                                container: containerRuntime.container(for: app),
                                shell: shell
                            )
                            .id(app.id)
                        }
                        ForEach(scopedApps) { app in
                            StudioAppCard(
                                app: app,
                                isSelected: navState.selectedAppID == app.id,
                                shell: shell,
                                onClearPreferences: { clearPrefsApp = $0 },
                                onClearPlayChain: { clearPlayChainApp = $0 }
                            )
                            .id(app.id)
                        }
                    }
                    .animation(.snappy(duration: 0.24), value: scopedApps.map(\.id))
                }
                .padding(MCSpacing.xLarge)
            }
            .scrollEdgeEffectStyle(.soft, for: .top)
            .contentShape(Rectangle())
            .onTapGesture { navState.selectedAppID = nil }
            .onChange(of: navState.selectedAppID) { _, newID in
                guard let newID else { return }
                withAnimation(.snappy(duration: 0.2)) {
                    proxy.scrollTo(newID, anchor: .center)
                }
            }
        }
    }

    private func normalizeLibraryScopeIfNeeded() {
        let shouldHideRuntimeScopes = !containerRuntime.isVPhoneInstalled && containerRuntime.installedApps.isEmpty
        if shouldHideRuntimeScopes && (shell.resolvedScope == .container || shell.resolvedScope == .native) {
            shell.libraryScope = StudioLibraryScope.all.rawValue
        }
    }
}
