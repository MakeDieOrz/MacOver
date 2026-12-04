//
//  StudioLibraryView.swift
//  PlayCover
//
//  1.1 App Library: command/filter bar, pinned running rack, Card Grid or Telemetry Table.
//

import SwiftUI

struct StudioLibraryView: View {
    @Environment(AppsVM.self) private var appsVM
    @Environment(AppNavigationState.self) private var navState

    @Bindable var shell: StudioShellState

    @State private var clearPrefsApp: PlayApp?
    @State private var clearPlayChainApp: PlayApp?

    private let gridColumns = [GridItem(.adaptive(minimum: 208, maximum: 280), spacing: MCSpacing.medium)]

    private var scopedApps: [PlayApp] {
        appsVM.filteredApps.filter { shell.resolvedScope.includes($0) }
    }

    private var chips: [MCFilterChip] {
        StudioLibraryScope.allCases.map { scope in
            MCFilterChip(
                id: scope.rawValue,
                titleKey: scope.titleKey,
                systemImage: scope.systemImage,
                count: appsVM.filteredApps.filter { scope.includes($0) }.count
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
            .padding(.horizontal, MCSpacing.xLarge)
            .padding(.vertical, MCSpacing.medium)

            Divider().opacity(0.5)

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
        if appsVM.updatingApps && appsVM.apps.isEmpty {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if appsVM.apps.isEmpty {
            MCEmptyState(
                systemImage: "square.and.arrow.down.on.square",
                titleKey: "playapp.noSources.title",
                messageKey: "studio.library.empty.message"
            ) {
                Button("playapp.importIPA") {
                    navState.pendingImportIPATrigger = UUID()
                }
                .buttonStyle(.borderedProminent)
            }
        } else if scopedApps.isEmpty {
            MCEmptyState(
                systemImage: "line.3.horizontal.decrease.circle",
                titleKey: "studio.library.noMatches.title",
                messageKey: "studio.library.noMatches.message",
                tone: .neutral
            )
        } else if shell.libraryLayout == .telemetry {
            StudioTelemetryTable(
                apps: scopedApps,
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
}
