import AppKit
import Foundation
import PlayCoverCore
import PlayCoverMCP
import PlayCoverUI
import SwiftUI
import Testing
@testable import PlayCover

private struct V11RenderSpec {
    let name: String
    let size: NSSize
    let appearance: NSAppearance.Name
    var delay: TimeInterval = 0.7
}

private struct V11RenderResult {
    let width, height, uniqueColors: Int
    let windowWidth, backingScale: CGFloat
}

@MainActor
private final class V11Fixture {
    private static let suiteName = "app.makedie.MacOverCoreTests.V11BetaUI"

    let defaults: UserDefaults
    let deps: PlayCoverDependencies
    let navState = AppNavigationState()
    let apps: [PlayApp]
    private let tempDir: URL
    private let bundleIDs: [String]

    init() throws {
        let defaults = try #require(UserDefaults(suiteName: Self.suiteName))
        defaults.removePersistentDomain(forName: Self.suiteName)
        self.defaults = defaults
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacOverV11BetaUI-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDir = dir
        let deps = PlayCoverDependencies(userDefaults: defaults, loadInitialData: false, configureDiagnostics: false)
        deps.appIntegrity.integrityOff = false
        deps.startupAlerts.activeAlert = nil
        deps.keyCoverObservable.isKeyCoverUnlockingPromptShown = false
        deps.toastVM.isShown = false
        self.deps = deps
        let specs: [(String, String, String, NSColor)] = [
            ("nebula", "Nebula Drift", "app.makedie.v11test.nebula", .systemIndigo),
            ("harbor", "Harbor Tactics", "app.makedie.v11test.harbor", .systemTeal),
            ("ember", "Ember Arena", "app.makedie.v11test.ember", .systemOrange)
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
            throw NSError(domain: "V11BetaUITests", code: 1)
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

private final class V11UnconstrainedWindow: NSWindow {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

@MainActor
private enum V11Renderer {
    static func render<Content: View>(_ rootView: Content, spec: V11RenderSpec) -> V11RenderResult {
        let scheme: ColorScheme = spec.appearance == .darkAqua ? .dark : .light
        let controller = NSHostingController(rootView: rootView.preferredColorScheme(scheme))
        let window = V11UnconstrainedWindow(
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
            return V11RenderResult(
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
        return V11RenderResult(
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
struct V11BetaUITests {
    // MARK: Preferences

    @Test
    func uiPreferencesDefaultToClassicAndPersistThroughDependencies() throws {
        let fixture = try V11Fixture()
        defer { fixture.cleanup() }
        #expect(fixture.deps.uiPreferences.uiMode == .classic10x)
        #expect(fixture.defaults.string(forKey: UIPreferences.uiModeKey) == nil)

        fixture.deps.uiPreferences.uiMode = .nextGen11Beta
        #expect(fixture.defaults.string(forKey: UIPreferences.uiModeKey) == "nextGen11Beta")
        let reloaded = PlayCoverDependencies(
            userDefaults: fixture.defaults, loadInitialData: false, configureDiagnostics: false
        )
        #expect(reloaded.uiPreferences.uiMode == .nextGen11Beta)

        reloaded.uiPreferences.toggleMode()
        #expect(UIPreferences(userDefaults: fixture.defaults).uiMode == .classic10x)
    }

    // MARK: Extensibility

    @Test
    func standardRegistryExposesEveryExtensionPoint() {
        let registry = MCWorkspaceModuleRegistry.standard()
        #expect(registry.stageTabs.map(\.id) == [
            "run", "performance", "shield", "network", "storage", "crashes", "configure", "info"
        ])
        #expect(registry.module(id: V11TelemetryMonitorModule.moduleID)?.availability == .available)
        #expect(registry.module(id: V11NetworkWorkbenchModule.moduleID) != nil)
        #expect(registry.module(id: V11DiagnosticsConsoleModule.moduleID) != nil)
        #expect(registry.module(id: V11MCPServerModule.moduleID)?.availability == .available)
        for plannedID in V11RoadmapModules.plannedIDs {
            #expect(registry.module(id: plannedID)?.availability == .planned)
        }
        let sidebarIDs = registry.sidebarModules(in: .modules).map(\.id)
        #expect(sidebarIDs == [
            V11TelemetryMonitorModule.moduleID,
            V11NetworkWorkbenchModule.moduleID,
            V11DiagnosticsConsoleModule.moduleID,
            V11MCPServerModule.moduleID
        ])
        #expect(registry.drawerSlots.map(\.id) == ["core.activity", "core.traffic"])
        #expect(registry.dockItems.map(\.id) == ["core.running", "core.activity", "core.mcp", "core.mitm"])
        #expect(registry.commandSources.map(\.id) == ["core.navigation", "core.apps", "core.actions"])
        #expect(registry.settingsSlots.map(\.id) == ["v11.beta"])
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
        let healthy = V11ReadinessModel(input: V11ReadinessInput(
            installedApps: 3, playToolsInstalled: true, appInApplicationsFolder: true,
            signing: .playChain, enabledSources: 1
        ))
        #expect(healthy.score == 1)
        #expect(healthy.tone == .positive)
        #expect(healthy.attentionCount == 0)
        #expect(healthy.headlineKey == "v11.readiness.headline.ready")

        let degraded = V11ReadinessModel(input: V11ReadinessInput(
            installedApps: 3, appsMissingPlayTools: 1, playToolsInstalled: false,
            appInApplicationsFolder: false, signing: .rebootPending, enabledSources: 2, invalidSources: 1
        ))
        #expect(degraded.tone == .critical)
        #expect(degraded.attentionCount == 5)
        #expect(degraded.score < healthy.score)
        #expect(degraded.checks.count == 6)
    }

    @Test
    func shellStateKeepsSharedNavigationInSync() throws {
        let fixture = try V11Fixture()
        defer { fixture.cleanup() }
        let shell = V11ShellState(userDefaults: fixture.defaults)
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
        #expect(V11ShellState(userDefaults: fixture.defaults).libraryLayout == .telemetry)

        fixture.navState.sidebarDestination = .storeAll
        shell.adopt(from: fixture.navState)
        #expect(shell.destination == .store(nil))
        #expect(V11LibraryScope.attention.includes(fixture.apps[1]))
        #expect(V11LibraryScope.strict.includes(fixture.apps[2]))
        #expect(!V11LibraryScope.running.includes(fixture.apps[1]))
    }

    // MARK: Rendering

    @Test
    func classicAndNextGenRootsRenderInLightAndDark() throws {
        let fixture = try V11Fixture()
        defer { fixture.cleanup() }
        let size = NSSize(width: 1280, height: 800)
        fixture.navState.selectedAppID = fixture.apps[0].id

        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            fixture.deps.uiPreferences.uiMode = .classic10x
            assertRendered(
                fixture.inject(MacOverShellRouter(autoFetchOnAppear: false)),
                V11RenderSpec(name: "v11_classic_root_\(appearance.rawValue)", size: size, appearance: appearance)
            )
            fixture.deps.uiPreferences.uiMode = .nextGen11Beta
            assertRendered(
                fixture.inject(MacOverShellRouter(autoFetchOnAppear: false)),
                V11RenderSpec(name: "v11_nextgen_root_\(appearance.rawValue)", size: size, appearance: appearance)
            )
        }
    }

    @Test
    func nextGenDestinationsRender() throws {
        let fixture = try V11Fixture()
        defer { fixture.cleanup() }
        let shell = V11ShellState(userDefaults: fixture.defaults)
        let registry = MCWorkspaceModuleRegistry.standard()
        let size = NSSize(width: 1280, height: 800)
        let destinations: [(String, MCWorkspaceDestination, V11LibraryLayout)] = [
            ("overview", .overview, .cards),
            ("library_cards", .library, .cards),
            ("library_telemetry", .library, .telemetry),
            ("store", .store(nil), .cards),
            ("module_monitor", .module(V11TelemetryMonitorModule.moduleID), .cards),
            ("module_network", .module(V11NetworkWorkbenchModule.moduleID), .cards),
            ("module_diagnostics", .module(V11DiagnosticsConsoleModule.moduleID), .cards),
            ("module_mcp", .module(V11MCPServerModule.moduleID), .cards),
            ("module_planned", .module("automation.bridge"), .cards)
        ]
        for (name, destination, layout) in destinations {
            shell.navigate(to: destination, navState: fixture.navState)
            shell.libraryLayout = layout
            fixture.navState.selectedAppID = fixture.apps[0].id
            let root = V11RootView(shell: shell, registry: registry, autoFetchOnAppear: false)
            assertRendered(
                fixture.inject(root),
                V11RenderSpec(name: "v11_dest_\(name)", size: size, appearance: name == "overview" ? .darkAqua : .aqua)
            )
        }
    }

    @Test
    func nextGenStageTabsRender() throws {
        let fixture = try V11Fixture()
        defer { fixture.cleanup() }
        let shell = V11ShellState(userDefaults: fixture.defaults)
        let registry = MCWorkspaceModuleRegistry.standard()
        let targets: [(String, String?)] = [
            (V11StageTabID.run, nil),
            (V11StageTabID.performance, nil),
            (V11StageTabID.shield, nil),
            (V11StageTabID.network, nil),
            (V11StageTabID.storage, nil),
            (V11StageTabID.crashes, nil),
            (V11StageTabID.configure, V11ConfigureSection.display.rawValue),
            (V11StageTabID.configure, V11ConfigureSection.advanced.rawValue),
            (V11StageTabID.info, nil)
        ]
        for (tab, section) in targets {
            shell.openStage(for: fixture.apps[0], tab: tab, section: section, navState: fixture.navState)
            let root = V11RootView(shell: shell, registry: registry, autoFetchOnAppear: false)
            assertRendered(
                fixture.inject(root),
                V11RenderSpec(name: "v11_stage_\(tab)_\(section ?? "main")", size: NSSize(width: 1280, height: 800),
                              appearance: .aqua, delay: 0.8)
            )
        }
    }

    @Test
    func narrowWindowLayoutsStayWithinBounds() throws {
        let fixture = try V11Fixture()
        defer { fixture.cleanup() }
        fixture.navState.showInspector = true
        let shell = V11ShellState(userDefaults: fixture.defaults)
        let registry = MCWorkspaceModuleRegistry.standard()
        let cases: [(String, () -> Void)] = [
            ("overview", { shell.navigate(to: .overview, navState: fixture.navState) }),
            ("library", { shell.navigate(to: .library, navState: fixture.navState) }),
            ("store", { shell.navigate(to: .store(nil), navState: fixture.navState) }),
            ("workbench", {
                shell.openWorkbench(for: fixture.apps[2], tabID: ConfigPane.display.rawValue, navState: fixture.navState)
            })
        ]
        for (name, configure) in cases {
            configure()
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                let root = V11RootView(shell: shell, registry: registry, autoFetchOnAppear: false)
                let result = assertRendered(
                    fixture.inject(root),
                    V11RenderSpec(name: "v11_narrow_\(name)_\(appearance.rawValue)",
                                  size: NSSize(width: 1024, height: 677), appearance: appearance, delay: 0.8)
                )
                #expect(result.windowWidth <= 1024.5, "\(name) grew the window to \(result.windowWidth)")
                #expect(result.width == Int((1024.0 * max(1.0, result.backingScale)).rounded()))
            }
        }
    }

    @Test
    func liveSwitchingSwapsShellsInPlace() throws {
        let fixture = try V11Fixture()
        defer { fixture.cleanup() }
        let host = NSHostingController(rootView: fixture.inject(MacOverShellRouter(autoFetchOnAppear: false)))
        let window = V11UnconstrainedWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800),
            styleMask: [.titled, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentViewController = host
        window.orderBack(nil)
        defer { window.close() }

        for mode in [AppUIMode.nextGen11Beta, .classic10x, .nextGen11Beta] {
            fixture.deps.uiPreferences.uiMode = mode
            RunLoop.main.run(until: Date().addingTimeInterval(0.5))
            window.layoutIfNeeded()
            #expect(window.frame.width <= 1280.5)
            #expect(fixture.deps.uiPreferences.uiMode == mode)
        }
        fixture.navState.sidebarDestination = .storeAll
        fixture.deps.uiPreferences.uiMode = .classic10x
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        fixture.deps.uiPreferences.uiMode = .nextGen11Beta
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        #expect(fixture.defaults.string(forKey: UIPreferences.uiModeKey) == "nextGen11Beta")
    }

    @Test
    func liveSparklineTileRendersNonBlank() {
        let metric = MCMetric(
            id: "fps",
            titleKey: "v11.metric.fps",
            value: "60",
            unit: "FPS",
            captionKey: "v11.telemetry.hostGPU",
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
            V11RenderSpec(name: "v11_sparkline_tile", size: NSSize(width: 240, height: 150), appearance: .darkAqua)
        )
    }

    @Test
    func mcpCoordinatorRingBufferCapsAtLimitAndKeepsMetadataOnly() throws {
        let fixture = try V11Fixture()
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

    @discardableResult
    private func assertRendered<Content: View>(_ view: Content, _ spec: V11RenderSpec) -> V11RenderResult {
        let result = V11Renderer.render(view, spec: spec)
        #expect(result.width > 0, "Zero width bitmap for \(spec.name)")
        #expect(result.height > 0, "Zero height bitmap for \(spec.name)")
        #expect(result.uniqueColors > 15, "Snapshot \(spec.name) appears blank")
        return result
    }
}
}
