import AppKit
import Foundation
import PlayCoverCore
import PlayCoverUI
import SwiftUI
import Testing
@testable import PlayCover

private struct V11StudioSpec {
    let name: String
    let size: NSSize
    let appearance: NSAppearance.Name
    var highContrast = false
    var delay: TimeInterval = 0.55
}

private struct V11StudioMetrics {
    let width: Int
    let height: Int
    let uniqueColors: Int
    let windowWidth: CGFloat
    let backingScale: CGFloat
}

private final class V11StudioWindow: NSWindow {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

@MainActor
private final class V11StudioFixture {
    private static let suiteName = "app.makedie.MacOverCoreTests.V11StudioLayout"

    let defaults: UserDefaults
    let deps: PlayCoverDependencies
    let navState = AppNavigationState()
    let apps: [PlayApp]
    let sampleStoreItem: SourceAppsData
    private let tempDir: URL
    private let bundleIDs: [String]

    init() throws {
        let defaults = try #require(UserDefaults(suiteName: Self.suiteName))
        defaults.removePersistentDomain(forName: Self.suiteName)
        self.defaults = defaults
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacOverV11Studio-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDir = dir
        let deps = PlayCoverDependencies(userDefaults: defaults, loadInitialData: false, configureDiagnostics: false)
        deps.appIntegrity.integrityOff = false
        deps.startupAlerts.activeAlert = nil
        deps.keyCoverObservable.isKeyCoverUnlockingPromptShown = false
        deps.toastVM.isShown = false
        deps.uiPreferences.uiMode = .nextGen11Beta
        self.deps = deps

        let specs: [(String, String, String, NSColor)] = [
            ("aurora", "Aurora Tactics", "app.makedie.studio.aurora", .systemBlue),
            ("velvet", "Velvet Orbit", "app.makedie.studio.velvet", .systemPurple)
        ]
        bundleIDs = specs.map(\.2)
        apps = try specs.map { slug, name, bundleID, color in
            try Self.makeApp(slug: slug, name: name, bundleID: bundleID, color: color, dir: dir, deps: deps)
        }
        apps[0].isRunning = true
        apps[1].applySettingsSummary(
            strictEmulationMode: true,
            effectiveIOSDeviceModel: "iPad17,3",
            pixelBudgetRatio: 0.88
        )
        deps.appsVM.updatingApps = false
        deps.appsVM.apps = apps
        deps.appsVM.applyFilter()

        sampleStoreItem = SourceAppsData(
            bundleID: "app.makedie.studio.catalog",
            name: "Starlight Atlas",
            version: "2.4.0",
            itunesLookup: "",
            link: "https://example.invalid/app.ipa",
            checksum: "e3b0c44298fc1c149afbf4c8996fb924"
        )
        deps.storeVM.sourcesApps = [sampleStoreItem]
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

    func inject<Content: View>(_ content: Content, highContrast: Bool = false) -> some View {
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
            .environment(\.mcForceHighContrast, highContrast)
    }

    private static func makeApp(
        slug: String, name: String, bundleID: String, color: NSColor, dir: URL, deps: PlayCoverDependencies
    ) throws -> PlayApp {
        let appURL = dir.appendingPathComponent("\(slug).app", isDirectory: true)
        try FileManager.default.createDirectory(at: appURL, withIntermediateDirectories: true)
        let plist: [String: Any] = [
            "CFBundleDisplayName": name, "CFBundleName": name, "CFBundleIdentifier": bundleID,
            "CFBundleShortVersionString": "1.2.0", "CFBundleExecutable": slug,
            "MinimumOSVersion": "17.0", "CFBundleIconName": "AppIcon"
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
        try data.write(to: appURL.appendingPathComponent("Info.plist"))
        try makeIcon(color: color).write(to: appURL.appendingPathComponent("AppIcon.png"))
        return PlayApp(appUrl: appURL, dependencies: deps)
    }

    private static func makeIcon(color: NSColor) throws -> Data {
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 96, pixelsHigh: 96, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ), let context = NSGraphicsContext(bitmapImageRep: bitmap) else {
            throw NSError(domain: "V11StudioLayoutTests", code: 1)
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        let bounds = NSRect(x: 0, y: 0, width: 96, height: 96)
        NSGradient(starting: color, ending: .white)?.draw(
            in: NSBezierPath(roundedRect: bounds, xRadius: 22, yRadius: 22), angle: -45
        )
        NSGraphicsContext.restoreGraphicsState()
        return try #require(bitmap.representation(using: .png, properties: [:]))
    }
}

@MainActor
private enum V11StudioRenderer {
    static func render<Content: View>(_ rootView: Content, spec: V11StudioSpec) -> V11StudioMetrics {
        let scheme: ColorScheme = spec.appearance == .darkAqua ? .dark : .light
        let controller = NSHostingController(rootView: rootView.preferredColorScheme(scheme))
        let window = V11StudioWindow(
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
            return V11StudioMetrics(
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
        return V11StudioMetrics(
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
struct V11StudioLayoutTests {
    @Test
    func studioRendersAcrossLightDarkAndHighContrastAtStandardWidth() throws {
        let fixture = try V11StudioFixture()
        defer { fixture.cleanup() }
        let shell = V11ShellState(userDefaults: fixture.defaults)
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
            assertRendered(
                fixture.inject(V11RootView(shell: shell, registry: registry, autoFetchOnAppear: false),
                               highContrast: highContrast),
                V11StudioSpec(name: "studio_1280_overview_\(tag)", size: size, appearance: appearance,
                              highContrast: highContrast)
            )

            shell.navigate(to: .library, navState: fixture.navState)
            fixture.navState.selectedAppID = fixture.apps[0].id
            fixture.navState.showInspector = true
            assertRendered(
                fixture.inject(V11RootView(shell: shell, registry: registry, autoFetchOnAppear: false),
                               highContrast: highContrast),
                V11StudioSpec(name: "studio_1280_library_drawer_\(tag)", size: size, appearance: appearance,
                              highContrast: highContrast)
            )
        }

        // Command Palette + Expanded Live Dock + Store Quick Look
        shell.navigate(to: .store(nil), navState: fixture.navState)
        fixture.navState.selectedStoreApp = fixture.sampleStoreItem
        fixture.navState.showInspector = true
        shell.isDockExpanded = true
        assertRendered(
            fixture.inject(V11RootView(shell: shell, registry: registry, autoFetchOnAppear: false)),
            V11StudioSpec(name: "studio_1280_store_dock_dark", size: size, appearance: .darkAqua)
        )

        shell.isDockExpanded = false
        shell.isPaletteShown = true
        assertRendered(
            fixture.inject(V11RootView(shell: shell, registry: registry, autoFetchOnAppear: false)),
            V11StudioSpec(name: "studio_1280_palette_light", size: size, appearance: .aqua)
        )
    }

    @Test
    func studioNarrowWindowMaintainsBoundsAcrossLightDarkAndHighContrast() throws {
        let fixture = try V11StudioFixture()
        defer { fixture.cleanup() }
        let shell = V11ShellState(userDefaults: fixture.defaults)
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
                    tab: V11StageTabID.configure,
                    section: V11ConfigureSection.display.rawValue,
                    navState: fixture.navState
                )
            }),
            ("network_studio", {
                shell.navigate(to: .module(V11NetworkWorkbenchModule.moduleID), navState: fixture.navState)
            }),
            ("mcp_console", {
                shell.navigate(to: .module(V11MCPServerModule.moduleID), navState: fixture.navState)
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
                let metrics = assertRendered(
                    fixture.inject(V11RootView(shell: shell, registry: registry, autoFetchOnAppear: false),
                                   highContrast: highContrast),
                    V11StudioSpec(name: "studio_1024_\(label)_\(tag)", size: size, appearance: appearance,
                                  highContrast: highContrast)
                )
                #expect(metrics.windowWidth <= 1024.5, "\(label)_\(tag) expanded window to \(metrics.windowWidth)")
            }
        }
    }

    @Test
    func v11SourcesContainZeroClassicComponentReferences() throws {
        let testFile = URL(fileURLWithPath: #filePath)
        let repoRoot = testFile.deletingLastPathComponent().deletingLastPathComponent()
        let roots = [
            repoRoot.appendingPathComponent("PlayCover/Views/V11Beta", isDirectory: true),
            repoRoot.appendingPathComponent("PlayCover/Views/DesignSystem", isDirectory: true)
        ]
        let forbiddenTokens = [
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
            "V11InspectorTelemetryPanel",
            "V11NetworkWorkbenchView",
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
                if fileURL.lastPathComponent != "MacOverShellRouter.swift",
                   contents.contains("RootSplitView") {
                    violations.append("\(relative): RootSplitView")
                }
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
        #expect(V11ConfigureScrollSpy.resolvedSection(minYs: [:], scrolledToBottom: false) == .display)
        #expect(V11ConfigureScrollSpy.resolvedSection(
            minYs: [.display: -320, .device: 18, .input: 360, .plugins: 720, .advanced: 1120, .telemetry: 1580],
            scrolledToBottom: false
        ) == .device)
        #expect(V11ConfigureScrollSpy.resolvedSection(
            minYs: [.display: -980, .device: -640, .input: -260, .plugins: 40, .advanced: 420, .telemetry: 860],
            scrolledToBottom: false
        ) == .plugins)
        // Bottom short sections (e.g. Telemetry) still activate when scrolled to bottom.
        #expect(V11ConfigureScrollSpy.resolvedSection(
            minYs: [.display: -1500, .device: -1100, .input: -760, .plugins: -390, .advanced: -10, .telemetry: 260],
            scrolledToBottom: true
        ) == .telemetry)
    }

    @Test
    func glassRailSelectedRowRendersCrisplyInDarkAndLight() {
        let groups = [
            MCRailGroup(id: "workspace", titleKey: "v11.sidebar.section.workspace", items: [
                MCRailItem(
                    id: "overview",
                    titleKey: "v11.rail.overview",
                    systemImage: "gauge.with.dots.needle.67percent"
                ),
                MCRailItem(
                    id: "library",
                    titleKey: "v11.rail.library",
                    systemImage: "square.grid.2x2",
                    badge: 1,
                    badgeTone: .positive
                ),
                MCRailItem(id: "store", titleKey: "v11.rail.store", systemImage: "arrow.down.circle")
            ]),
            MCRailGroup(id: "modules", titleKey: "v11.sidebar.section.modules", items: [
                MCRailItem(
                    id: "module:telemetry.monitor",
                    titleKey: "v11.rail.telemetry_monitor",
                    systemImage: "waveform.path.ecg.rectangle"
                ),
                MCRailItem(
                    id: "module:network.workbench",
                    titleKey: "v11.rail.network_workbench",
                    systemImage: "network.badge.shield.half.filled"
                ),
                MCRailItem(
                    id: "module:mcp.server",
                    titleKey: "v11.rail.mcp_server",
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

            let metrics = assertRendered(
                rail,
                V11StudioSpec(name: name, size: NSSize(width: 220, height: 420), appearance: appearance, delay: 0.25)
            )
            #expect(metrics.uniqueColors > 20, "Rail snapshot \(name) lacks contrast")
        }
    }

    @discardableResult
    private func assertRendered<Content: View>(_ view: Content, _ spec: V11StudioSpec) -> V11StudioMetrics {
        let metrics = V11StudioRenderer.render(view, spec: spec)
        #expect(metrics.width > 0, "Zero width bitmap for \(spec.name)")
        #expect(metrics.height > 0, "Zero height bitmap for \(spec.name)")
        #expect(metrics.uniqueColors > 15, "Snapshot \(spec.name) appears blank")
        return metrics
    }
}
}
