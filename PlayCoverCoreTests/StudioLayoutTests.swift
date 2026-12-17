import AppKit
import Foundation
import MacOverVPhone
import PlayCoverCore
import PlayCoverUI
import SwiftUI
import Synchronization
import Testing
@testable import PlayCover

struct StudioRenderSpec {
    let name: String
    var windowTitle: String?
    let size: NSSize
    let appearance: NSAppearance.Name
    var toolbarStyle: NSWindow.ToolbarStyle = .unified
    var highContrast = false
    var delay: TimeInterval = 0.7
}

struct StudioRenderResult {
    let width: Int
    let height: Int
    let uniqueColors: Int
    let windowWidth: CGFloat
    let backingScale: CGFloat
    var pngData: Data?
}

struct StudioAppSpec {
    let slug: String
    let name: String
    let bundleID: String
    var version = "1.2.0"
    var iconData: Data?
    var settingsURL: URL?
}

final class StudioOffscreenWindow: NSWindow {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

private struct OptionalLocaleModifier: ViewModifier {
    let locale: Locale?

    func body(content: Content) -> some View {
        if let locale {
            content.environment(\.locale, locale)
        } else {
            content
        }
    }
}

@MainActor
enum StudioViewRenderer {
    static func makeWindow<Content: View>(rootView: Content, spec: StudioRenderSpec) -> StudioOffscreenWindow {
        let scheme: ColorScheme = spec.appearance == .darkAqua ? .dark : .light
        let controller = NSHostingController(rootView: rootView.preferredColorScheme(scheme))
        let window = StudioOffscreenWindow(
            contentRect: NSRect(origin: .zero, size: spec.size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.title = spec.windowTitle ?? spec.name
        window.toolbarStyle = spec.toolbarStyle
        window.appearance = NSAppearance(named: spec.appearance)
        if spec.windowTitle != nil {
            window.backgroundColor = .windowBackgroundColor
        }
        window.contentViewController = controller
        window.setContentSize(spec.size)
        window.orderBack(nil)
        return window
    }

    static func render<Content: View>(_ rootView: Content, spec: StudioRenderSpec) -> StudioRenderResult {
        let window = makeWindow(rootView: rootView, spec: spec)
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
        if let png = bitmap.representation(using: .png, properties: [:]) {
            writeSnapshotIfRequested(png, name: spec.name)
        }
        return StudioRenderResult(
            width: bitmap.pixelsWide,
            height: bitmap.pixelsHigh,
            uniqueColors: sampledColors(bitmap),
            windowWidth: window.frame.width,
            backingScale: window.backingScaleFactor
        )
    }

    static func writeSnapshotIfRequested(_ pngData: Data, name: String) {
        guard let outputPath = ProcessInfo.processInfo.environment["PLAYCOVER_UI_SNAPSHOT_DIR"],
              !outputPath.isEmpty else { return }
        let outputDir = URL(fileURLWithPath: outputPath, isDirectory: true)
        try? FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
        try? pngData.write(to: outputDir.appendingPathComponent("\(name).png"), options: .atomic)
    }

    static func sampledColors(_ bitmap: NSBitmapImageRep) -> Int {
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

    static func inject<Content: View>(
        _ content: Content,
        deps: PlayCoverDependencies,
        navState: AppNavigationState,
        locale: Locale? = Locale(identifier: "en"),
        highContrast: Bool = false
    ) -> some View {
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
            .environment(navState)
            .modifier(OptionalLocaleModifier(locale: locale))
            .environment(\.mcForceHighContrast, highContrast)
    }

    @discardableResult
    static func assertRendered<Content: View>(_ view: Content, _ spec: StudioRenderSpec) -> StudioRenderResult {
        let metrics = render(view, spec: spec)
        #expect(metrics.width > 0, "Zero width bitmap for \(spec.name)")
        #expect(metrics.height > 0, "Zero height bitmap for \(spec.name)")
        #expect(metrics.uniqueColors > 15, "Snapshot \(spec.name) appears blank")
        return metrics
    }
}

@MainActor
class StudioBaseFixture {
    let suiteName: String
    let defaults: UserDefaults
    let deps: PlayCoverDependencies
    let navState = AppNavigationState()
    let tempDir: URL
    private(set) var trackedApps: [PlayApp] = []
    private(set) var trackedBundleIDs: [String] = []

    init(suiteName: String, defaults: UserDefaults, deps: PlayCoverDependencies, tempDir: URL) {
        self.suiteName = suiteName
        self.defaults = defaults
        self.deps = deps
        self.tempDir = tempDir
    }

    static func makeEnvironment(
        suiteName: String,
        tempPrefix: String
    ) throws -> (suiteName: String, defaults: UserDefaults, deps: PlayCoverDependencies, tempDir: URL) {
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(tempPrefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let deps = PlayCoverDependencies(userDefaults: defaults, loadInitialData: false, configureDiagnostics: false)
        deps.appIntegrity.integrityOff = false
        deps.startupAlerts.activeAlert = nil
        deps.keyCoverObservable.isKeyCoverUnlockingPromptShown = false
        deps.toastVM.isShown = false
        return (suiteName, defaults, deps, dir)
    }

    func trackApps(_ apps: [PlayApp]) {
        trackedApps.append(contentsOf: apps)
        trackedBundleIDs.append(contentsOf: apps.map(\.info.bundleIdentifier))
    }

    static func makeApp(_ spec: StudioAppSpec, in dir: URL, deps: PlayCoverDependencies) throws -> PlayApp {
        let appURL = dir.appendingPathComponent("\(spec.slug).app", isDirectory: true)
        try FileManager.default.createDirectory(at: appURL, withIntermediateDirectories: true)
        var plist: [String: Any] = [
            "CFBundleDisplayName": spec.name,
            "CFBundleName": spec.name,
            "CFBundleIdentifier": spec.bundleID,
            "CFBundleShortVersionString": spec.version,
            "CFBundleExecutable": spec.slug,
            "MinimumOSVersion": "17.0"
        ]
        if let iconData = spec.iconData {
            plist["CFBundleIconName"] = "AppIcon"
            try iconData.write(to: appURL.appendingPathComponent("AppIcon.png"))
        }
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
        try data.write(to: appURL.appendingPathComponent("Info.plist"))
        if let settingsURL = spec.settingsURL {
            let info = AppInfo(contentsOf: appURL.appendingPathComponent("Info.plist"))
            let isolatedSettings = AppSettings(
                settingsUrl: settingsURL,
                info: info,
                debounceInterval: 0.5,
                metalHUDExecutor: { _, _ in }
            )
            return PlayApp(appUrl: appURL, info: info, dependencies: deps, settings: isolatedSettings)
        }
        return PlayApp(appUrl: appURL, dependencies: deps)
    }

    static func makeGradientIcon(color: NSColor, size: Int = 96) throws -> Data {
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ), let context = NSGraphicsContext(bitmapImageRep: bitmap) else {
            throw NSError(domain: "StudioTestHarness", code: 1)
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        let side = CGFloat(size)
        let bounds = NSRect(x: 0, y: 0, width: side, height: side)
        let radius = side * 22.0 / 96.0
        NSGradient(starting: color, ending: .white)?.draw(
            in: NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius), angle: -45
        )
        NSGraphicsContext.restoreGraphicsState()
        return try #require(bitmap.representation(using: .png, properties: [:]))
    }

    func inject<Content: View>(
        _ content: Content,
        locale: Locale? = Locale(identifier: "en"),
        highContrast: Bool = false
    ) -> some View {
        StudioViewRenderer.inject(content, deps: deps, navState: navState, locale: locale, highContrast: highContrast)
    }

    func cleanup(discardPendingWrites: Bool = false, clearMetalHUDPrefs: Bool = false) {
        for app in trackedApps {
            if discardPendingWrites {
                app.settings.discardPendingWrites()
            } else {
                app.settings.flush()
            }
        }
        trackedApps.removeAll()
        for bundleID in trackedBundleIDs {
            let settingsURL = AppSettings.appSettingsDir
                .appendingPathComponent(bundleID).appendingPathExtension("plist")
            try? FileManager.default.removeItem(at: settingsURL)
            try? FileManager.default.removeItem(at: Keymapping.keymappingDir.appendingPathComponent(bundleID))
            if clearMetalHUDPrefs {
                CFPreferencesSetAppValue("MetalForceHudEnabled" as CFString, nil, bundleID as CFString)
                CFPreferencesAppSynchronize(bundleID as CFString)
            }
        }
        trackedBundleIDs.removeAll()
        try? FileManager.default.removeItem(at: tempDir)
        defaults.removePersistentDomain(forName: suiteName)
    }
}

@MainActor
private final class StudioLayoutFixture: StudioBaseFixture {
    let apps: [PlayApp]
    let sampleStoreItem: SourceAppsData

    init() throws {
        let env = try Self.makeEnvironment(
            suiteName: "app.makedie.MacOverCoreTests.StudioLayout",
            tempPrefix: "MacOverStudio"
        )
        let specs: [(String, String, String, NSColor)] = [
            ("aurora", "Aurora Tactics", "app.makedie.studio.aurora", .systemBlue),
            ("velvet", "Velvet Orbit", "app.makedie.studio.velvet", .systemPurple)
        ]
        apps = try specs.map { slug, name, bundleID, color in
            try Self.makeApp(StudioAppSpec(
                slug: slug,
                name: name,
                bundleID: bundleID,
                iconData: try Self.makeGradientIcon(color: color)
            ), in: env.tempDir, deps: env.deps)
        }
        sampleStoreItem = SourceAppsData(
            bundleID: "app.makedie.studio.catalog",
            name: "Starlight Atlas",
            version: "2.4.0",
            itunesLookup: "",
            link: "https://example.invalid/app.ipa",
            checksum: "e3b0c44298fc1c149afbf4c8996fb924"
        )
        super.init(suiteName: env.suiteName, defaults: env.defaults, deps: env.deps, tempDir: env.tempDir)
        trackApps(apps)
        apps[0].isRunning = true
        apps[1].applySettingsSummary(
            strictEmulationMode: true,
            effectiveIOSDeviceModel: "iPad17,3",
            pixelBudgetRatio: 0.88
        )
        deps.appsVM.updatingApps = false
        deps.appsVM.apps = apps
        deps.appsVM.applyFilter()
        deps.storeVM.sourcesApps = [sampleStoreItem]
    }
}

extension PlayCoverGlobalHostScope {
@Suite(.serialized)
@MainActor
struct StudioLayoutTests {
    @Test
    func studioRendersAcrossLightDarkAndHighContrastAtStandardWidth() throws {
        let fixture = try StudioLayoutFixture()
        defer { fixture.cleanup() }
        let shell = StudioShellState(userDefaults: fixture.defaults)
        let registry = MCWorkspaceModuleRegistry.standard()
        let size = NSSize(width: 1280, height: 800)

        let themes: [(String, NSAppearance.Name, Bool)] = [
            ("light", .aqua, false),
            ("dark", .darkAqua, false),
            ("hc_light", .aqua, true),
            ("hc_dark", .darkAqua, true)
        ]
        for (tag, appearance, highContrast) in themes {
            shell.isPaletteShown = false
            shell.isDockExpanded = false
            shell.navigate(to: .overview, navState: fixture.navState)
            StudioViewRenderer.assertRendered(
                fixture.inject(StudioRootView(shell: shell, registry: registry, autoFetchOnAppear: false),
                               highContrast: highContrast),
                StudioRenderSpec(name: "studio_1280_overview_\(tag)", size: size, appearance: appearance,
                                 highContrast: highContrast, delay: 0.55)
            )

            shell.navigate(to: .library, navState: fixture.navState)
            fixture.navState.selectedAppID = fixture.apps[0].id
            fixture.navState.showInspector = true
            StudioViewRenderer.assertRendered(
                fixture.inject(StudioRootView(shell: shell, registry: registry, autoFetchOnAppear: false),
                               highContrast: highContrast),
                StudioRenderSpec(name: "studio_1280_library_drawer_\(tag)", size: size, appearance: appearance,
                                 highContrast: highContrast, delay: 0.55)
            )
        }

        // Command Palette + Expanded Live Dock + Store Quick Look
        shell.navigate(to: .store(nil), navState: fixture.navState)
        fixture.navState.selectedStoreApp = fixture.sampleStoreItem
        fixture.navState.showInspector = true
        shell.isDockExpanded = true
        StudioViewRenderer.assertRendered(
            fixture.inject(StudioRootView(shell: shell, registry: registry, autoFetchOnAppear: false)),
            StudioRenderSpec(name: "studio_1280_store_dock_dark", size: size, appearance: .darkAqua, delay: 0.55)
        )

        shell.isDockExpanded = false
        shell.isPaletteShown = true
        StudioViewRenderer.assertRendered(
            fixture.inject(StudioRootView(shell: shell, registry: registry, autoFetchOnAppear: false)),
            StudioRenderSpec(name: "studio_1280_palette_light", size: size, appearance: .aqua, delay: 0.55)
        )
    }

    @Test
    func studioNarrowWindowMaintainsBoundsAcrossLightDarkAndHighContrast() throws {
        let fixture = try StudioLayoutFixture()
        defer { fixture.cleanup() }
        let shell = StudioShellState(userDefaults: fixture.defaults)
        let registry = MCWorkspaceModuleRegistry.standard()
        let size = NSSize(width: 1024, height: 677)

        let scenarios: [(String, () -> Void)] = [
            ("overview", {
                shell.navigate(to: .overview, navState: fixture.navState)
                fixture.navState.showInspector = false
            }),
            ("stage_configure", {
                shell.openStage(
                    for: fixture.apps[0],
                    tab: StudioStageTabID.configure,
                    section: StudioConfigureSection.display.rawValue,
                    navState: fixture.navState
                )
            }),
            ("network_studio", {
                shell.navigate(to: .module(StudioNetworkWorkbenchModule.moduleID), navState: fixture.navState)
            }),
            ("mcp_console", {
                shell.navigate(to: .module(StudioMCPServerModule.moduleID), navState: fixture.navState)
            })
        ]

        let themes: [(String, NSAppearance.Name, Bool)] = [
            ("light", .aqua, false),
            ("dark", .darkAqua, false),
            ("hc", .darkAqua, true)
        ]

        for (label, setup) in scenarios {
            setup()
            for (tag, appearance, highContrast) in themes {
                let metrics = StudioViewRenderer.assertRendered(
                    fixture.inject(StudioRootView(shell: shell, registry: registry, autoFetchOnAppear: false),
                                   highContrast: highContrast),
                    StudioRenderSpec(name: "studio_1024_\(label)_\(tag)", size: size, appearance: appearance,
                                     highContrast: highContrast, delay: 0.55)
                )
                #expect(metrics.windowWidth <= 1024.5, "\(label)_\(tag) expanded window to \(metrics.windowWidth)")
            }
        }
    }

    @Test
    func studioSourcesContainZeroClassicAndLegacyReferences() throws {
        let testFile = URL(fileURLWithPath: #filePath)
        let repoRoot = testFile.deletingLastPathComponent().deletingLastPathComponent()
        let roots = [
            repoRoot.appendingPathComponent("PlayCover/Views/Studio", isDirectory: true),
            repoRoot.appendingPathComponent("PlayCover/Views/DesignSystem", isDirectory: true)
        ]
        let forbiddenTokens = [
            "RootSplitView",
            "AppQuickInspector",
            "ConfigLivePreview",
            "StoreItemInspector",
            "MCPSettingsView",
            "ActivityCapsule",
            "SigningStatusCapsule",
            "IPADropOverlay",
            "MITMTrafficMonitorView",
            "mitm-monitor",
            "PlayAppContextMenu",
            "AddSourceView",
            "AdaptiveLeadingTrailingLayout",
            "AppConfigurationView",
            "ConfigOverviewPane",
            "ConfigDisplayPane",
            "ConfigDevicePane",
            "ConfigLocationPane",
            "ConfigCameraPane",
            "ConfigInputPane",
            "ConfigNetworkPane",
            "ConfigPluginsPane",
            "ConfigAdvancedPane",
            "ConfigInfoPane",
            "ConfigLabelFormatter",
            "ConfigBlockingTask",
            "StudioInspectorTelemetryPanel",
            "StudioNetworkWorkbenchView",
            "V11",
            "\"v11.",
            ".inspector(isPresented:",
            ".listStyle(.sidebar)"
        ]
        var violations: [String] = []
        var scannedCount = 0
        for root in roots {
            let enumerator = try #require(FileManager.default.enumerator(
                at: root, includingPropertiesForKeys: nil
            ))
            for case let fileURL as URL in enumerator where fileURL.pathExtension == "swift" {
                scannedCount += 1
                let contents = try String(contentsOf: fileURL, encoding: .utf8)
                let relative = fileURL.path.replacingOccurrences(of: repoRoot.path + "/", with: "")
                for token in forbiddenTokens where contents.contains(token) {
                    violations.append("\(relative): \(token)")
                }
            }
        }
        #expect(scannedCount >= 30, "Expected to scan all 1.1 Studio & DesignSystem sources")
        #expect(violations.isEmpty, "Classic UI leakage detected: \(violations.joined(separator: ", "))")
    }

    @Test
    func configureScrollSpyTracksTopmostAndBottomSections() {
        #expect(StudioConfigureScrollSpy.resolvedSection(minYs: [:], scrolledToBottom: false) == .display)
        #expect(StudioConfigureScrollSpy.resolvedSection(
            minYs: [.display: -320, .device: 18, .input: 360, .plugins: 720, .advanced: 1120, .telemetry: 1580],
            scrolledToBottom: false
        ) == .device)
        #expect(StudioConfigureScrollSpy.resolvedSection(
            minYs: [.display: -980, .device: -640, .input: -260, .plugins: 40, .advanced: 420, .telemetry: 860],
            scrolledToBottom: false
        ) == .plugins)
        // Bottom short sections (e.g. Telemetry) still activate when scrolled to bottom.
        #expect(StudioConfigureScrollSpy.resolvedSection(
            minYs: [.display: -1500, .device: -1100, .input: -760, .plugins: -390, .advanced: -10, .telemetry: 260],
            scrolledToBottom: true
        ) == .telemetry)
    }

    @Test
    func glassRailSelectedRowRendersCrisplyInDarkAndLight() {
        let groups = [
            MCRailGroup(id: "workspace", titleKey: "studio.sidebar.section.workspace", items: [
                MCRailItem(
                    id: "overview",
                    titleKey: "studio.rail.overview",
                    systemImage: "gauge.with.dots.needle.67percent"
                ),
                MCRailItem(
                    id: "library",
                    titleKey: "studio.rail.library",
                    systemImage: "square.grid.2x2",
                    badge: 1,
                    badgeTone: .positive
                ),
                MCRailItem(id: "store", titleKey: "studio.rail.store", systemImage: "arrow.down.circle")
            ]),
            MCRailGroup(id: "modules", titleKey: "studio.sidebar.section.modules", items: [
                MCRailItem(
                    id: "module:telemetry.monitor",
                    titleKey: "studio.rail.telemetry_monitor",
                    systemImage: "waveform.path.ecg.rectangle"
                ),
                MCRailItem(
                    id: "module:network.workbench",
                    titleKey: "studio.rail.network_workbench",
                    systemImage: "network.badge.shield.half.filled"
                ),
                MCRailItem(
                    id: "module:mcp.server",
                    titleKey: "studio.rail.mcp_server",
                    systemImage: "server.rack",
                    badge: 1,
                    badgeTone: .accent
                )
            ])
        ]
        for (name, appearance) in [("glass_rail_dark", NSAppearance.Name.darkAqua),
                                   ("glass_rail_light", NSAppearance.Name.aqua)] {
            let rail = MCGlassRail(groups: groups, selection: .constant("library")) {
                EmptyView()
            }
            .environment(\.locale, Locale(identifier: "zh-Hans"))
            .frame(width: 220, height: 420)
            .background(Color(nsColor: .windowBackgroundColor))

            let metrics = StudioViewRenderer.assertRendered(
                rail,
                StudioRenderSpec(name: name, size: NSSize(width: 220, height: 420), appearance: appearance, delay: 0.25)
            )
            #expect(metrics.uniqueColors > 20, "Rail snapshot \(name) lacks contrast")
        }
    }
}
}

final class TestVPhoneDaemonStub: MCVPhoneDaemonControlling, @unchecked Sendable {
    private let lock = Mutex<[(String, [String: MCJSONValue]?)]>([])
    private let health: MCVPhoneHealthStatus
    private let methods: Set<String>
    private let rpcHandler: @Sendable (String, [String: MCJSONValue]?) -> MCJSONValue
    private let foregroundAppPayload: MCJSONValue
    private let syslogText: String
    private let crashesPayload: MCJSONValue

    var recordedRPCs: [(String, [String: MCJSONValue]?)] {
        lock.withLock { $0 }
    }

    init(
        health: MCVPhoneHealthStatus = MCVPhoneHealthStatus(status: "ok"),
        methods: Set<String> = ["apps.list"],
        foregroundAppPayload: MCJSONValue = .object([:]),
        syslogText: String = "SpringBoard: UI stub syslog",
        crashesPayload: MCJSONValue = .array([]),
        rpcHandler: @escaping @Sendable (String, [String: MCJSONValue]?) -> MCJSONValue = { _, _ in .object([:]) }
    ) {
        self.health = health
        self.methods = methods
        self.foregroundAppPayload = foregroundAppPayload
        self.syslogText = syslogText
        self.crashesPayload = crashesPayload
        self.rpcHandler = rpcHandler
    }

    func healthStatus() async throws -> MCVPhoneHealthStatus { health }
    func methodsList() async throws -> Set<String> { methods }

    func rpc(
        method: String,
        params: [String: MCJSONValue]?,
        timeoutInterval: TimeInterval?
    ) async throws -> MCJSONValue {
        lock.withLock { $0.append((method, params)) }
        return rpcHandler(method, params)
    }

    func uploadFile(localURL: URL, guestPath: String, mode: String?) async throws {}
    func downloadFile(guestPath: String, localURL: URL) async throws {}

    func spawnProcess(executable: String, arguments: [String], timeoutMs: Int?) async throws -> MCJSONValue {
        .object(["stdout": .string("ok")])
    }

    func listCAs() async throws -> MCJSONValue { .array([]) }
    func foregroundApp() async throws -> MCJSONValue { foregroundAppPayload }
    func syslog(seconds: Int) async throws -> String { syslogText }
    func crashes(bundleID: String?) async throws -> MCJSONValue { crashesPayload }
}

final class TestVPhoneSocketStub: MCVPhoneSocketControlling, @unchecked Sendable {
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

final class TestVPhoneBackendDriverStub: MCContainerBackendDriver, @unchecked Sendable {
    let driverName: String
    let vphoneRootURL: URL
    let daemon: TestVPhoneDaemonStub
    private let snapshots: [MCContainerSnapshotRecord]
    private let stopDelaySeconds: Double
    private let useMachinesSubdirInSocketPath: Bool
    private let socketClientFactory: @Sendable () -> any MCVPhoneSocketControlling

    init(
        driverName: String,
        vphoneRootURL: URL,
        daemon: TestVPhoneDaemonStub,
        snapshots: [MCContainerSnapshotRecord] = [],
        stopDelaySeconds: Double = 0,
        useMachinesSubdirInSocketPath: Bool = true,
        socketClientFactory: @escaping @Sendable () -> any MCVPhoneSocketControlling = { TestVPhoneSocketStub() }
    ) {
        self.driverName = driverName
        self.vphoneRootURL = vphoneRootURL
        self.daemon = daemon
        self.snapshots = snapshots
        self.stopDelaySeconds = stopDelaySeconds
        self.useMachinesSubdirInSocketPath = useMachinesSubdirInSocketPath
        self.socketClientFactory = socketClientFactory
    }

    static func offlineUI(vphoneRootURL: URL) -> TestVPhoneBackendDriverStub {
        TestVPhoneBackendDriverStub(
            driverName: "ui-stub",
            vphoneRootURL: vphoneRootURL,
            daemon: TestVPhoneDaemonStub(),
            snapshots: [MCContainerSnapshotRecord(name: "snap1")],
            useMachinesSubdirInSocketPath: false
        )
    }

    static func mockContainerMCP(
        vphoneRootURL: URL,
        stopDelaySeconds: Double = 0
    ) -> TestVPhoneBackendDriverStub {
        let daemon = TestVPhoneDaemonStub(
            health: MCVPhoneHealthStatus(name: "vphoned", apiVersion: 1, status: "ok"),
            methods: ["ui.tree", "input.tap", "screen.screenshot"],
            foregroundAppPayload: .object(["bundle_id": .string("com.example.vapp")]),
            syslogText: "com.example.vapp[123]: ready\nother: ignore",
            crashesPayload: .array([.string("crash1.ips")]),
            rpcHandler: { method, _ in
                switch method {
                case "device.screen":
                    return .object(["point_width": .number(400), "point_height": .number(800)])
                case "ui.tree":
                    return .object([
                        "elements": .array([
                            .object([
                                "id": .string("play-btn"),
                                "role": .string("AXButton"),
                                "label": .string("Play"),
                                "frame": .object([
                                    "x": .number(100), "y": .number(300),
                                    "width": .number(200), "height": .number(60)
                                ])
                            ])
                        ])
                    ])
                case "screen.screenshot":
                    return .object([
                        "base64": .string("AAAA"),
                        "mime_type": .string("image/jpeg"),
                        "width": .integer(800),
                        "height": .integer(1600),
                        "point_width": .number(400),
                        "point_height": .number(800),
                        "coordinate_scale": .number(2)
                    ])
                default:
                    return .object(["ok": .bool(true)])
                }
            }
        )
        return TestVPhoneBackendDriverStub(
            driverName: "mock",
            vphoneRootURL: vphoneRootURL,
            daemon: daemon,
            stopDelaySeconds: stopDelaySeconds,
            useMachinesSubdirInSocketPath: true,
            socketClientFactory: { MCVPhoneSocketClient() }
        )
    }

    func socketPath(forVMNamed vmName: String) -> String {
        useMachinesSubdirInSocketPath
            ? vphoneRootURL.appendingPathComponent("machines/\(vmName)/vphone.sock").path
            : machinesDirectoryURL.appendingPathComponent("\(vmName)/vphone.sock").path
    }
    func prepareBaseVM(_ request: MCPrepareBaseVMRequest) async throws {}
    func cloneVM(sourceVMName: String, targetVMName: String, newIdentity: Bool) async throws {}
    func launchVM(_ request: MCVMLaunchRequest) async throws {}
    func stopVM(vmName: String) async throws {
        if stopDelaySeconds > 0 {
            try? await Task.sleep(nanoseconds: UInt64(stopDelaySeconds * 1_000_000_000))
        }
    }
    func pauseVM(vmName: String) async throws {}
    func resumeVM(vmName: String) async throws {}
    func deleteVM(vmName: String) async throws {}
    func rebaseVM(vmName: String, ontoBaseVMName: String) async throws {}
    func snapshotCreate(vmName: String, snapshotName: String) async throws {}
    func snapshotList(vmName: String) async throws -> [MCContainerSnapshotRecord] { snapshots }
    func snapshotRevert(vmName: String, snapshotName: String) async throws {}
    func snapshotDelete(vmName: String, snapshotName: String) async throws {}
    func exportVM(vmName: String, outputArchiveURL: URL, maxCompression: Bool) async throws {}
    func importVM(archiveURL: URL, targetVMName: String) async throws {}
    func daemonClient(port: UInt16, token: String) throws -> any MCVPhoneDaemonControlling { daemon }
    func socketClient() -> any MCVPhoneSocketControlling { socketClientFactory() }
}
