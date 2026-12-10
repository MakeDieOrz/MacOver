import AppKit
import Foundation
import MacOverVPhone
import PlayCoverCore
import PlayCoverMCP
import PlayCoverUI
import SwiftUI
import Testing
@testable import PlayCover

private struct StudioRenderSpec {
    let name: String
    let size: NSSize
    let appearance: NSAppearance.Name
    var delay: TimeInterval = 0.7
}

private struct StudioRenderResult {
    let width, height, uniqueColors: Int
    let windowWidth, backingScale: CGFloat
}

@MainActor
private final class StudioFixture {
    private static let suiteName = "app.makedie.MacOverCoreTests.StudioUI"

    let defaults: UserDefaults
    let deps: PlayCoverDependencies
    let navState = AppNavigationState()
    let updaterVM = UpdaterViewModel()
    let apps: [PlayApp]
    private let tempDir: URL
    private let bundleIDs: [String]

    init() throws {
        let defaults = try #require(UserDefaults(suiteName: Self.suiteName))
        defaults.removePersistentDomain(forName: Self.suiteName)
        self.defaults = defaults
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacOverStudioUI-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDir = dir
        let deps = PlayCoverDependencies(userDefaults: defaults, loadInitialData: false, configureDiagnostics: false)
        deps.appIntegrity.integrityOff = false
        deps.startupAlerts.activeAlert = nil
        deps.keyCoverObservable.isKeyCoverUnlockingPromptShown = false
        deps.toastVM.isShown = false
        self.deps = deps
        let specs: [(String, String, String, NSColor)] = [
            ("nebula", "Nebula Drift", "app.makedie.studiotest.nebula", .systemIndigo),
            ("harbor", "Harbor Tactics", "app.makedie.studiotest.harbor", .systemTeal),
            ("ember", "Ember Arena", "app.makedie.studiotest.ember", .systemOrange)
        ]
        bundleIDs = specs.map(\.2)
        apps = try specs.map { slug, name, bundleID, color in
            try Self.makeApp(slug: slug, name: name, bundleID: bundleID, color: color, dir: dir, deps: deps)
        }
        apps[0].settings.update { data in
            data.resolution = 2
            data.windowWidth = 1920
            data.windowHeight = 1080
            data.enableNetworkRules = true
        }
        apps[0].isRunning = true
        apps[1].hasPlayToolsCached = false
        apps[2].applySettingsSummary(
            strictEmulationMode: true,
            effectiveIOSDeviceModel: "iPad17,3",
            pixelBudgetRatio: 1.12
        )
        deps.appsVM.updatingApps = false
        deps.appsVM.apps = apps
        deps.appsVM.applyFilter()
    }

    func cleanup() {
        apps.forEach { $0.settings.flush() }
        for bundleID in bundleIDs {
            let settingsURL = AppSettings.appSettingsDir
                .appendingPathComponent(bundleID).appendingPathExtension("plist")
            try? FileManager.default.removeItem(at: settingsURL)
            try? FileManager.default.removeItem(at: Keymapping.keymappingDir.appendingPathComponent(bundleID))
        }
        try? FileManager.default.removeItem(at: tempDir)
        defaults.removePersistentDomain(forName: Self.suiteName)
    }

    func inject<Content: View>(_ content: Content) -> some View {
        content
            .environment(deps).environment(deps.installVM)
            .environment(deps.downloadVM).environment(deps.appsVM)
            .environment(deps.storeVM).environment(deps.toastVM)
            .environment(deps.appIntegrity).environment(deps.alertPresenter)
            .environment(deps.startupAlerts).environment(deps.keyCoverObservable)
            .environment(deps.keyCoverPreferences).environment(deps.installPreferences)
            .environment(deps.uninstallPreferences).environment(deps.urlObservable)
            .environment(deps.modifierKeyObserver).environment(deps.mitmCoordinator)
            .environment(deps.mcpCoordinator)
            .environment(deps.mcpPreferences)
            .environment(deps.mcpExtensionStore)
            .environment(deps.containerRuntime)
            .environment(updaterVM)
            .environment(navState)
            .environment(\.locale, Locale(identifier: "en"))
    }

    private static func makeApp(
        slug: String, name: String, bundleID: String, color: NSColor, dir: URL, deps: PlayCoverDependencies
    ) throws -> PlayApp {
        let appURL = dir.appendingPathComponent("\(slug).app", isDirectory: true)
        try FileManager.default.createDirectory(at: appURL, withIntermediateDirectories: true)
        let plist: [String: Any] = [
            "CFBundleDisplayName": name, "CFBundleName": name, "CFBundleIdentifier": bundleID,
            "CFBundleShortVersionString": "1.1.0", "CFBundleExecutable": slug,
            "MinimumOSVersion": "17.0", "CFBundleIconName": "AppIcon"
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
        try data.write(to: appURL.appendingPathComponent("Info.plist"))
        try makeIcon(color: color).write(to: appURL.appendingPathComponent("AppIcon.png"))
        return PlayApp(appUrl: appURL, dependencies: deps)
    }

    private static func makeIcon(color: NSColor) throws -> Data {
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 128, pixelsHigh: 128, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ), let context = NSGraphicsContext(bitmapImageRep: bitmap) else {
            throw NSError(domain: "StudioUITests", code: 1)
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        let bounds = NSRect(x: 0, y: 0, width: 128, height: 128)
        NSGradient(starting: color, ending: .white)?.draw(
            in: NSBezierPath(roundedRect: bounds, xRadius: 28, yRadius: 28), angle: -45
        )
        NSGraphicsContext.restoreGraphicsState()
        return try #require(bitmap.representation(using: .png, properties: [:]))
    }
}

private final class StudioUnconstrainedWindow: NSWindow {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

@MainActor
private enum StudioRenderer {
    static func render<Content: View>(_ rootView: Content, spec: StudioRenderSpec) -> StudioRenderResult {
        let scheme: ColorScheme = spec.appearance == .darkAqua ? .dark : .light
        let controller = NSHostingController(rootView: rootView.preferredColorScheme(scheme))
        let window = StudioUnconstrainedWindow(
            contentRect: NSRect(origin: .zero, size: spec.size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.title = spec.name
        window.toolbarStyle = .unified
        window.appearance = NSAppearance(named: spec.appearance)
        window.contentViewController = controller
        window.setContentSize(spec.size)
        window.orderBack(nil)
        defer { window.close() }
        RunLoop.main.run(until: Date().addingTimeInterval(spec.delay))
        window.layoutIfNeeded()
        window.displayIfNeeded()
        guard let target = window.contentView?.superview ?? window.contentView,
              let bitmap = target.bitmapImageRepForCachingDisplay(in: target.bounds) else {
            return StudioRenderResult(
                width: 0, height: 0, uniqueColors: 0,
                windowWidth: window.frame.width, backingScale: window.backingScaleFactor
            )
        }
        window.effectiveAppearance.performAsCurrentDrawingAppearance {
            target.cacheDisplay(in: target.bounds, to: bitmap)
        }
        if let outputPath = ProcessInfo.processInfo.environment["PLAYCOVER_UI_SNAPSHOT_DIR"], !outputPath.isEmpty,
           let png = bitmap.representation(using: .png, properties: [:]) {
            let outputDir = URL(fileURLWithPath: outputPath, isDirectory: true)
            try? FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
            try? png.write(to: outputDir.appendingPathComponent("\(spec.name).png"), options: .atomic)
        }
        return StudioRenderResult(
            width: bitmap.pixelsWide,
            height: bitmap.pixelsHigh,
            uniqueColors: sampledColors(bitmap),
            windowWidth: window.frame.width,
            backingScale: window.backingScaleFactor
        )
    }

    private static func sampledColors(_ bitmap: NSBitmapImageRep) -> Int {
        var colors = Set<UInt32>()
        let stepX = max(1, bitmap.pixelsWide / 40)
        let stepY = max(1, bitmap.pixelsHigh / 40)
        for posY in stride(from: 0, to: bitmap.pixelsHigh, by: stepY) {
            for posX in stride(from: 0, to: bitmap.pixelsWide, by: stepX) {
                if let color = bitmap.colorAt(x: posX, y: posY)?.usingColorSpace(.sRGB) {
                    let red = UInt32(min(max(color.redComponent, 0), 1) * 255)
                    let green = UInt32(min(max(color.greenComponent, 0), 1) * 255)
                    let blue = UInt32(min(max(color.blueComponent, 0), 1) * 255)
                    colors.insert((red << 16) | (green << 8) | blue)
                }
            }
        }
        return colors.count
    }
}

extension PlayCoverGlobalHostScope {
@Suite(.serialized)
@MainActor
struct StudioUITests {
    // MARK: Preferences

    @Test
    func uiPreferencesDefaultAndPersistThroughDependencies() throws {
        let fixture = try StudioFixture()
        defer { fixture.cleanup() }
        #expect(fixture.deps.uiPreferences.showPlannedModules)
        #expect(!fixture.deps.uiPreferences.hideDockWhenIdle)
        #expect(fixture.defaults.object(forKey: UIPreferences.showPlannedModulesKey) == nil)

        fixture.deps.uiPreferences.showPlannedModules = false
        fixture.deps.uiPreferences.hideDockWhenIdle = true
        let reloaded = PlayCoverDependencies(
            userDefaults: fixture.defaults, loadInitialData: false, configureDiagnostics: false
        )
        #expect(!reloaded.uiPreferences.showPlannedModules)
        #expect(reloaded.uiPreferences.hideDockWhenIdle)
    }

    // MARK: Extensibility

    @Test
    func standardRegistryExposesEveryExtensionPoint() {
        let registry = MCWorkspaceModuleRegistry.standard()
        #expect(registry.stageTabs.map(\.id) == [
            "run", "performance", "shield", "network", "storage", "crashes", "configure", "info"
        ])
        #expect(registry.module(id: StudioTelemetryMonitorModule.moduleID)?.availability == .available)
        #expect(registry.module(id: StudioNetworkWorkbenchModule.moduleID)?.availability == .available)
        #expect(registry.module(id: StudioDiagnosticsConsoleModule.moduleID)?.availability == .available)
        #expect(registry.module(id: StudioMCPServerModule.moduleID)?.availability == .available)
        #expect(registry.module(id: StudioLumineAgentModule.moduleID)?.availability == .available)
        for plannedID in StudioRoadmapModules.plannedIDs {
            #expect(registry.module(id: plannedID)?.availability == .planned)
        }
        let sidebarIDs = registry.sidebarModules(in: .modules).map(\.id)
        #expect(sidebarIDs == [
            MCContainerRuntimeModule.moduleID,
            StudioTelemetryMonitorModule.moduleID,
            StudioNetworkWorkbenchModule.moduleID,
            StudioDiagnosticsConsoleModule.moduleID,
            StudioMCPServerModule.moduleID,
            StudioLumineAgentModule.moduleID
        ])
        #expect(registry.drawerSlots.map(\.id) == ["core.activity", "core.traffic"])
        #expect(registry.dockItems.map(\.id) == [
            "core.running", "core.containers", "core.activity", "core.mcp", "core.mitm"
        ])
        #expect(registry.commandSources.map(\.id) == ["core.navigation", "core.apps", "core.actions"])
        #expect(registry.settingsSlots.map(\.id) == ["studio.workspace"])
    }

    @Test
    func registryReplacesDescriptorsByIDAndKeepsOrder() {
        let registry = MCWorkspaceModuleRegistry()
        let makeModule = { (id: String, order: Int, availability: MCModuleAvailability) in
            MCWorkspaceModuleDescriptor(
                id: id, titleKey: id, subtitleKey: id, systemImage: "circle",
                order: order, availability: availability,
                makeDetail: { _ in AnyView(EmptyView()) }
            )
        }
        registry.register(module: makeModule("mcp.server", 30, .planned))
        registry.register(module: makeModule("alpha", 10, .available))
        #expect(registry.modules.map(\.id) == ["alpha", "mcp.server"])
        #expect(registry.sidebarModules(in: .modules).map(\.id) == ["alpha"])

        registry.register(module: makeModule("mcp.server", 5, .available))
        #expect(registry.modules.map(\.id) == ["mcp.server", "alpha"])
        #expect(registry.module(id: "mcp.server")?.availability == .available)

        registry.unregister(moduleID: "alpha")
        #expect(registry.modules.map(\.id) == ["mcp.server"])

        registry.register(tab: MCWorkbenchTabDescriptor(
            id: "keymap.studio", titleKey: "k", systemImage: "keyboard", order: 5,
            isAvailable: { _ in false }, makeContent: { _ in AnyView(EmptyView()) }
        ))
        #expect(registry.tab(id: "keymap.studio") != nil)
    }

    // MARK: Readiness & navigation

    @Test
    func readinessModelScoresHealthyAndDegradedSystems() {
        let healthy = StudioReadinessModel(input: StudioReadinessInput(
            installedApps: 3, playToolsInstalled: true, appInApplicationsFolder: true,
            runtimePosture: .catalystAndVPhoneReady, enabledSources: 1
        ))
        #expect(healthy.score == 1)
        #expect(healthy.tone == .positive)
        #expect(healthy.attentionCount == 0)
        #expect(healthy.headlineKey == "studio.readiness.headline.ready")

        let catalystOnly = StudioReadinessModel(input: StudioReadinessInput(
            installedApps: 2, playToolsInstalled: true, appInApplicationsFolder: true,
            runtimePosture: .catalystOnly, enabledSources: 1
        ))
        #expect(catalystOnly.tone == .positive)
        #expect(catalystOnly.attentionCount == 0)

        let degraded = StudioReadinessModel(input: StudioReadinessInput(
            installedApps: 3, appsMissingPlayTools: 1, playToolsInstalled: false,
            appInApplicationsFolder: false, runtimePosture: .vphoneNeedsSetup, enabledSources: 2, invalidSources: 1
        ))
        #expect(degraded.tone == .critical)
        #expect(degraded.attentionCount == 4)
        #expect(degraded.score < healthy.score)
        #expect(degraded.checks.count == 6)
    }

    @Test
    func shellStateKeepsSharedNavigationInSync() throws {
        let fixture = try StudioFixture()
        defer { fixture.cleanup() }
        let shell = StudioShellState(userDefaults: fixture.defaults)
        #expect(shell.destination == .overview)
        #expect(shell.libraryLayout == .cards)

        shell.navigate(to: .store(nil), navState: fixture.navState)
        #expect(fixture.navState.sidebarDestination == .storeAll)

        shell.openWorkbench(for: fixture.apps[0], tabID: ConfigPane.network.rawValue, navState: fixture.navState)
        #expect(fixture.navState.configTargetID == fixture.apps[0].id)
        #expect(fixture.navState.activeConfigPane == .network)

        shell.navigate(to: .library, navState: fixture.navState)
        #expect(fixture.navState.configTargetID == nil)
        #expect(fixture.navState.sidebarDestination == .library)

        shell.libraryLayout = .telemetry
        #expect(StudioShellState(userDefaults: fixture.defaults).libraryLayout == .telemetry)

        fixture.navState.sidebarDestination = .storeAll
        shell.adopt(from: fixture.navState)
        #expect(shell.destination == .store(nil))
        #expect(StudioLibraryScope.all.includes(fixture.apps[0]))
        #expect(StudioLibraryScope.native.includes(fixture.apps[0]))
        #expect(!StudioLibraryScope.container.includes(fixture.apps[0]))
        #expect(StudioLibraryScope.attention.includes(fixture.apps[1]))
        #expect(StudioLibraryScope.strict.includes(fixture.apps[2]))
        #expect(!StudioLibraryScope.running.includes(fixture.apps[1]))
    }

    // MARK: Rendering

    @Test
    func studioRootRendersInLightAndDark() throws {
        let fixture = try StudioFixture()
        defer { fixture.cleanup() }
        let size = NSSize(width: 1280, height: 800)
        fixture.navState.selectedAppID = fixture.apps[0].id

        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            assertRendered(
                fixture.inject(MacOverShellRouter(autoFetchOnAppear: false)),
                StudioRenderSpec(name: "studio_root_\(appearance.rawValue)", size: size, appearance: appearance)
            )
        }
    }

    @Test
    func nextGenDestinationsRender() throws {
        let fixture = try StudioFixture()
        defer { fixture.cleanup() }
        let shell = StudioShellState(userDefaults: fixture.defaults)
        let registry = MCWorkspaceModuleRegistry.standard()
        let size = NSSize(width: 1280, height: 800)
        let destinations: [(String, MCWorkspaceDestination, StudioLibraryLayout)] = [
            ("overview", .overview, .cards),
            ("library_cards", .library, .cards),
            ("library_telemetry", .library, .telemetry),
            ("store", .store(nil), .cards),
            ("module_containers", .module(MCContainerRuntimeModule.moduleID), .cards),
            ("module_monitor", .module(StudioTelemetryMonitorModule.moduleID), .cards),
            ("module_network", .module(StudioNetworkWorkbenchModule.moduleID), .cards),
            ("module_diagnostics", .module(StudioDiagnosticsConsoleModule.moduleID), .cards),
            ("module_mcp", .module(StudioMCPServerModule.moduleID), .cards),
            ("module_planned", .module("automation.bridge"), .cards),
            ("settings", .settings, .cards)
        ]
        for (name, destination, layout) in destinations {
            shell.navigate(to: destination, navState: fixture.navState)
            shell.libraryLayout = layout
            fixture.navState.selectedAppID = fixture.apps[0].id
            let root = StudioRootView(shell: shell, registry: registry, autoFetchOnAppear: false)
            assertRendered(
                fixture.inject(root),
                StudioRenderSpec(name: "studio_dest_\(name)", size: size, appearance: name == "overview" ? .darkAqua : .aqua)
            )
        }
    }

    @Test
    func nextGenStageTabsRender() throws {
        let fixture = try StudioFixture()
        defer { fixture.cleanup() }
        let shell = StudioShellState(userDefaults: fixture.defaults)
        let registry = MCWorkspaceModuleRegistry.standard()
        let targets: [(String, String?)] = [
            (StudioStageTabID.run, nil),
            (StudioStageTabID.performance, nil),
            (StudioStageTabID.shield, nil),
            (StudioStageTabID.network, nil),
            (StudioStageTabID.storage, nil),
            (StudioStageTabID.crashes, nil),
            (StudioStageTabID.configure, StudioConfigureSection.display.rawValue),
            (StudioStageTabID.configure, StudioConfigureSection.advanced.rawValue),
            (StudioStageTabID.info, nil)
        ]
        for (tab, section) in targets {
            shell.openStage(for: fixture.apps[0], tab: tab, section: section, navState: fixture.navState)
            let root = StudioRootView(shell: shell, registry: registry, autoFetchOnAppear: false)
            assertRendered(
                fixture.inject(root),
                StudioRenderSpec(name: "studio_stage_\(tab)_\(section ?? "main")", size: NSSize(width: 1280, height: 800),
                              appearance: .aqua, delay: 0.8)
            )
        }
    }

    @Test
    func narrowWindowLayoutsStayWithinBounds() throws {
        let fixture = try StudioFixture()
        defer { fixture.cleanup() }
        fixture.navState.showInspector = true
        let shell = StudioShellState(userDefaults: fixture.defaults)
        let registry = MCWorkspaceModuleRegistry.standard()
        let cases: [(String, () -> Void)] = [
            ("overview", { shell.navigate(to: .overview, navState: fixture.navState) }),
            ("library", { shell.navigate(to: .library, navState: fixture.navState) }),
            ("store", { shell.navigate(to: .store(nil), navState: fixture.navState) }),
            ("workbench", {
                shell.openWorkbench(for: fixture.apps[2], tabID: ConfigPane.display.rawValue, navState: fixture.navState)
            }),
            ("settings", { shell.navigate(to: .settings, navState: fixture.navState) })
        ]
        for (name, configure) in cases {
            configure()
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                let root = StudioRootView(shell: shell, registry: registry, autoFetchOnAppear: false)
                let result = assertRendered(
                    fixture.inject(root),
                    StudioRenderSpec(name: "studio_narrow_\(name)_\(appearance.rawValue)",
                                  size: NSSize(width: 1024, height: 677), appearance: appearance, delay: 0.8)
                )
                #expect(result.windowWidth <= 1024.5, "\(name) grew the window to \(result.windowWidth)")
                #expect(result.width == Int((1024.0 * max(1.0, result.backingScale)).rounded()))
            }
        }
    }

    @Test
    func sandboxPermissionsCardRendersInStandardAndStrictModes() throws {
        let fixture = try StudioFixture()
        defer { fixture.cleanup() }

        for (tag, isStrict) in [("standard", false), ("strict", true)] {
            fixture.apps[0].settings.update { $0.strictEmulationMode = isStrict }
            let cards = StudioAdvancedCards(
                app: fixture.apps[0],
                settings: fixture.apps[0].settings,
                hasPlayTools: true,
                blockingTask: .constant(.none)
            )
            .padding(16)
            .frame(width: 760, height: 900)
            assertRendered(
                fixture.inject(cards),
                StudioRenderSpec(name: "studio_advanced_sandbox_\(tag)", size: NSSize(width: 760, height: 900),
                              appearance: .aqua, delay: 0.35)
            )
        }
    }

    @Test
    func liveSparklineTileRendersNonBlank() {
        let metric = MCMetric(
            id: "fps",
            titleKey: "studio.metric.fps",
            value: "60",
            unit: "FPS",
            captionKey: "studio.telemetry.hostGPU",
            captionValue: "42%",
            tone: .positive,
            systemImage: "speedometer",
            sparkline: [55, 58, 60, 59, 60]
        )
        let view = MCTelemetryTile(metric: metric)
            .padding(16)
            .frame(width: 240, height: 150)
        assertRendered(
            view,
            StudioRenderSpec(name: "studio_sparkline_tile", size: NSSize(width: 240, height: 150), appearance: .darkAqua)
        )
    }

    @Test
    func mcpCoordinatorRingBufferCapsAtLimitAndKeepsMetadataOnly() throws {
        let fixture = try StudioFixture()
        defer { fixture.cleanup() }
        let coordinator = fixture.deps.mcpCoordinator
        let total = MCPHostCoordinator.recentToolCallLimit + 5
        for idx in 0..<total {
            coordinator.recordToolCall(
                name: "macover_tool_\(idx)",
                arguments: ["bundleID": .string("app.test.\(idx)"), "secret": .string("never-stored")],
                startedAt: Date().addingTimeInterval(-0.025),
                result: .text("ok", isError: idx.isMultiple(of: 2))
            )
        }
        #expect(coordinator.recentToolCalls.count == MCPHostCoordinator.recentToolCallLimit)
        #expect(coordinator.recentToolCalls.first?.tool == "macover_tool_5")
        #expect(coordinator.recentToolCalls.last?.tool == "macover_tool_\(total - 1)")
        #expect(coordinator.recentToolCalls.last?.bundleID == "app.test.\(total - 1)")
        #expect(coordinator.recentToolCalls.last?.isError == (total - 1).isMultiple(of: 2))
    }

    @Test
    func containerRuntimeCoordinatorManagesLifecycleAndRendersWorkspace() async throws {
        let fixture = try StudioFixture()
        defer { fixture.cleanup() }
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("MCUIContainer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let vphoneRoot = tempRoot.appendingPathComponent("vphone", isDirectory: true)
        let runtimeRoot = tempRoot.appendingPathComponent("runtime", isDirectory: true)
        let toolchain = MCVPhoneToolchainManager(
            config: MCVPhoneToolchainConfig(runtimeRootURL: runtimeRoot, vphoneRootURL: vphoneRoot),
            environment: [:],
            homeDirectory: tempRoot,
            systemLaunchpadBundlesDirectory: tempRoot.appendingPathComponent("empty-bundles", isDirectory: true)
        )
        let driver = OfflineUIStubDriver(vphoneRootURL: vphoneRoot)
        let manager = MCContainerManager(
            toolchain: toolchain,
            store: MCContainerStore(runtimeRootURL: runtimeRoot),
            driver: driver,
            preflightService: MCHostPreflightService(toolchain: toolchain),
            allocatePort: { 19_200 },
            generateToken: { String(repeating: "c", count: 64) }
        )
        let coordinator = MCContainerRuntimeCoordinator(manager: manager, autoLoad: false)

        let image = await coordinator.pullImage(MCImagePullInput(spec: "ios:26.2-jb", tag: "ui:v1"))
        #expect(image != nil)
        let ctr = await coordinator.runContainer(options: MCContainerRunOptions(
            createOptions: MCContainerCreateOptions(imageReference: "ui:v1", name: "ui-ctr")
        ))
        #expect(ctr?.state == .running)
        #expect(coordinator.runningContainerCount == 1)

        if let cid = ctr?.id {
            await coordinator.pauseContainer(id: cid)
            #expect(coordinator.containers.first { $0.id == cid }?.state == .paused)
            await coordinator.unpauseContainer(id: cid)
            #expect(coordinator.containers.first { $0.id == cid }?.state == .running)
            await coordinator.loadLogs(containerID: cid, crashesOnly: false)
            #expect(!coordinator.selectedLogs.isEmpty)
            await coordinator.stopContainer(id: cid)
            #expect(coordinator.runningContainerCount == 0)
            await coordinator.createCheckpoint(containerID: cid, name: "snap1")
            #expect(coordinator.snapshotsByContainerID[cid]?.first?.name == "snap1")
            let committed = await coordinator.commitContainer(id: cid, newTag: "ui:committed")
            #expect(committed != nil)
        }

        let syntheticIPA = tempRoot.appendingPathComponent("Synthetic.ipa")
        try Data("zip-stub".utf8).write(to: syntheticIPA)
        let installedApp = await coordinator.installIPAIntoLibrary(
            ipaURL: syntheticIPA,
            targetContainerID: nil,
            isolatedContainer: false,
            baseImageRef: "ui:v1"
        )
        #expect(installedApp != nil)
        #expect(coordinator.installedApps.count == 1)
        if let installedApp {
            await coordinator.launchLibraryContainerApp(installedApp)
            #expect(coordinator.container(for: installedApp)?.state == .running)
        }

        let shell = StudioShellState(userDefaults: fixture.defaults)
        let libraryView = fixture.inject(
            StudioLibraryView(shell: shell)
                .environment(coordinator)
        )
        assertRendered(
            libraryView,
            StudioRenderSpec(
                name: "library_with_container_apps",
                size: NSSize(width: 1120, height: 760),
                appearance: .darkAqua
            )
        )

        if let installedApp {
            await coordinator.uninstallLibraryContainerApp(installedApp, removeDedicatedContainer: false)
            #expect(coordinator.installedApps.isEmpty)
        }

        shell.navigate(to: .module(MCContainerRuntimeModule.moduleID), navState: fixture.navState)
        let ctx = MCWorkspaceModuleContext(
            dependencies: fixture.deps,
            navigate: { _ in },
            openWorkbench: { _, _ in }
        )
        let workspaceView = fixture.inject(
            MCContainerWorkspaceView(context: ctx)
                .environment(coordinator)
        )
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            assertRendered(
                workspaceView,
                StudioRenderSpec(
                    name: "containers_workspace_\(appearance.rawValue)",
                    size: NSSize(width: 1120, height: 760),
                    appearance: appearance
                )
            )
        }
    }

    @Test
    func missingVPhoneHidesContainerCommandsAndStoppingDedicatedAppStopsContainer() async throws {
        let fixture = try StudioFixture()
        defer { fixture.cleanup() }
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("MCUIMissingVPhone-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let vphoneRoot = tempRoot.appendingPathComponent("vphone", isDirectory: true)
        let runtimeRoot = tempRoot.appendingPathComponent("runtime", isDirectory: true)
        let toolchain = MCVPhoneToolchainManager(
            config: MCVPhoneToolchainConfig(runtimeRootURL: runtimeRoot, vphoneRootURL: vphoneRoot),
            environment: [:],
            homeDirectory: tempRoot,
            systemLaunchpadBundlesDirectory: tempRoot.appendingPathComponent("no-bundles", isDirectory: true)
        )
        let driver = OfflineUIStubDriver(vphoneRootURL: vphoneRoot)
        let manager = MCContainerManager(
            toolchain: toolchain,
            store: MCContainerStore(runtimeRootURL: runtimeRoot),
            driver: driver,
            preflightService: MCHostPreflightService(toolchain: toolchain),
            allocatePort: { 19_250 },
            generateToken: { String(repeating: "d", count: 64) }
        )
        let coordinator = MCContainerRuntimeCoordinator(manager: manager, autoLoad: false)
        await coordinator.refreshAll(runCLIPreflight: false, reconcile: false)
        #expect(!coordinator.isVPhoneInstalled)

        let shell = StudioShellState(userDefaults: fixture.defaults)
        let registry = MCWorkspaceModuleRegistry.standard()
        let cmdCtx = MCCommandContext(
            dependencies: fixture.deps,
            navState: fixture.navState,
            modules: registry.modules,
            locale: Locale(identifier: "en"),
            navigate: { _ in },
            openApp: { _ in },
            openSettings: {}
        )
        let actionIDs = StudioCoreCommands.actionCommands(cmdCtx).map(\.id)
        #expect(!actionIDs.contains("action.installContainerIPA"))

        let libraryNoVPhone = fixture.inject(
            StudioLibraryView(shell: shell)
                .environment(coordinator)
        )
        assertRendered(
            libraryNoVPhone,
            StudioRenderSpec(name: "library_without_vphone", size: NSSize(width: 1120, height: 760), appearance: .aqua)
        )

        let sheetNoVPhone = fixture.inject(
            MCInstallToContainerSheet(
                isPresented: .constant(true),
                onOpenContainers: {},
                onInstalled: {}
            )
            .environment(coordinator)
        )
        assertRendered(
            sheetNoVPhone,
            StudioRenderSpec(
                name: "install_sheet_without_vphone",
                size: NSSize(width: 520, height: 480),
                appearance: .aqua
            )
        )

        // Stopping a dedicated-container app also stops its dedicated container
        let syntheticIPA = tempRoot.appendingPathComponent("Dedicated.ipa")
        try Data("zip-stub".utf8).write(to: syntheticIPA)
        _ = await coordinator.pullImage(MCImagePullInput(spec: "ios:26.2-jb", tag: "ui:base"))
        let dedicatedApp = await coordinator.installIPAIntoLibrary(
            ipaURL: syntheticIPA,
            targetContainerID: nil,
            isolatedContainer: true,
            baseImageRef: "ui:base"
        )
        #expect(dedicatedApp?.isDedicatedContainer == true)
        if let dedicatedApp {
            await coordinator.launchLibraryContainerApp(dedicatedApp)
            #expect(coordinator.container(for: dedicatedApp)?.state == .running)

            // Dual-runtime List (telemetry) view renders both native and container instances
            #expect(StudioLibraryScope.container.includesContainerApp(
                dedicatedApp,
                container: coordinator.container(for: dedicatedApp)
            ))
            #expect(!StudioLibraryScope.native.includesContainerApp(
                dedicatedApp,
                container: coordinator.container(for: dedicatedApp)
            ))
            shell.libraryLayout = .telemetry
            shell.libraryScope = StudioLibraryScope.all.rawValue
            let dualListView = fixture.inject(
                StudioLibraryView(shell: shell)
                    .environment(coordinator)
            )
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                assertRendered(
                    dualListView,
                    StudioRenderSpec(
                        name: "library_list_dual_runtime_\(appearance.rawValue)",
                        size: NSSize(width: 1120, height: 760),
                        appearance: appearance
                    )
                )
            }
            shell.libraryScope = StudioLibraryScope.container.rawValue
            assertRendered(
                dualListView,
                StudioRenderSpec(
                    name: "library_list_container_only",
                    size: NSSize(width: 1120, height: 760),
                    appearance: .darkAqua
                )
            )

            await coordinator.terminateLibraryContainerApp(dedicatedApp)
            #expect(coordinator.container(for: dedicatedApp)?.state == .stopped)
        }
    }

    @Test
    func settingsLeftRailDestinationAndAllCategoriesRender() throws {
        let fixture = try StudioFixture()
        defer { fixture.cleanup() }
        let shell = StudioShellState(userDefaults: fixture.defaults)
        let registry = MCWorkspaceModuleRegistry.standard()

        #expect(StudioRail.railID(for: .settings) == "settings")
        #expect(StudioRail.destination(forRailID: "settings") == .settings)

        fixture.navState.selectedAppID = fixture.apps[0].id
        shell.navigate(to: .settings, navState: fixture.navState)
        #expect(StudioDrawerSubject.resolve(shell: shell, navState: fixture.navState, apps: fixture.apps) == .none)
        #expect(
            StudioLocation.destinationTitle(.settings, registry: registry, locale: Locale(identifier: "en"))
                == "Settings"
        )

        for category in StudioSettingsCategory.allCases {
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                let view = fixture.inject(
                    PlayCoverSettingsView(
                        updaterViewModel: fixture.updaterVM,
                        selectedCategory: .constant(category)
                    )
                )
                let res = assertRendered(
                    view,
                    StudioRenderSpec(
                        name: "settings_\(category.rawValue)_\(appearance.rawValue)",
                        size: NSSize(width: 900, height: 680),
                        appearance: appearance,
                        delay: 0.35
                    )
                )
                #expect(res.windowWidth <= 900.5, "Settings \(category.rawValue) overflowed width")
            }
        }
    }

    @discardableResult
    private func assertRendered<Content: View>(_ view: Content, _ spec: StudioRenderSpec) -> StudioRenderResult {
        let result = StudioRenderer.render(view, spec: spec)
        #expect(result.width > 0, "Zero width bitmap for \(spec.name)")
        #expect(result.height > 0, "Zero height bitmap for \(spec.name)")
        #expect(result.uniqueColors > 15, "Snapshot \(spec.name) appears blank")
        return result
    }
}
}

private final class OfflineUIStubDaemon: MCVPhoneDaemonControlling, @unchecked Sendable {
    func healthStatus() async throws -> MCVPhoneHealthStatus {
        MCVPhoneHealthStatus(status: "ok")
    }
    func health() async throws -> Bool { true }
    func methodsList() async throws -> Set<String> { ["apps.list"] }
    func rpc(method: String, params: [String: MCJSONValue]?) async throws -> MCJSONValue { .object([:]) }
    func appsList(filter: String?) async throws -> [MCGuestAppInfo] { [] }
    func appsRefresh(directory: String?) async throws -> MCJSONValue { .object([:]) }
    func appInstall(localIPAURL: URL) async throws -> MCJSONValue { .object([:]) }
    func appLaunch(bundleID: String) async throws {}
    func appTerminate(bundleID: String) async throws {}
    func appUninstall(bundleID: String) async throws -> MCJSONValue { .object([:]) }
    func appInfo(bundleID: String) async throws -> MCJSONValue { .object([:]) }
    func foregroundApp() async throws -> MCJSONValue { .object([:]) }
    func uploadFile(localURL: URL, guestPath: String, mode: String?) async throws {}
    func downloadFile(guestPath: String, localURL: URL) async throws {}
    func spawnProcess(executable: String, arguments: [String], timeoutMs: Int?) async throws -> MCJSONValue {
        .object(["stdout": .string("ok")])
    }
    func evalScript(source: String, timeoutMs: Int?) async throws -> MCJSONValue { .object([:]) }
    func settingGet(domain: String, key: String?) async throws -> MCJSONValue { .object([:]) }
    func settingSet(domain: String, key: String, value: MCJSONValue, type: String?) async throws -> MCJSONValue {
        .object([:])
    }
    func settingDelete(domain: String, key: String) async throws -> MCJSONValue { .object([:]) }
    func installCA(pemData: Data, admin: Bool) async throws {}
    func listCAs() async throws -> MCJSONValue { .array([]) }
    func removeCA(sha256: String) async throws {}
    func syslog(seconds: Int) async throws -> String { "SpringBoard: UI stub syslog" }
    func crashes(bundleID: String?) async throws -> MCJSONValue { .array([]) }
    func crashContent(path: String) async throws -> MCJSONValue { .object([:]) }
}

private final class OfflineUIStubSocket: MCVPhoneSocketControlling, @unchecked Sendable {
    func sendRequest(
        socketPath: String,
        payload: [String: MCJSONValue],
        timeoutSeconds: TimeInterval
    ) throws -> MCJSONValue {
        .object(["ok": .bool(true)])
    }
    func ping(socketPath: String) throws -> Bool { true }
    func runShellCommand(
        socketPath: String,
        command: String,
        program: String?,
        timeoutSeconds: TimeInterval
    ) throws -> MCVPhoneShellResult {
        MCVPhoneShellResult(output: "ok", exitCode: 0)
    }
}

private final class OfflineUIStubDriver: MCContainerBackendDriver, @unchecked Sendable {
    let driverName = "ui-stub"
    let vphoneRootURL: URL
    private let daemon = OfflineUIStubDaemon()
    private let socket = OfflineUIStubSocket()

    init(vphoneRootURL: URL) {
        self.vphoneRootURL = vphoneRootURL
    }

    func socketPath(forVMNamed vmName: String) -> String {
        machinesDirectoryURL.appendingPathComponent("\(vmName)/vphone.sock").path
    }
    func prepareBaseVM(_ request: MCPrepareBaseVMRequest) async throws {}
    func cloneVM(sourceVMName: String, targetVMName: String, newIdentity: Bool) async throws {}
    func launchVM(_ request: MCVMLaunchRequest) async throws {}
    func stopVM(vmName: String) async throws {}
    func pauseVM(vmName: String) async throws {}
    func resumeVM(vmName: String) async throws {}
    func deleteVM(vmName: String) async throws {}
    func rebaseVM(vmName: String, ontoBaseVMName: String) async throws {}
    func snapshotCreate(vmName: String, snapshotName: String) async throws {}
    func snapshotList(vmName: String) async throws -> [MCContainerSnapshotRecord] {
        [MCContainerSnapshotRecord(name: "snap1")]
    }
    func snapshotRevert(vmName: String, snapshotName: String) async throws {}
    func snapshotDelete(vmName: String, snapshotName: String) async throws {}
    func exportVM(vmName: String, outputArchiveURL: URL, maxCompression: Bool) async throws {}
    func importVM(archiveURL: URL, targetVMName: String) async throws {}
    func daemonClient(port: UInt16, token: String) throws -> any MCVPhoneDaemonControlling { daemon }
    func socketClient() -> any MCVPhoneSocketControlling { socket }
}
