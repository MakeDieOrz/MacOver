//
//  StudioRootView.swift
//  PlayCover
//
//  The MacOver 1.1 "Studio" shell: glass navigation rail ▸ full-bleed canvas, with an
//  on-demand context drawer, a ⌘K command palette and an always-on Live Dock.
//

import SwiftUI

struct StudioRootView: View {
    @Environment(PlayCoverDependencies.self) private var dependencies
    @Environment(AppsVM.self) private var appsVM
    @Environment(AppNavigationState.self) private var navState

    @Bindable var shell: StudioShellState
    var registry: MCWorkspaceModuleRegistry = .shared
    var autoFetchOnAppear = true

    @State private var columnVisibility: NavigationSplitViewVisibility = .all

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            StudioRail(shell: shell, registry: registry)
                .navigationSplitViewColumnWidth(
                    min: MCStudioMetrics.railMinWidth,
                    ideal: MCStudioMetrics.railIdealWidth,
                    max: MCStudioMetrics.railMaxWidth
                )
        } detail: {
            GeometryReader { proxy in
                StudioCanvas(shell: shell, registry: registry, canvasWidth: proxy.size.width)
            }
            .navigationSplitViewColumnWidth(min: 560, ideal: 1000)
        }
        .toolbar { StudioCommandBar(shell: shell, registry: registry) }
        .toolbar(removing: .title)
        .navigationTitle(StudioLocation.title(shell: shell, navState: navState, appsVM: appsVM, registry: registry))
        .modifier(StudioShellChrome(shell: shell, autoFetchOnAppear: autoFetchOnAppear))
        .onAppear {
            guard !ProcessInfo.isRunningUnitTests else { return }
            Task { await dependencies.telemetryEngine.setUIVisible(true) }
        }
        .onDisappear {
            guard !ProcessInfo.isRunningUnitTests else { return }
            Task { await dependencies.telemetryEngine.setUIVisible(false) }
        }
        .frame(minWidth: 1024, minHeight: 600)
    }
}

/// Canvas host: detail content + floating/pinned drawer + palette overlay + Live Dock.
struct StudioCanvas: View {
    @Environment(PlayCoverDependencies.self) private var dependencies
    @Environment(AppsVM.self) private var appsVM
    @Environment(AppNavigationState.self) private var navState
    @Environment(\.locale) private var locale

    @Bindable var shell: StudioShellState
    let registry: MCWorkspaceModuleRegistry
    let canvasWidth: CGFloat

    @AppStorage(StudioWorkspaceSettingsKeys.hideDockWhenIdle) private var hideDockWhenIdle = false

    private var isCompact: Bool { canvasWidth < MCStudioMetrics.compactCanvasThreshold }
    private var canPinDrawer: Bool { canvasWidth >= MCStudioMetrics.drawerPinThreshold }

    private var drawerSubject: StudioDrawerSubject {
        StudioDrawerSubject.resolve(shell: shell, navState: navState, apps: appsVM.apps)
    }

    private var isDrawerVisible: Bool {
        navState.showInspector && drawerSubject != .none
    }

    private var isDrawerPinned: Bool {
        isDrawerVisible && shell.isDrawerPinned && canPinDrawer
    }

    private var dockItems: [MCDockItemDescriptor] {
        registry.visibleDockItems(for: dependencies)
    }

    private var dockReserve: CGFloat {
        if dockItems.isEmpty {
            return hideDockWhenIdle ? MCSpacing.small : MCStudioMetrics.dockIdleHeight + MCSpacing.large
        }
        return MCStudioMetrics.dockHeight + MCSpacing.large + (shell.isDockExpanded ? 150 : 0)
    }

    var body: some View {
        HStack(spacing: 0) {
            StudioCanvasContent(shell: shell, registry: registry)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    StudioLiveDockHost(shell: shell, items: dockItems, isCompact: isCompact)
                }
                .overlay(alignment: .topTrailing) {
                    if isDrawerVisible && !isDrawerPinned {
                        drawer
                            .frame(width: isCompact ? MCStudioMetrics.drawerCompactWidth : MCStudioMetrics.drawerWidth)
                            .padding(.top, MCSpacing.small)
                            .padding(.trailing, MCSpacing.medium)
                            .padding(.bottom, dockReserve)
                            .transition(.move(edge: .trailing).combined(with: .opacity))
                    }
                }
            if isDrawerPinned {
                drawer
                    .frame(width: MCStudioMetrics.drawerWidth)
                    .transition(.move(edge: .trailing))
            }
        }
        .animation(.snappy(duration: 0.24), value: isDrawerVisible)
        .animation(.snappy(duration: 0.24), value: isDrawerPinned)
        .overlay(alignment: .top) { paletteOverlay }
        .background { escapeHandler }
        .onAppear {
            navState.isDrawerAvailable = drawerSubject != .none
        }
        .onChange(of: drawerSubject) { _, newSubject in
            navState.isDrawerAvailable = newSubject != .none
        }
        .onChange(of: navState.selectedAppID) { _, newValue in
            if newValue != nil { navState.showInspector = true }
        }
        .onChange(of: navState.selectedStoreApp) { _, newValue in
            if newValue != nil { navState.showInspector = true }
        }
    }

    private var drawer: some View {
        MCContextDrawer(
            titleKey: drawerSubject.titleKey,
            isPinned: isDrawerPinned,
            canPin: canPinDrawer,
            onTogglePin: { shell.isDrawerPinned.toggle() },
            onClose: { navState.showInspector = false },
            content: { StudioContextDrawerContent(shell: shell, registry: registry, subject: drawerSubject) }
        )
    }

    @ViewBuilder
    private var paletteOverlay: some View {
        if shell.isPaletteShown {
            ZStack(alignment: .top) {
                Color.black.opacity(0.08)
                    .ignoresSafeArea()
                    .onTapGesture { shell.isPaletteShown = false }
                    .accessibilityHidden(true)
                MCCommandPalette(commands: paletteCommands, isPresented: $shell.isPaletteShown)
                    .padding(.top, MCSpacing.large)
                    .padding(.horizontal, MCSpacing.section)
            }
            .transition(.opacity)
        }
    }

    private var paletteCommands: [MCCommand] {
        let shell = shell
        let navState = navState
        return registry.commands(for: MCCommandContext(
            dependencies: dependencies,
            navState: navState,
            modules: registry.modules.filter(\.isNavigable),
            locale: locale,
            navigate: { shell.navigate(to: $0, navState: navState) },
            openApp: { shell.openWorkbench(for: $0, tabID: ConfigPane.overview.rawValue, navState: navState) },
            openSettings: { shell.navigate(to: .settings, navState: navState) }
        ))
    }

    @ViewBuilder
    private var escapeHandler: some View {
        if isDrawerVisible && !shell.isPaletteShown {
            Button("studio.drawer.close") { navState.showInspector = false }
                .keyboardShortcut(.cancelAction)
                .opacity(0)
                .accessibilityHidden(true)
        }
    }
}

/// The destination (or open workbench) rendered in the canvas.
struct StudioCanvasContent: View {
    @Environment(PlayCoverDependencies.self) private var dependencies
    @Environment(AppsVM.self) private var appsVM
    @Environment(AppNavigationState.self) private var navState
    @Environment(UpdaterViewModel.self) private var updaterViewModel: UpdaterViewModel?

    @Bindable var shell: StudioShellState
    let registry: MCWorkspaceModuleRegistry

    private var workbenchApp: PlayApp? {
        guard let targetID = navState.configTargetID else { return nil }
        return appsVM.apps.first(where: { $0.id == targetID })
    }

    var body: some View {
        if let app = workbenchApp {
            StudioAppStageView(app: app, settings: app.settings, shell: shell, registry: registry)
                .id(app.id)
        } else {
            switch shell.destination {
            case .overview:
                StudioCommandCenterView(shell: shell, registry: registry)
            case .library:
                StudioLibraryView(shell: shell)
            case .store(let sourceID):
                StudioStoreView(sourceID: sourceID)
                    .id(sourceID)
            case .module(let moduleID):
                moduleDetail(moduleID)
            case .settings:
                PlayCoverSettingsView(
                    updaterViewModel: updaterViewModel,
                    selectedCategory: $shell.settingsCategory
                )
            }
        }
    }

    @ViewBuilder
    private func moduleDetail(_ moduleID: String) -> some View {
        if let module = registry.module(id: moduleID), module.isNavigable {
            module.makeDetail(moduleContext)
                .id(moduleID)
        } else {
            MCEmptyState(
                systemImage: "puzzlepiece.extension",
                titleKey: "studio.module.unavailable.title",
                messageKey: "studio.module.unavailable.message",
                tone: .neutral
            )
        }
    }

    private var moduleContext: MCWorkspaceModuleContext {
        let shell = shell
        let navState = navState
        return MCWorkspaceModuleContext(
            dependencies: dependencies,
            navigate: { shell.navigate(to: $0, navState: navState) },
            openWorkbench: { app, tabID in shell.openWorkbench(for: app, tabID: tabID, navState: navState) }
        )
    }
}

/// Human-readable location used for the window title and the breadcrumb.
enum StudioLocation {
    static func destinationTitle(
        _ destination: MCWorkspaceDestination,
        storeVM: StoreVM? = nil,
        registry: MCWorkspaceModuleRegistry,
        locale: Locale = .current
    ) -> String {
        switch destination {
        case .overview:
            return MCLocalizer.localized("studio.sidebar.overview", locale: locale)
        case .library:
            return MCLocalizer.localized("sidebar.appLibrary", locale: locale)
        case .store(let sourceID):
            if let sourceID, let source = storeVM?.getEnabledSources().first(where: { $0.id == sourceID }) {
                return source.name
            }
            return MCLocalizer.localized("sidebar.ipaLibrary", locale: locale)
        case .module(let moduleID):
            let key = registry.module(id: moduleID)?.titleKey ?? "studio.module.unavailable.title"
            return MCLocalizer.localized(key, locale: locale)
        case .settings:
            return MCLocalizer.localized("studio.rail.settings", locale: locale)
        }
    }

    static func title(
        shell: StudioShellState,
        navState: AppNavigationState,
        appsVM: AppsVM,
        registry: MCWorkspaceModuleRegistry
    ) -> String {
        let base = destinationTitle(shell.destination, registry: registry)
        guard let targetID = navState.configTargetID,
              let app = appsVM.apps.first(where: { $0.id == targetID }) else {
            return base
        }
        return "\(base) › \(app.name)"
    }
}
