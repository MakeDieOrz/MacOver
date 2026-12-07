import AppKit
import Foundation
import PlayCoverCore
import PlayCoverMCP
import PlayCoverNetwork
import PlayCoverTelemetry
import PlayCoverUI
import SwiftUI
import Testing
@testable import PlayCover

@MainActor
private final class StudioTelemetryFixture {
    private static let suiteName = "app.makedie.MacOverCoreTests.StudioTelemetryViews"

    let defaults: UserDefaults
    let deps: PlayCoverDependencies
    let navState = AppNavigationState()
    let app: PlayApp
    let bundleID = "app.makedie.studiotelemetry.demo"
    let trafficEntries: [MITMCaptureEntry]
    private let tempDir: URL

    init() throws {
        let defaults = try #require(UserDefaults(suiteName: Self.suiteName))
        defaults.removePersistentDomain(forName: Self.suiteName)
        self.defaults = defaults
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacOverStudioTelemetry-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDir = dir

        let deps = PlayCoverDependencies(userDefaults: defaults, loadInitialData: false, configureDiagnostics: false)
        deps.appIntegrity.integrityOff = false
        deps.startupAlerts.activeAlert = nil
        deps.keyCoverObservable.isKeyCoverUnlockingPromptShown = false
        deps.toastVM.isShown = false
        self.deps = deps

        let appURL = dir.appendingPathComponent("telemetry.app", isDirectory: true)
        try FileManager.default.createDirectory(at: appURL, withIntermediateDirectories: true)
        let plist: [String: Any] = [
            "CFBundleDisplayName": "Telemetry Arena",
            "CFBundleName": "Telemetry Arena",
            "CFBundleIdentifier": bundleID,
            "CFBundleShortVersionString": "2.0.0",
            "CFBundleExecutable": "telemetry",
            "MinimumOSVersion": "17.0"
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
        try data.write(to: appURL.appendingPathComponent("Info.plist"))
        app = PlayApp(appUrl: appURL, dependencies: deps)
        app.isRunning = true
        deps.appsVM.updatingApps = false
        deps.appsVM.apps = [app]
        deps.appsVM.applyFilter()

        trafficEntries = Self.makeTraffic(bundleID: bundleID)
        populateTelemetry(into: deps.telemetryStore)
        populateMCP(into: deps.mcpCoordinator)
    }

    func cleanup() {
        app.settings.flush()
        let settingsURL = AppSettings.appSettingsDir
            .appendingPathComponent(bundleID).appendingPathExtension("plist")
        try? FileManager.default.removeItem(at: settingsURL)
        try? FileManager.default.removeItem(at: Keymapping.keymappingDir.appendingPathComponent(bundleID))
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
            .environment(navState)
            .environment(\.locale, Locale(identifier: "en"))
    }

    func moduleContext() -> MCWorkspaceModuleContext {
        MCWorkspaceModuleContext(
            dependencies: deps,
            navigate: { _ in },
            openWorkbench: { _, _ in }
        )
    }

    private func populateTelemetry(into store: TelemetryStore) {
        let now = Date()
        let tier0 = ProcessTier0Metrics(
            pid: 4242,
            sampledAt: now,
            cpuPercent: 82.4,
            hostCPUPercent: 18.2,
            threadCount: 24,
            physFootprintBytes: 1_850_000_000,
            peakFootprintBytes: 2_100_000_000,
            spoofedRamBytes: 4_000_000_000,
            jetsamUsageRatio: 0.46,
            jetsamPressure: .nominal,
            diskReadBytesPerSec: 1_200_000,
            diskWriteBytesPerSec: 450_000,
            logicalWriteBytesTotal: 128_000_000,
            idleWakeupsPerSec: 34.0,
            activeSocketCount: 6
        )
        let probes = (0..<ShieldProbeCatalog.probes.count).map { UInt64(($0 + 1) * 17) }
        let tier1 = Tier1ShmSnapshot(
            pid: 4242,
            flags: [.shmActive, .bypassEnabled, .svcActive, .netRulesActive],
            sequence: 120,
            lastUpdateContinuousNs: 5_000_000_000,
            startContinuousNs: 1_000_000_000,
            spoofedRamBytes: 4_000_000_000,
            targetFps: 60,
            svcPatchedSitesCount: 14,
            coercedMachine: "iPad16,3",
            coercedIOSVersion: "18.3",
            presentedFps: 59.4,
            frameTimeP95Us: 16_900,
            frameTimeP99Us: 18_200,
            hitchesTotal: 3,
            gpuFrameUs: 7_400,
            kernelWaitUs: 1_100,
            shaderCompileCount: 42,
            maxSingleCompileUs: 12_500,
            shaderCompileTotalUs: 185_000,
            drawableWidth: 2560,
            drawableHeight: 1440,
            drawableScale: 2.0,
            logicalWidth: 1280,
            logicalHeight: 720,
            inputLatencyP95Us: 3_200,
            inputEventsPerSec: 120,
            svcTrapsPerSec: 8,
            svcTrapsTotal: 1_280,
            svcBlockedSyscallCount: 4,
            inprocUrlBlocked: 19,
            inprocDnsBlocked: 7,
            inprocMock200: 3,
            bridgeConnected: true,
            bridgeRpcCount: 12,
            shieldProbes: probes,
            topSvc: [
                TelemetryHotEntry(keyID: 202, name: "sysctl", hits: 640),
                TelemetryHotEntry(keyID: 26, name: "ptrace", hits: 12)
            ],
            topSysctl: [
                TelemetryHotEntry(keyID: 1, name: "hw.machine", hits: 420),
                TelemetryHotEntry(keyID: 2, name: "kern.proc", hits: 95)
            ],
            recentEvents: [
                TelemetryRingEvent(timestampNs: 4_900_000_000, kind: 1, probeOrID: 5, durationUs: 18, detailU64: 0),
                TelemetryRingEvent(timestampNs: 4_950_000_000, kind: 2, probeOrID: 26, durationUs: 11, detailU64: 1)
            ],
            droppedEvents: 2,
            isStale: false
        )
        let domains = ShieldProbeCatalog.domains.map { def in
            ShieldDomainSummary(
                domainID: def.id,
                code: def.code,
                routineHits: UInt64((def.id + 1) * 40),
                securityHits: UInt64((def.id % 3) * 15),
                totalHits: UInt64((def.id + 1) * 40 + (def.id % 3) * 15),
                deltaPerSec: Double(def.id) * 1.4
            )
        }
        let counters = NetworkTrafficCountersSnapshot(
            bundleID: bundleID,
            rxBytesTotal: 14_500_000,
            txBytesTotal: 2_300_000,
            activeConnections: 4,
            totalRequests: 240,
            blockedCount: 18,
            mock200Count: 2,
            mitmCount: 190,
            passthroughCount: 30
        )
        let network = AppNetworkTelemetrySnapshot(
            counters: counters,
            rxBytesPerSec: 320_000,
            txBytesPerSec: 64_000,
            inprocUrlBlocked: 19,
            inprocDnsBlocked: 7,
            inprocMock200: 3
        )
        store.snapshots[bundleID] = AppTelemetrySnapshot(
            bundleID: bundleID,
            pid: 4242,
            sampledAt: now,
            tier0: tier0,
            tier1: tier1,
            shieldDomains: domains,
            totalShieldHits: domains.reduce(0) { $0 + $1.totalHits },
            securityProbesPerSec: 12.6,
            probeIntensity: .activeAntiCheat,
            network: network,
            lastLaunchDurationMs: 680,
            usedFastPathLaunch: true
        )
        var historyPoints: [TelemetryHistoryPoint] = []
        historyPoints.reserveCapacity(60)
        for step in 0..<60 {
            let offset = Double(step - 60)
            let fpsValue = 55.0 + Double(step % 6)
            let cpuValue = 72.0 + Double(step % 15)
            let memValue = 1700.0 + Double(step) * 2.5
            let gpuValue = 6.5 + Double(step % 4) * 0.4
            let rxRate = UInt64(250_000 + step * 1_500)
            let txRate = UInt64(48_000 + step * 300)
            let probeRate = 4.0 + Double(step % 10)
            historyPoints.append(TelemetryHistoryPoint(
                timestamp: now.addingTimeInterval(offset),
                fps: fpsValue,
                cpuPercent: cpuValue,
                memoryMB: memValue,
                gpuFrameMs: gpuValue,
                rxBytesPerSec: rxRate,
                txBytesPerSec: txRate,
                securityProbesPerSec: probeRate
            ))
        }
        store.histories[bundleID] = historyPoints
        store.storageBreakdowns[bundleID] = AppStorageBreakdown(
            bundleID: bundleID,
            appBundleBytes: 1_400_000_000,
            guestDataBytes: 620_000_000,
            guestCachesBytes: 310_000_000,
            metalShaderCacheBytes: 145_000_000,
            backupsBytes: 90_000_000,
            metadataBytes: 12_000_000,
            sampledAt: now
        )
        let crashes = [
            IPSCrashSummary(
                id: "crash-1",
                bundleID: bundleID,
                processName: "telemetry",
                timestamp: now.addingTimeInterval(-3600),
                exceptionType: "EXC_BAD_ACCESS",
                signal: "SIGSEGV",
                terminationNamespace: "SIGNAL",
                terminationReason: "Segmentation fault: 11",
                blamedBinary: "telemetry",
                category: .guestApp,
                topFrames: ["0 telemetry 0x1040a1200 RenderLoop + 48", "1 libdispatch.dylib _dispatch_client_callout"],
                filePath: "/tmp/demo-1.ips"
            ),
            IPSCrashSummary(
                id: "crash-2",
                bundleID: bundleID,
                processName: "telemetry",
                timestamp: now.addingTimeInterval(-7200),
                exceptionType: "EXC_RESOURCE",
                signal: "SIGKILL",
                terminationNamespace: "JETSAM",
                terminationReason: "per-process-limit",
                blamedBinary: "PlayTools",
                category: .jetsamMemory,
                topFrames: ["0 PlayTools 0x108001000 MemoryHook + 12"],
                filePath: "/tmp/demo-2.ips"
            )
        ]
        store.crashSummaries[bundleID] = crashes
        store.recentGlobalCrashes = crashes
        store.hostGPU = HostGPUMetrics(
            sampledAt: now,
            acceleratorName: "Apple M4 GPU",
            deviceUtilizationPercent: 46,
            rendererUtilizationPercent: 38,
            tilerUtilizationPercent: 21,
            inUseSystemMemoryBytes: 3_200_000_000,
            allocSystemMemoryBytes: 4_800_000_000,
            hostThermalState: "fair",
            hostMemoryPressure: "nominal"
        )
        store.alerts = [
            TelemetryHealthAlert(
                id: "alert-1",
                bundleID: bundleID,
                severity: .warning,
                code: "PROBE_SPIKE",
                detail: "Elevated sysctl probe cadence"
            )
        ]
    }

    private func populateMCP(into coordinator: MCPHostCoordinator) {
        coordinator.recordToolCall(
            name: "macover_apps",
            arguments: ["bundleID": .string(bundleID)],
            startedAt: Date().addingTimeInterval(-0.04),
            result: .text("ok")
        )
        coordinator.recordToolCall(
            name: "macover_ui_snapshot",
            arguments: ["bundleID": .string(bundleID)],
            startedAt: Date().addingTimeInterval(-0.02),
            result: .text("timeout", isError: true)
        )
    }

    private static func makeTraffic(bundleID: String) -> [MITMCaptureEntry] {
        [
            MITMCaptureEntry(
                bundleID: bundleID,
                method: "GET",
                scheme: "https",
                host: "api.example.invalid",
                port: 443,
                path: "/v2/session/config",
                urlString: "https://api.example.invalid/v2/session/config",
                requestHeaders: ["Accept": "application/json"],
                statusCode: 200,
                responseHeaders: ["Content-Type": "application/json"],
                responseBody: Data("{\"ok\":true,\"region\":\"us\"}".utf8),
                durationMs: 42,
                disposition: .decrypted
            ),
            MITMCaptureEntry(
                bundleID: bundleID,
                method: "POST",
                scheme: "https",
                host: "ads.tracker.invalid",
                port: 443,
                path: "/collect",
                urlString: "https://ads.tracker.invalid/collect",
                statusCode: 403,
                durationMs: 2,
                disposition: .blocked
            ),
            MITMCaptureEntry(
                bundleID: bundleID,
                method: "CONNECT",
                scheme: "https",
                host: "cdn.assets.invalid",
                port: 443,
                path: "/",
                urlString: "https://cdn.assets.invalid/",
                durationMs: 18,
                disposition: .tunnel
            ),
            MITMCaptureEntry(
                bundleID: bundleID,
                method: "GET",
                scheme: "https",
                host: "edge.fail.invalid",
                port: 443,
                path: "/health",
                urlString: "https://edge.fail.invalid/health",
                durationMs: 120,
                disposition: .error,
                errorDescription: "TLS handshake failed"
            )
        ]
    }
}

@MainActor
private enum StudioTelemetryRenderer {
    static func render<Content: View>(
        _ view: Content,
        size: NSSize = NSSize(width: 960, height: 680),
        appearance: NSAppearance.Name = .darkAqua
    ) -> (width: Int, height: Int, uniqueColors: Int) {
        let scheme: ColorScheme = appearance == .darkAqua ? .dark : .light
        let controller = NSHostingController(rootView: view.preferredColorScheme(scheme))
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        window.contentViewController = controller
        window.setContentSize(size)
        window.orderBack(nil)
        defer { window.close() }
        RunLoop.main.run(until: Date().addingTimeInterval(0.35))
        window.layoutIfNeeded()
        window.displayIfNeeded()
        guard let target = window.contentView?.superview ?? window.contentView,
              let bitmap = target.bitmapImageRepForCachingDisplay(in: target.bounds) else {
            return (0, 0, 0)
        }
        window.effectiveAppearance.performAsCurrentDrawingAppearance {
            target.cacheDisplay(in: target.bounds, to: bitmap)
        }
        var colors = Set<UInt32>()
        let stepX = max(1, bitmap.pixelsWide / 32)
        let stepY = max(1, bitmap.pixelsHigh / 32)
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
        return (bitmap.pixelsWide, bitmap.pixelsHigh, colors.count)
    }
}

extension PlayCoverGlobalHostScope {
@Suite(.serialized)
@MainActor
struct StudioTelemetryViewsTests {
    @Test
    func telemetryViewsRenderNonBlankWithFakeFixtures() throws {
        let fixture = try StudioTelemetryFixture()
        defer { fixture.cleanup() }
        let context = fixture.moduleContext()

        let views: [(String, AnyView, NSSize)] = [
            ("performance", AnyView(StudioPerformanceView(app: fixture.app)), NSSize(width: 980, height: 700)),
            ("shield", AnyView(StudioShieldMatrixView(app: fixture.app)), NSSize(width: 980, height: 700)),
            ("storage", AnyView(StudioStorageView(app: fixture.app)), NSSize(width: 920, height: 640)),
            ("crashes_app", AnyView(StudioCrashAttributionView(bundleID: fixture.bundleID)), NSSize(width: 920, height: 640)),
            ("crashes_global", AnyView(StudioCrashAttributionView(bundleID: nil)), NSSize(width: 640, height: 640)),
            ("fleet", AnyView(StudioFleetMonitorView(context: context)), NSSize(width: 980, height: 700)),
            ("network_studio", AnyView(NetworkStudioView(context: context)), NSSize(width: 980, height: 700)),
            (
                "traffic_full",
                AnyView(StudioTrafficBrowser(entries: fixture.trafficEntries, bundleID: fixture.bundleID)),
                NSSize(width: 960, height: 640)
            ),
            (
                "traffic_compact",
                AnyView(StudioTrafficBrowser(entries: fixture.trafficEntries, bundleID: fixture.bundleID, compact: true)),
                NSSize(width: 680, height: 500)
            ),
            ("mcp_console", AnyView(StudioMCPConsoleView(context: context)), NSSize(width: 960, height: 680)),
            ("diagnostics", AnyView(StudioDiagnosticsConsoleView(context: context)), NSSize(width: 960, height: 680)),
            ("dock_console", AnyView(StudioDockConsole().padding(12)), NSSize(width: 780, height: 170)),
            ("drop_target", AnyView(StudioDropTargetOverlay()), NSSize(width: 640, height: 420)),
            ("source_popover", AnyView(StudioSourceManagerPopover(isPresented: .constant(true))), NSSize(width: 480, height: 320))
        ]

        for (index, item) in views.enumerated() {
            let appearance: NSAppearance.Name = index.isMultiple(of: 2) ? .darkAqua : .aqua
            let result = StudioTelemetryRenderer.render(
                fixture.inject(item.1),
                size: item.2,
                appearance: appearance
            )
            #expect(result.width > 0, "Zero width for \(item.0)")
            #expect(result.height > 0, "Zero height for \(item.0)")
            #expect(result.uniqueColors > 15, "View \(item.0) rendered blank")
        }
    }

    @Test
    func telemetryModelsAndFiltersAreDeterministic() {
        // FPS histogram (7 bands: <30, 30–45, 45–58, 58–62, 62–90, 90–118, ≥118) & tones
        let bins = StudioPerformanceModel.fpsBins([0, 24, 38, 52, 59, 60, 75, 102, 118])
        #expect(bins.map(\.count) == [1, 1, 1, 2, 1, 1, 1])
        #expect(StudioPerformanceModel.fpsTone(60, target: 60) == .positive)
        #expect(StudioPerformanceModel.fpsTone(48, target: 60) == .caution)
        #expect(StudioPerformanceModel.fpsTone(25, target: 60) == .critical)
        #expect(StudioPerformanceModel.fpsTone(0, target: 60) == .neutral)

        // Storage 5-bucket breakdown
        let breakdown = AppStorageBreakdown(
            bundleID: "app.test",
            appBundleBytes: 500,
            guestDataBytes: 250,
            guestCachesBytes: 150,
            metalShaderCacheBytes: 60,
            backupsBytes: 75,
            metadataBytes: 25
        )
        let buckets = StudioStorageModel.buckets(breakdown)
        #expect(buckets.count == 5)
        #expect(StudioStorageModel.fraction(500, of: breakdown.totalBytes) == 0.5)
        #expect(StudioStorageModel.fraction(10, of: 0) == 0)

        // Crash attribution mapping & summary
        #expect(StudioCrashModel.titleKey(.playToolsHook) == "studio.crash.category.playToolsHook")
        #expect(StudioCrashModel.tone(.jetsamMemory) == .critical)
        #expect(StudioCrashModel.tone(.userPlugin) == .caution)
        #expect(StudioCrashModel.tone(.guestApp) == .caution)
        #expect(StudioCrashModel.tone(.unknown) == .neutral)
        let crash = IPSCrashSummary(
            id: "c1", bundleID: "app.test", processName: "Demo", timestamp: Date(),
            exceptionType: "EXC_CRASH", signal: "SIGABRT", terminationNamespace: "SIGNAL",
            terminationReason: "abort", blamedBinary: "Demo", category: .guestApp,
            topFrames: [], filePath: "/tmp/c1.ips"
        )
        #expect(StudioCrashModel.summary(crash).contains("EXC_CRASH"))

        // Traffic filters, tones and rule formatting
        let entries = [
            MITMCaptureEntry(
                bundleID: "a", method: "GET", scheme: "https", host: "api.test", port: 443,
                path: "/ok", urlString: "https://api.test/ok", statusCode: 200, durationMs: 10, disposition: .decrypted
            ),
            MITMCaptureEntry(
                bundleID: "a", method: "POST", scheme: "https", host: "ads.test", port: 443,
                path: "/track", urlString: "https://ads.test/track", durationMs: 1, disposition: .blocked
            ),
            MITMCaptureEntry(
                bundleID: "a", method: "GET", scheme: "https", host: "err.test", port: 443,
                path: "/fail", urlString: "https://err.test/fail", durationMs: 5, disposition: .error
            )
        ]
        #expect(StudioTrafficModel.filtered(entries, filter: .blocked, query: "").count == 1)
        #expect(StudioTrafficModel.filtered(entries, filter: .all, query: "api.test").count == 1)
        #expect(StudioTrafficModel.tone(for: entries[0]) == .positive)
        #expect(StudioTrafficModel.tone(for: entries[1]) == .critical)
        #expect(StudioTrafficModel.tone(for: entries[2]) == .critical)
        #expect(StudioTrafficModel.blockRule(for: "ads.test") == "||ads.test^")
        #expect(StudioTrafficModel.allowRule(for: "api.test") == "@@||api.test^")

        // Diagnostics log filter
        let sampleLog = "[INFO] Started\n[WARN] Slow shader\n[ERROR] Socket failed\n[INFO] Ready"
        #expect(StudioLogFilter.lines(in: sampleLog, filter: .all, query: "").count == 4)
        #expect(StudioLogFilter.lines(in: sampleLog, filter: .warnings, query: "").count == 2)
        #expect(StudioLogFilter.lines(in: sampleLog, filter: .errors, query: "").count == 1)
        #expect(StudioLogFilter.lines(in: sampleLog, filter: .all, query: "shader") == ["[WARN] Slow shader"])
    }
}
}
