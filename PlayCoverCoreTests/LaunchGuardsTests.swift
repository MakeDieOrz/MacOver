import AppKit
import Foundation
import MacOverVPhone
import PlayCoverCore
import PlayCoverMCP
import PlayCoverTelemetry
import Synchronization
import Testing
@testable import PlayCover

private final class MockContainerMCPDaemon: MCVPhoneDaemonControlling, @unchecked Sendable {
    private let lock = Mutex<[(String, [String: MCJSONValue]?)]>([])

    var recordedRPCs: [(String, [String: MCJSONValue]?)] {
        lock.withLock { $0 }
    }

    func healthStatus() async throws -> MCVPhoneHealthStatus {
        MCVPhoneHealthStatus(name: "vphoned", apiVersion: 1, status: "ok")
    }

    func health() async throws -> Bool { true }
    func methodsList() async throws -> Set<String> { ["ui.tree", "input.tap", "screen.screenshot"] }

    func rpc(method: String, params: [String: MCJSONValue]?) async throws -> MCJSONValue {
        lock.withLock { $0.append((method, params)) }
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

    func appsList(filter: String?) async throws -> [MCGuestAppInfo] { [] }
    func appsRefresh(directory: String?) async throws -> MCJSONValue { .object([:]) }
    func appInstall(localIPAURL: URL) async throws -> MCJSONValue { .object([:]) }
    func appLaunch(bundleID: String) async throws {}
    func appTerminate(bundleID: String) async throws {}
    func appUninstall(bundleID: String) async throws -> MCJSONValue { .object([:]) }
    func appInfo(bundleID: String) async throws -> MCJSONValue { .object([:]) }
    func foregroundApp() async throws -> MCJSONValue { .object(["bundle_id": .string("com.example.vapp")]) }
    func uploadFile(localURL: URL, guestPath: String, mode: String?) async throws {}
    func downloadFile(guestPath: String, localURL: URL) async throws {}
    func spawnProcess(executable: String, arguments: [String], timeoutMs: Int?) async throws -> MCJSONValue {
        .object([:])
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
    func syslog(seconds: Int) async throws -> String { "com.example.vapp[123]: ready\nother: ignore" }
    func crashes(bundleID: String?) async throws -> MCJSONValue { .array([.string("crash1.ips")]) }
    func crashContent(path: String) async throws -> MCJSONValue { .object([:]) }
}

private final class MockContainerMCPDriver: MCContainerBackendDriver, @unchecked Sendable {
    let driverName = "mock"
    let vphoneRootURL: URL
    let daemon = MockContainerMCPDaemon()
    let stopDelaySeconds: Double

    init(vphoneRootURL: URL, stopDelaySeconds: Double = 0) {
        self.vphoneRootURL = vphoneRootURL
        self.stopDelaySeconds = stopDelaySeconds
    }

    func socketPath(forVMNamed vmName: String) -> String {
        vphoneRootURL.appendingPathComponent("machines/\(vmName)/vphone.sock").path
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
    func snapshotList(vmName: String) async throws -> [MCContainerSnapshotRecord] { [] }
    func snapshotRevert(vmName: String, snapshotName: String) async throws {}
    func snapshotDelete(vmName: String, snapshotName: String) async throws {}
    func exportVM(vmName: String, outputArchiveURL: URL, maxCompression: Bool) async throws {}
    func importVM(archiveURL: URL, targetVMName: String) async throws {}
    func daemonClient(port: UInt16, token: String) throws -> any MCVPhoneDaemonControlling { daemon }
    func socketClient() -> any MCVPhoneSocketControlling { MCVPhoneSocketClient() }
}

@Suite
struct LaunchGuardsTests {
    @Test
    func processInfoIsRunningUnitTestsIsTrue() {
        #expect(ProcessInfo.isRunningUnitTests)
    }

    @Test
    @MainActor
    func guardedServicesAndAppDelegateExecuteSafelyInUnitTests() {
        let deps = PlayCoverDependencies(loadInitialData: false)
        let beforeCount = deps.log.logdata.count
        deps.log.msg("LaunchGuardsTests.msg")
        deps.log.error("LaunchGuardsTests.error")
        #expect(deps.log.logdata.count > beforeCount)
        #expect(deps.log.logdata.contains("LaunchGuardsTests.msg"))
        #expect(deps.log.logdata.contains("ERROR: LaunchGuardsTests.error"))

        deps.notifyService.allowNotify()
        deps.notifyService.notify("Title", "Message")
        deps.soundDeviceService.prepareSoundDevice()
        UpdateScheme.checkForUpdate()

        let updater = UpdaterViewModel()
        #expect(!updater.canCheckForUpdates)
        updater.checkForUpdates()

        let delegate = AppDelegate(dependencies: deps)
        delegate.application(NSApplication.shared, open: [URL(fileURLWithPath: "/tmp/nonexistent.ipa")])
        delegate.powerModal()
        let prevMenuBarValue = UserDefaults.standard.object(forKey: "showMenuBarExtra")
        UserDefaults.standard.set(false, forKey: "showMenuBarExtra")
        defer {
            if let prevMenuBarValue {
                UserDefaults.standard.set(prevMenuBarValue, forKey: "showMenuBarExtra")
            } else {
                UserDefaults.standard.removeObject(forKey: "showMenuBarExtra")
            }
        }
        #expect(!delegate.applicationShouldTerminateAfterLastWindowClosed(NSApplication.shared))
    }

    @Test
    @MainActor
    func playAppRunStateObservationAndGridTopPinning() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacOverRunStateTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        func makeApp(_ name: String, bundleID: String) throws -> PlayApp {
            let appURL = tmp.appendingPathComponent("\(name).app", isDirectory: true)
            try FileManager.default.createDirectory(at: appURL, withIntermediateDirectories: true)
            try PropertyListSerialization.data(
                fromPropertyList: [
                    "CFBundleIdentifier": bundleID,
                    "CFBundleDisplayName": name,
                    "CFBundleName": name,
                    "CFBundleExecutable": name,
                    "CFBundleShortVersionString": "1.0"
                ],
                format: .xml,
                options: 0
            ).write(to: appURL.appendingPathComponent("Info.plist"))
            return PlayApp(appUrl: appURL)
        }

        let deps = PlayCoverDependencies(loadInitialData: false)
        let alpha = try makeApp("Alpha", bundleID: "com.test.alpha.\(UUID().uuidString)")
        let zulu = try makeApp("Zulu", bundleID: "com.test.zulu.\(UUID().uuidString)")
        alpha.dependencies = deps
        zulu.dependencies = deps
        deps.appsVM.apps = [zulu, alpha]
        deps.appsVM.applyFilter()
        #expect(deps.appsVM.filteredApps.map(\.name) == ["Alpha", "Zulu"])

        let observedStarting = Mutex(false)
        withObservationTracking {
            _ = zulu.isStarting
        } onChange: {
            observedStarting.withLock { $0 = true }
        }
        zulu.setRunState(.preparing(.verifying))
        #expect(observedStarting.withLock { $0 })
        #expect(zulu.isStarting)
        #expect(deps.appsVM.filteredApps.map(\.name) == ["Zulu", "Alpha"])

        zulu.setRunState(.running(isActive: false))
        alpha.setRunState(.preparing(.opening))
        #expect(deps.appsVM.filteredApps.map(\.name) == ["Zulu", "Alpha"])

        let matchedDirect = RunningAppsMonitor.matchApp(
            bundleURL: alpha.url,
            bundleIdentifier: nil,
            among: [alpha, zulu]
        )
        #expect(matchedDirect?.id == alpha.id)
        #expect(RunningAppsMonitor.shouldPreventDisplaySleep(
            runState: .running(isActive: true),
            disableTimeoutEnabled: true
        ))
        #expect(!RunningAppsMonitor.shouldPreventDisplaySleep(
            runState: .running(isActive: false),
            disableTimeoutEnabled: true
        ))
        #expect(!RunningAppsMonitor.shouldPreventDisplaySleep(
            runState: .running(isActive: true),
            disableTimeoutEnabled: false
        ))
    }

    @Test
    func launchFingerprintAndLibraryIndexStoresRoundTrip() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacOverStoreTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let fpURL = tmp.appendingPathComponent("launch-fingerprints.json")
        let store = AppLaunchFingerprintStore(storeURL: fpURL)
        let stamp = LaunchFastPathStamp(
            schemaVersion: LaunchFastPathStamp.currentSchemaVersion,
            exec: .init(inode: 11, size: 22, mtimeSec: 33, mtimeNSec: 44),
            infoPlist: .init(inode: 12, size: 23, mtimeSec: 34, mtimeNSec: 45),
            codeResources: nil,
            frameworksDir: nil,
            plugInsDir: nil,
            akExec: nil,
            playTools: .init(inode: 99, size: 88, mtimeSec: 77, mtimeNSec: 66),
            usesPlayTools: true,
            isCatalyst: true,
            strictEmulationMode: false,
            interceptInlineSyscalls: false,
            enableAutomationBridge: false,
            coverUseBridge: nil,
            coverUseBridgeStaged: false,
            storedHasIntrospection: false,
            storedHasIosFrameworks: false,
            entitlementsInputsHash: "abc123"
        )
        store.record(stamp, for: "/Applications/Sample.app")
        #expect(store.flushSynchronously())

        let reloaded = AppLaunchFingerprintStore(storeURL: fpURL)
        #expect(reloaded.matches(stamp, for: "/Applications/Sample.app"))
        reloaded.invalidate(for: "/Applications/Sample.app")
        #expect(!reloaded.matches(stamp, for: "/Applications/Sample.app"))

        let entsURL = tmp.appendingPathComponent("Sample.plist")
        var settings = AppSettingsData()
        let baseDigest = AppLaunchFingerprintStore.entitlementsInputsDigest(
            bundleID: "com.test.sample",
            bundlePath: "/Applications/Sample.app",
            settings: settings,
            appEntitlementsURL: entsURL
        )
        settings.bypass.toggle()
        let bypassDigest = AppLaunchFingerprintStore.entitlementsInputsDigest(
            bundleID: "com.test.sample",
            bundlePath: "/Applications/Sample.app",
            settings: settings,
            appEntitlementsURL: entsURL
        )
        #expect(bypassDigest != baseDigest)
        settings.discordActivity.enable.toggle()
        let discordDigest = AppLaunchFingerprintStore.entitlementsInputsDigest(
            bundleID: "com.test.sample",
            bundlePath: "/Applications/Sample.app",
            settings: settings,
            appEntitlementsURL: entsURL
        )
        #expect(discordDigest != bypassDigest)

        let idxURL = tmp.appendingPathComponent("app-library-index.json")
        let entry = CachedAppIndexEntry(
            urlPath: "/Applications/Sample.app",
            bundleIdentifier: "com.test.sample",
            bundleName: "Sample",
            displayName: "Sample",
            bundleVersion: "1.0",
            cfBundleVersion: "1",
            executableName: "Sample",
            installGeneration: "g1",
            primaryIconName: "AppIcon",
            hasPlayTools: true,
            strictEmulationMode: true,
            effectiveIOSDeviceModel: "iPad16,6",
            pixelBudgetRatio: 0.42,
            infoPlistMTimeSec: 100,
            settingsPlistMTimeSec: 150,
            execMTimeSec: 200,
            execInode: 300,
            execSize: 400
        )
        #expect(AppLibraryIndexCache.save([entry], to: idxURL))
        #expect(AppLibraryIndexCache.load(from: idxURL) == [entry])
    }

    @Test
    @MainActor
    func runningAppsMonitorIndexedLookupAndIconDownsample() async throws {
        let deps = PlayCoverDependencies(loadInitialData: false)
        let monitor = RunningAppsMonitor(observeWorkspace: false)
        #expect(monitor.matchAppIndexed(NSRunningApplication.current, among: []) == nil)

        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacOverPerfUnit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let appURL = tmp.appendingPathComponent("TestApp.app", isDirectory: true)
        try FileManager.default.createDirectory(at: appURL, withIntermediateDirectories: true)
        try PropertyListSerialization.data(
            fromPropertyList: [
                "CFBundleIdentifier": "com.example.nonrunning",
                "CFBundleDisplayName": "TestApp",
                "CFBundleExecutable": "TestApp",
                "CFBundleShortVersionString": "1.0"
            ],
            format: .xml,
            options: 0
        ).write(to: appURL.appendingPathComponent("Info.plist"))
        let app = PlayApp(appUrl: appURL, dependencies: deps)
        #expect(monitor.matchAppIndexed(NSRunningApplication.current, among: [app]) == nil)

        // Verify CGImage downsampling caps oversized images at maxPixelSize (256)
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 512,
            pixelsHigh: 512,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ),
              let pngData = rep.representation(using: .png, properties: [:]) else {
            Issue.record("Failed to synthesize test bitmap")
            return
        }
        let downsampled = Cacher.downsampleCGImage(from: pngData, maxPixelSize: 256)
        #expect(downsampled?.width == 256)
        #expect(downsampled?.height == 256)

        // Verify checkOfficialMacOS short-circuits immediately when preference is disabled
        let suite = "app.makedie.MacOverTests.IPAPopupOff.\(UUID().uuidString)"
        let isolatedDefaults = try #require(UserDefaults(suiteName: suite))
        defer { isolatedDefaults.removePersistentDomain(forName: suite) }
        let installPrefs = InstallPreferences(userDefaults: isolatedDefaults)
        installPrefs.showAppStorePopup = false
        let ipa = IPA(url: tmp.appendingPathComponent("Dummy.ipa"))
        let base = BaseApp(appUrl: appURL)
        let skipped = await ipa.checkOfficialMacOS(
            app: .base(base),
            alertPresenter: deps.alertPresenter,
            installPreferences: installPrefs
        )
        #expect(!skipped)
    }

    @Test
    @MainActor
    func runningAppsMonitorProcessLivenessAndStaleCleanup() throws {
        #expect(RunningAppsMonitor.isProcessAlive(pid: getpid(), isTerminated: false))
        #expect(!RunningAppsMonitor.isProcessAlive(pid: getpid(), isTerminated: true))
        #expect(!RunningAppsMonitor.isProcessAlive(pid: -1, isTerminated: false))
        #expect(!RunningAppsMonitor.isProcessAlive(pid: 999_999, isTerminated: false))

        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacOverStaleTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let appURL = tmp.appendingPathComponent("StaleApp.app", isDirectory: true)
        try FileManager.default.createDirectory(at: appURL, withIntermediateDirectories: true)
        try PropertyListSerialization.data(
            fromPropertyList: [
                "CFBundleIdentifier": "com.test.stale.\(UUID().uuidString)",
                "CFBundleDisplayName": "StaleApp",
                "CFBundleExecutable": "StaleApp",
                "CFBundleShortVersionString": "1.0"
            ],
            format: .xml,
            options: 0
        ).write(to: appURL.appendingPathComponent("Info.plist"))

        let deps = PlayCoverDependencies(loadInitialData: false)
        let monitor = RunningAppsMonitor(observeWorkspace: false)
        let app = PlayApp(appUrl: appURL, dependencies: deps)
        deps.appsVM.apps = [app]

        app.setRunState(.running(isActive: false))
        monitor.reconcile(apps: [app])
        #expect(app.runState == .idle)

        app.setRunState(.terminating)
        monitor.reconcile(apps: [app])
        #expect(app.runState == .idle)

        app.setRunState(.terminating)
        monitor.notifyProcessTerminated(for: app, pid: -1)
        #expect(app.runState == .idle)
    }

    @Test func mcpPreferencesDefaultOffAndPersistThroughUserDefaults() throws {
        let suiteName = "app.makedie.MacOver.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let prefs = MCPPreferences(userDefaults: defaults)
        #expect(prefs.isEnabled == false)
        #expect(prefs.allowSensitiveHeaders == false)

        prefs.isEnabled = true
        prefs.allowSensitiveHeaders = true

        let reloaded = MCPPreferences(userDefaults: defaults)
        #expect(reloaded.isEnabled == true)
        #expect(reloaded.allowSensitiveHeaders == true)
    }

    @MainActor
    @Test func mcpHostCoordinatorStartsLoopbackAndIssuesLaunchEnv() async throws {
        let suiteName = "app.makedie.MacOver.mcp.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let prefs = MCPPreferences(userDefaults: defaults)
        let deps = PlayCoverDependencies(loadInitialData: false)
        let coordinator = MCPHostCoordinator(preferences: prefs)
        coordinator.dependencies = deps
        defer { coordinator.stop() }

        #expect(coordinator.isRunning == false)
        #expect(coordinator.prepareAutomationEnvironment(for: "com.example.game").isEmpty)

        coordinator.setEnabled(true)
        #expect(coordinator.isRunning == true)
        #expect(coordinator.daemonPort != nil)
        #expect(coordinator.bridgePort != nil)

        let env = coordinator.prepareAutomationEnvironment(for: "com.example.game")
        #expect(env["MACOVER_AUTOMATION_PORT"] == coordinator.bridgePort.map(String.init))
        #expect(env["MACOVER_AUTOMATION_BUNDLE_ID"] == "com.example.game")
        #expect((env["MACOVER_AUTOMATION_TOKEN"] ?? "").isEmpty == false)

        let listResult = await coordinator.handleToolCall(
            name: "macover_apps",
            arguments: ["op": .string("list")]
        )
        #expect(listResult.isError != true)

        let diagUnknown = await coordinator.handleToolCall(
            name: "macover_diagnostics",
            arguments: ["bundleID": .string("com.example.missing")]
        )
        #expect(diagUnknown.isError == true)

        coordinator.setEnabled(false)
        #expect(coordinator.isRunning == false)
        #expect(coordinator.prepareAutomationEnvironment(for: "com.example.game").isEmpty)
    }

    @Test func appLaunchFingerprintStoreRejectsV1AndDetectsAutomationBridgeChange() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("fingerprint-v2-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let storeURL = tmp.appendingPathComponent("launch-fingerprints.json")
        let dummyStamp = PlayTools.FileStatStamp(inode: 1, size: 123, mtimeSec: 456, mtimeNSec: 789)
        let stampV1 = LaunchFastPathStamp(
            schemaVersion: 1,
            exec: dummyStamp,
            infoPlist: dummyStamp,
            codeResources: nil,
            frameworksDir: nil,
            plugInsDir: nil,
            akExec: nil,
            playTools: dummyStamp,
            usesPlayTools: true,
            isCatalyst: false,
            strictEmulationMode: false,
            interceptInlineSyscalls: false,
            enableAutomationBridge: false,
            coverUseBridge: nil,
            coverUseBridgeStaged: false,
            storedHasIntrospection: false,
            storedHasIosFrameworks: false,
            entitlementsInputsHash: "abc"
        )
        let encoded = try JSONEncoder().encode(["/Applications/Dummy.app": stampV1])
        try encoded.write(to: storeURL)

        let store = AppLaunchFingerprintStore(storeURL: storeURL)
        #expect(store.matches(stampV1, for: "/Applications/Dummy.app") == false)

        let stampV2Disabled = LaunchFastPathStamp(
            schemaVersion: LaunchFastPathStamp.currentSchemaVersion,
            exec: dummyStamp,
            infoPlist: dummyStamp,
            codeResources: nil,
            frameworksDir: nil,
            plugInsDir: nil,
            akExec: nil,
            playTools: dummyStamp,
            usesPlayTools: true,
            isCatalyst: false,
            strictEmulationMode: false,
            interceptInlineSyscalls: false,
            enableAutomationBridge: false,
            coverUseBridge: nil,
            coverUseBridgeStaged: false,
            storedHasIntrospection: false,
            storedHasIosFrameworks: false,
            entitlementsInputsHash: "abc"
        )
        let stampV2Enabled = LaunchFastPathStamp(
            schemaVersion: LaunchFastPathStamp.currentSchemaVersion,
            exec: dummyStamp,
            infoPlist: dummyStamp,
            codeResources: nil,
            frameworksDir: nil,
            plugInsDir: nil,
            akExec: nil,
            playTools: dummyStamp,
            usesPlayTools: true,
            isCatalyst: false,
            strictEmulationMode: false,
            interceptInlineSyscalls: false,
            enableAutomationBridge: true,
            coverUseBridge: nil,
            coverUseBridgeStaged: true,
            storedHasIntrospection: false,
            storedHasIosFrameworks: false,
            entitlementsInputsHash: "abc"
        )

        store.record(stampV2Disabled, for: "/Applications/Dummy.app")
        #expect(store.matches(stampV2Disabled, for: "/Applications/Dummy.app") == true)
        #expect(store.matches(stampV2Enabled, for: "/Applications/Dummy.app") == false)
    }

    @MainActor
    @Test func mcpDiagnosticsSupportsTelemetryShieldStorageAndCrashSectionsWithoutSchemaGrowth() async throws {
        let suiteName = "app.makedie.MacOver.diag.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacOverDiagTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let bundleID = "com.example.diag.\(UUID().uuidString)"
        let appURL = tmp.appendingPathComponent("DiagGame.app", isDirectory: true)
        try FileManager.default.createDirectory(at: appURL, withIntermediateDirectories: true)
        try PropertyListSerialization.data(
            fromPropertyList: [
                "CFBundleIdentifier": bundleID,
                "CFBundleDisplayName": "DiagGame",
                "CFBundleExecutable": "DiagGame",
                "CFBundleShortVersionString": "1.0"
            ],
            format: .xml,
            options: 0
        ).write(to: appURL.appendingPathComponent("Info.plist"))

        let deps = PlayCoverDependencies(loadInitialData: false)
        let app = PlayApp(appUrl: appURL, dependencies: deps)
        deps.appsVM.apps = [app]
        await deps.telemetryEngine.updateTrackedProcesses([
            TelemetryEngineActor.TrackedProcess(bundleID: bundleID, pid: getpid())
        ])
        await deps.telemetryEngine.recordLaunchMetric(bundleID: bundleID, durationMs: 240, usedFastPath: true)
        _ = await deps.telemetryEngine.pollOnce()

        let prefs = MCPPreferences(userDefaults: defaults)
        let coordinator = MCPHostCoordinator(preferences: prefs)
        coordinator.dependencies = deps

        let result = await coordinator.handleToolCall(
            name: "macover_diagnostics",
            arguments: [
                "bundleID": .string(bundleID),
                "sections": .array([
                    .string("telemetry"),
                    .string("shield"),
                    .string("storage"),
                    .string("crash")
                ])
            ]
        )
        #expect(result.isError != true)
        #expect(MCPToolRegistry.tools.count == 15)
        guard case .text(let jsonString) = result.content.first else {
            Issue.record("Expected JSON text block from macover_diagnostics")
            return
        }
        let parsed = try JSONSerialization.jsonObject(with: Data(jsonString.utf8)) as? [String: Any]
        #expect(parsed?["telemetry"] != nil)
        #expect(parsed?["shield"] != nil)
        #expect(parsed?["storage"] != nil)
        #expect(parsed?["crash"] != nil)
    }

    @MainActor
    @Test func mcpExtensionStoreRoundTripAndToggles() throws {
        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacOverExtStore-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let store = MCPExtensionStore(rootURL: tmpRoot)
        let manifest = MCPAppExtensionManifest(
            bundleID: "com.example.storeapp",
            displayName: "Store App",
            commands: [
                MCPAppExtensionCommand(
                    name: "check_status",
                    title: "Check Status",
                    description: "Reads visible status.",
                    steps: [
                        MCPExtensionStep(
                            action: .read,
                            target: MCPExtensionTarget(text: "Balance", side: .right),
                            saveAs: "balance"
                        )
                    ]
                )
            ]
        )
        try store.saveManifest(manifest)
        #expect(store.totalCommandCount == 1)
        #expect(store.manifest(for: "com.example.storeapp")?.commands.first?.enabled == true)

        try store.setCommandEnabled(false, name: "check_status", bundleID: "com.example.storeapp")
        try store.setCommandRequiresConfirmation(true, name: "check_status", bundleID: "com.example.storeapp")
        let updated = try #require(store.manifest(for: "com.example.storeapp")?.commands.first)
        #expect(updated.enabled == false)
        #expect(updated.requiresConfirmation == true)

        let exportedURL = tmpRoot.appendingPathComponent("exported.json")
        try store.exportPackage(for: "com.example.storeapp", to: exportedURL)
        try store.deleteCommand(name: "check_status", bundleID: "com.example.storeapp")
        #expect(store.totalCommandCount == 0)

        _ = try store.importPackage(from: exportedURL, targetBundleID: "com.example.rebound")
        #expect(store.manifest(for: "com.example.rebound")?.commands.count == 1)
    }

    @Test func mcpVisualPerceptionTemplateMatchLocatesDistinctFeature() async throws {
        let width = 160
        let height = 120
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            Issue.record("Failed to create CGContext")
            return
        }
        ctx.setFillColor(red: 0.12, green: 0.12, blue: 0.14, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        // Draw a distinct bright L-shaped badge around CGContext bottom-left y=20..44 -> top-left y=76..100, x=96..120
        ctx.setFillColor(red: 0.95, green: 0.85, blue: 0.2, alpha: 1.0)
        ctx.fill(CGRect(x: 96, y: 20, width: 24, height: 24))
        ctx.setFillColor(red: 0.1, green: 0.1, blue: 0.1, alpha: 1.0)
        ctx.fill(CGRect(x: 102, y: 26, width: 12, height: 12))

        let windowImage = try #require(ctx.makeImage())
        let templateImage = try #require(windowImage.cropping(to: CGRect(x: 96, y: 76, width: 24, height: 24)))

        let hit = await MCPVisualPerceptionEngine.matchTemplateAsset(
            assetImage: templateImage,
            in: windowImage,
            logicalSize: CGSize(width: 160, height: 120),
            minScore: 0.75
        )
        let match = try #require(hit)
        #expect(abs(match.rect.centerX - 108.0) <= 6.0)
        #expect(abs(match.rect.centerY - 88.0) <= 6.0)
    }

    @Test func installerFromIPARejectsControlCharactersAndPathSeparatorsInExecutableName() throws {
        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("InstallerExecGuard-\(UUID().uuidString)", isDirectory: true)
        let appURL = tmpRoot.appendingPathComponent("Evil.app", isDirectory: true)
        try FileManager.default.createDirectory(at: appURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        for badExec in ["../../evil\nid", "sub/bin", "bad\\bin", ".."] {
            let plist: [String: Any] = [
                "CFBundleIdentifier": "com.example.badexec",
                "CFBundleExecutable": badExec,
                "CFBundleName": "BadExec"
            ]
            let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try plistData.write(to: appURL.appendingPathComponent("Info.plist"))

            var threw = false
            do {
                _ = try Installer.fromIPA(detectingAppNameInFolder: tmpRoot)
            } catch {
                threw = true
            }
            #expect(threw, "Expected Installer.fromIPA to reject executableName '\(badExec)'")
        }
    }

    @Test func keyCoverSerializesLockUnlockAndExcludesActiveBundleIDs() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("KeyCoverSyncTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let suiteName = "LaunchGuardsKeyCover-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let prefs = KeyCoverPreferences(userDefaults: defaults)
        prefs.keyCoverEnabled = .userProvidedPassword
        let keyCover = KeyCover(preferences: prefs, playChainDirectory: tmpDir)
        keyCover.keyCoverPlainTextKey = "test-passphrase-60"

        let activeKey = KeyCoverKey(appBundleID: "com.example.active", playChainDirectory: tmpDir)
        let idleKey = KeyCoverKey(appBundleID: "com.example.idle", playChainDirectory: tmpDir)
        let originalIdlePayload = Data("idle-keychain-secret-payload".utf8)
        try Data("active-keychain-payload".utf8).write(to: activeKey.decryptedKeyDB)
        try originalIdlePayload.write(to: idleKey.decryptedKeyDB)

        await keyCover.lockAllChainsAsync(excluding: ["com.example.active"]).value
        #expect(!activeKey.chainEncryptionStatus)
        #expect(idleKey.chainEncryptionStatus)

        // Concurrent unlock/lock calls on the same bundle ID serialize without corrupting the vault
        await withTaskGroup(of: Void.self) { group in
            for idx in 0..<8 {
                group.addTask {
                    if idx.isMultiple(of: 2) {
                        try? await keyCover.unlockChain(idleKey)
                    } else {
                        try? keyCover.lockChain(idleKey)
                    }
                }
            }
        }
        try await keyCover.unlockChain(idleKey)
        #expect(!idleKey.chainEncryptionStatus)
        let restored = try Data(contentsOf: idleKey.decryptedKeyDB)
        #expect(restored == originalIdlePayload)
    }

    @Test func axContentViewportMappingCropsTitlebarAndScalesToGuestViewport() {
        // Explicit AX content frame excludes 28pt titlebar on Retina 2x window
        let explicit = AXAccessibilityEngine.resolveContentViewportMapping(
            windowFrame: CGRect(x: 100, y: 100, width: 986, height: 644),
            imagePixelSize: CGSize(width: 1972, height: 1288),
            axContentFrame: CGRect(x: 100, y: 128, width: 986, height: 616),
            axTitlebarHeight: nil,
            targetViewport: CGSize(width: 1280, height: 800)
        )
        #expect(explicit.cropPixelRect == CGRect(x: 0, y: 56, width: 1972, height: 1232))
        #expect(explicit.mappedLogicalSize == CGSize(width: 1280, height: 800))

        // Catalyst ~0.77x window without AX permission infers titlebar height from aspect/viewport
        let inferred = AXAccessibilityEngine.resolveContentViewportMapping(
            windowFrame: CGRect(x: 0, y: 0, width: 986, height: 644),
            imagePixelSize: CGSize(width: 986, height: 644),
            axContentFrame: nil,
            axTitlebarHeight: nil,
            targetViewport: CGSize(width: 1280, height: 800)
        )
        #expect(inferred.cropPixelRect.minY >= 27 && inferred.cropPixelRect.minY <= 29)
        #expect(inferred.mappedLogicalSize == CGSize(width: 1280, height: 800))

        // Fullscreen / borderless window (1280x800 vs 1280x800) applies zero crop
        let borderless = AXAccessibilityEngine.resolveContentViewportMapping(
            windowFrame: CGRect(x: 0, y: 0, width: 1280, height: 800),
            imagePixelSize: CGSize(width: 2560, height: 1600),
            axContentFrame: nil,
            axTitlebarHeight: nil,
            targetViewport: CGSize(width: 1280, height: 800)
        )
        #expect(borderless.cropPixelRect == CGRect(x: 0, y: 0, width: 2560, height: 1600))
    }

    @MainActor
    @Test func studioEditableJSONPatchOpStableRemovalAndConversion() {
        let first = StudioEditableJSONPatchOp(op: .set, path: "a", valueJSON: "1")
        let second = StudioEditableJSONPatchOp(op: .remove, path: "b")
        let third = StudioEditableJSONPatchOp(op: .set, path: "c", valueJSON: "true")
        let initial = [first, second, third]

        let afterMiddle = StudioEditableJSONPatchOp.removing(id: second.id, from: initial)
        #expect(afterMiddle.map(\.id) == [first.id, third.id])

        let afterLast = StudioEditableJSONPatchOp.removing(id: third.id, from: afterMiddle)
        #expect(afterLast.map(\.id) == [first.id])

        // Deleting the sole remaining row is a safe no-op
        let afterSole = StudioEditableJSONPatchOp.removing(id: first.id, from: afterLast)
        #expect(afterSole.map(\.id) == [first.id])

        #expect(first.toPatchOp() == JSONBodyPatchOp(op: .set, path: "a", valueJSON: "1"))
        #expect(second.toPatchOp() == JSONBodyPatchOp(op: .remove, path: "b", valueJSON: nil))
    }

    @MainActor
    @Test func updaterViewModelGitHubSheetRoutingAndBlockingIsolation() {
        #expect(!UpdaterViewModel.shouldPresentGitHubUpdateSheet(
            showPrompt: false,
            target: .mainWindow,
            host: .mainWindow,
            hasBlockingSheet: false
        ))
        // Settings-targeted prompt renders ONLY on the Settings host
        #expect(UpdaterViewModel.shouldPresentGitHubUpdateSheet(
            showPrompt: true,
            target: .settingsWindow,
            host: .settingsWindow,
            hasBlockingSheet: false
        ))
        #expect(!UpdaterViewModel.shouldPresentGitHubUpdateSheet(
            showPrompt: true,
            target: .settingsWindow,
            host: .mainWindow,
            hasBlockingSheet: false
        ))
        // Startup modal sheets defer the main-window update prompt until dismissed
        #expect(!UpdaterViewModel.shouldPresentGitHubUpdateSheet(
            showPrompt: true,
            target: .mainWindow,
            host: .mainWindow,
            hasBlockingSheet: true
        ))
        #expect(UpdaterViewModel.shouldPresentGitHubUpdateSheet(
            showPrompt: true,
            target: .mainWindow,
            host: .mainWindow,
            hasBlockingSheet: false
        ))
    }

    @MainActor
    @Test func storeVMFetchAndValidateSourceBindsModernFeedUUIDToLocalSourceID() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("StoreVMSourceBind-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let remoteFeedID = UUID()
        let modernFeedWithUUID = """
        {
          "name": "Modern Feed With ID",
          "id": "\(remoteFeedID.uuidString)",
          "data": [
            {
              "bundleID": "com.example.modern",
              "name": "Modern App",
              "version": "1.0",
              "itunesLookup": "https://example.test/lookup",
              "link": "https://example.test/app.ipa",
              "checksum": "abc"
            }
          ]
        }
        """
        let feedURL = tmpDir.appendingPathComponent("feed.json")
        try Data(modernFeedWithUUID.utf8).write(to: feedURL)

        let noIDFeed = """
        {
          "name": "Modern Feed Without ID",
          "data": []
        }
        """
        let noIDURL = tmpDir.appendingPathComponent("feed-noid.json")
        try Data(noIDFeed.utf8).write(to: noIDURL)

        let localEnabledID = UUID()
        let localDisabledID = UUID()
        let fetchedEnabled = await StoreVM.fetchAndValidateSource(
            url: feedURL,
            sourceId: localEnabledID,
            isConnected: true
        )
        #expect(fetchedEnabled.1 == .valid)
        #expect(fetchedEnabled.0?.id == localEnabledID)
        #expect(fetchedEnabled.0?.id != remoteFeedID)

        let fetchedNoID = await StoreVM.fetchAndValidateSource(
            url: noIDURL,
            sourceId: localDisabledID,
            isConnected: true
        )
        #expect(fetchedNoID.1 == .valid)
        #expect(fetchedNoID.0?.id == localDisabledID)

        let store = StoreVM(resolveOnInit: false, plistURL: tmpDir.appendingPathComponent("Sources.plist"))
        store.sourcesList = [
            SourceData(id: localEnabledID, source: feedURL.absoluteString, status: .valid, isEnabled: true),
            SourceData(id: localDisabledID, source: noIDURL.absoluteString, status: .valid, isEnabled: false)
        ]
        store.sourcesData = try [#require(fetchedEnabled.0), #require(fetchedNoID.0)]

        let enabled = store.getEnabledSources()
        #expect(enabled.count == 1)
        #expect(enabled.first?.id == localEnabledID)
        #expect(store.sourcesApps.map(\.bundleID) == ["com.example.modern"])
    }

    @MainActor
    @Test func updaterViewModelBlocksDismissDuringHomebrewUpdateAndFormatsErrors() throws {
        let updater = UpdaterViewModel(startUpdater: false)
        let release = GitHubReleaseInfo(
            tagName: "v1.2.1",
            version: "1.2.1",
            title: "v1.2.1",
            body: "Notes",
            htmlURL: try #require(URL(string: "https://github.com/MakeDieOrz/MacOver/releases/tag/v1.2.1")),
            dmgDownloadURL: nil,
            publishedAt: nil,
            isPrerelease: false,
            isDraft: false
        )
        updater.availableGitHubRelease = release
        updater.presentGitHubUpdatePrompt(target: .mainWindow)
        #expect(updater.showGitHubUpdatePrompt)

        updater.homebrewUpdateStage = .downloadingPackage
        #expect(updater.isHomebrewUpdating)
        updater.dismissGitHubUpdatePrompt()
        #expect(updater.showGitHubUpdatePrompt)

        updater.cancelHomebrewUpdate()
        #expect(!updater.isHomebrewUpdating)
        updater.homebrewRequiresTapTrust = true
        updater.dismissGitHubUpdatePrompt()
        #expect(!updater.showGitHubUpdatePrompt)
        #expect(!updater.homebrewRequiresTapTrust)

        let lagMsg = UpdaterViewModel.localizedHomebrewErrorMessage(
            for: .tapVersionLagging(expected: "1.2.1", found: "1.2.0")
        )
        #expect(lagMsg.contains("1.2.1"))
        #expect(lagMsg.contains("1.2.0"))

        let cmdMsg = UpdaterViewModel.localizedHomebrewErrorMessage(
            for: .commandFailed(step: "brew fetch", exitCode: 1, tail: "timeout")
        )
        #expect(cmdMsg.contains("brew fetch"))
        #expect(cmdMsg.contains("1"))

        let conflictMsg = UpdaterViewModel.localizedHomebrewErrorMessage(
            for: .binaryPathConflict(path: "/opt/homebrew/bin/macover")
        )
        #expect(conflictMsg.contains("/opt/homebrew/bin/macover"))

        // Generation guard rejects stale callbacks after cancel/new run
        let gen1 = updater.beginGenerationForTesting()
        updater.applyUpdateStage(.syncingTap, generation: gen1)
        #expect(updater.homebrewUpdateStage == .syncingTap)
        let gen2 = updater.beginGenerationForTesting()
        updater.applyUpdateStage(.checkingTapVersion, generation: gen1)
        #expect(updater.homebrewUpdateStage == .syncingTap)
        updater.applyUpdateStage(.downloadingPackage, generation: gen2)
        #expect(updater.homebrewUpdateStage == .downloadingPackage)
        updater.cancelHomebrewUpdate()
        #expect(!updater.isHomebrewUpdating)

        let prevReport = HomebrewUpdateFailureReport(
            targetVersion: "1.2.1",
            exitCode: 2,
            logPath: "/tmp/log",
            timestamp: "2026-12-07T00:00:00Z",
            tail: "err"
        )
        let prevMsg = UpdaterViewModel.formattedPreviousFailureMessage(prevReport)
        #expect(prevMsg.contains("1.2.1"))
        #expect(prevMsg.contains("2"))
    }

    @MainActor
    @Test func mcpCoordinatorDrivesContainerAppsEndToEnd() async throws {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory
            .appendingPathComponent("MCPContainerE2E-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpDir) }

        let runtimeRoot = tmpDir.appendingPathComponent("runtime", isDirectory: true)
        let vphoneRoot = tmpDir.appendingPathComponent("vphone", isDirectory: true)
        let store = MCContainerStore(runtimeRootURL: runtimeRoot)
        let toolchain = MCVPhoneToolchainManager(
            config: MCVPhoneToolchainConfig(runtimeRootURL: runtimeRoot, vphoneRootURL: vphoneRoot),
            environment: [:],
            homeDirectory: tmpDir,
            systemLaunchpadBundlesDirectory: tmpDir.appendingPathComponent("empty", isDirectory: true)
        )
        let driver = MockContainerMCPDriver(vphoneRootURL: vphoneRoot)
        let manager = MCContainerManager(
            toolchain: toolchain,
            store: store,
            driver: driver,
            preflightService: MCHostPreflightService(toolchain: toolchain),
            allocatePort: { 19_300 },
            generateToken: { String(repeating: "d", count: 64) }
        )

        let image = MCImageRecord(
            id: "img-test",
            references: ["ios:latest"],
            baseSpec: "ios:26.2",
            deviceModel: "iPhone17,3",
            vmDirName: "img-test",
            parentImageID: nil,
            layerDigest: "img-test",
            labels: [:],
            entrypointApp: nil,
            defaultCPU: 4,
            defaultMemoryMB: 4096,
            defaultDiskGB: 32,
            createdAt: Date()
        )
        try store.saveImage(image)
        let ctr = MCContainerRecord(
            id: "ctr-test1234",
            name: "test-iphone",
            imageID: image.id,
            imageReference: "ios:latest",
            vmName: "ctr-test1234",
            state: .running,
            mode: .gui,
            cpu: 4,
            memoryMB: 4096,
            diskGB: 32,
            apiPort: 19_300,
            socketPath: driver.socketPath(forVMNamed: "ctr-test1234"),
            labels: [:],
            createdAt: Date(),
            startedAt: Date(),
            stoppedAt: nil
        )
        try store.saveContainer(ctr)
        try store.writeRuntimeToken(String(repeating: "d", count: 64), forContainerID: ctr.id)
        try store.saveContainerApp(MCInstalledContainerAppRecord(
            bundleIdentifier: "com.example.vapp",
            name: "VApp",
            version: "1.0",
            containerID: ctr.id,
            containerName: ctr.name,
            isDedicatedContainer: false,
            iconFileName: nil,
            installedAt: Date()
        ))

        let containerCoordinator = MCContainerRuntimeCoordinator(manager: manager, autoLoad: false)
        containerCoordinator.reloadStoreSnapshots(reconcile: false)
        let deps = PlayCoverDependencies(
            loadInitialData: false,
            configureDiagnostics: false,
            containerRuntime: containerCoordinator
        )
        let mcp = deps.mcpCoordinator

        let listRes = await mcp.handleToolCall(name: "macover_apps", arguments: ["op": .string("list")])
        #expect(listRes.isError == nil)
        if case let .text(text)? = listRes.content.first {
            #expect(text.contains("com.example.vapp"))
            #expect(text.contains("\tcontainer\tctr-test1234\trunning"))
        } else {
            Issue.record("Expected container app row in macover_apps(list)")
        }

        let snapRes = await mcp.handleToolCall(
            name: "macover_ui_snapshot",
            arguments: ["bundleID": .string("com.example.vapp")]
        )
        #expect(snapRes.isError == nil)
        if case let .text(snapText)? = snapRes.content.first {
            #expect(snapText.contains("Play"))
            #expect(snapText.contains("r1e2"))
        } else {
            Issue.record("Expected UI snapshot text")
        }

        let actRes = await mcp.handleToolCall(
            name: "macover_act",
            arguments: [
                "bundleID": .string("com.example.vapp"),
                "action": .string("tap"),
                "ref": .string("r1e2"),
                "settleMs": .int(0),
                "observe": .string("none")
            ]
        )
        #expect(actRes.isError == nil)
        let tapCall = driver.daemon.recordedRPCs.first(where: { $0.0 == "input.tap" })
        #expect(tapCall?.1?["x"] == .number(200))
        #expect(tapCall?.1?["y"] == .number(330))

        // Unified revisionKey means @containerID acts can reuse ref captured via bare bundleID
        let actByQualifiedID = await mcp.handleToolCall(
            name: "macover_act",
            arguments: [
                "bundleID": .string("com.example.vapp@ctr-test1234"),
                "action": .string("tap"),
                "ref": .string("r1e2"),
                "settleMs": .int(0),
                "observe": .string("none")
            ]
        )
        #expect(actByQualifiedID.isError != true)

        // Input without coordinates or ref succeeds and clear:true sends cmd+a + delete
        let inputNoRefRes = await mcp.handleToolCall(
            name: "macover_act",
            arguments: [
                "bundleID": .string("com.example.vapp@ctr-test1234"),
                "action": .string("input"),
                "text": .string("hi"),
                "clear": .bool(true),
                "settleMs": .int(0),
                "observe": .string("none")
            ]
        )
        #expect(inputNoRefRes.isError != true)
        #expect(driver.daemon.recordedRPCs.contains(where: {
            $0.0 == "input.key" && $0.1?["name"] == .string("cmd+a")
        }))
        #expect(driver.daemon.recordedRPCs.contains(where: {
            $0.0 == "input.type" && $0.1?["text"] == .string("hi")
        }))

        // Unsupported AX-only actions fail loudly instead of silently tapping
        let unsupportedActRes = await mcp.handleToolCall(
            name: "macover_act",
            arguments: [
                "bundleID": .string("com.example.vapp@ctr-test1234"),
                "action": .string("scroll_to"),
                "ref": .string("r1e2"),
                "settleMs": .int(0),
                "observe": .string("none")
            ]
        )
        #expect(unsupportedActRes.isError == true)

        // Native-only tools return an explicit container unsupported error on @containerID
        let settingsContainerErr = await mcp.handleToolCall(
            name: "macover_settings",
            arguments: [
                "op": .string("get"),
                "bundleID": .string("com.example.vapp@ctr-test1234")
            ]
        )
        #expect(settingsContainerErr.isError == true)

        // Strict appReady rejects mismatched foreground app
        let waitWrongApp = await mcp.handleToolCall(
            name: "macover_wait",
            arguments: [
                "bundleID": .string("com.other.vapp@ctr-test1234"),
                "condition": .string("appReady"),
                "timeoutMs": .int(150),
                "pollMs": .int(50)
            ]
        )
        #expect(waitWrongApp.isError == true)

        let shotRes = await mcp.handleToolCall(
            name: "macover_screenshot",
            arguments: ["bundleID": .string("com.example.vapp")]
        )
        #expect(shotRes.isError == nil)
        #expect(shotRes.content.count == 2)

        let diagRes = await mcp.handleToolCall(
            name: "macover_diagnostics",
            arguments: [
                "bundleID": .string("com.example.vapp@ctr-test1234"),
                "sections": .array([.string("runtime"), .string("logs"), .string("crash")]),
                "logFilter": .string("com.example.vapp")
            ]
        )
        #expect(diagRes.isError == nil)
        if case let .text(diagText)? = diagRes.content.first {
            #expect(diagText.contains("\"vphone\""))
            #expect(diagText.contains("ready"))
            #expect(!diagText.contains("other: ignore"))
            #expect(diagText.contains("crash1.ips"))
        } else {
            Issue.record("Expected diagnostics JSON")
        }

        let cliPsRes = await mcp.handleToolCall(
            name: "macover_cli",
            arguments: ["args": .array([.string("ps"), .string("-a")])]
        )
        #expect(cliPsRes.isError != true)
        if case let .text(psJSON)? = cliPsRes.content.first {
            #expect(psJSON.contains("ctr-test1234"))
            #expect(psJSON.contains("test-iphone"))
            #expect(psJSON.contains("\"data\""))
        } else {
            Issue.record("Expected macover_cli ps JSON output")
        }

        let cliImgRes = await mcp.handleToolCall(
            name: "macover_cli",
            arguments: ["args": .array([.string("macover"), .string("image"), .string("ls")])]
        )
        #expect(cliImgRes.isError != true)
        if case let .text(imgJSON)? = cliImgRes.content.first {
            #expect(imgJSON.contains("ios:latest"))
        } else {
            Issue.record("Expected macover_cli image ls JSON output")
        }

        let cliRmBlocked = await mcp.handleToolCall(
            name: "macover_cli",
            arguments: ["args": .array([.string("rm"), .string("ctr-test1234")])]
        )
        #expect(cliRmBlocked.isError == true)

        let cliExecBlocked = await mcp.handleToolCall(
            name: "macover_cli",
            arguments: ["args": .array([.string("exec"), .string("ctr-test1234"), .string("--"), .string("id")])]
        )
        #expect(cliExecBlocked.isError == true)

        mcp.recordToolCall(
            name: "macover_cli",
            arguments: ["args": .array([.string("image"), .string("ls")])],
            startedAt: Date(),
            result: cliImgRes
        )
        #expect(mcp.recentToolCalls.last?.operation == "image ls")
    }

    @MainActor
    @Test func updaterViewModelHandOffDismissesSheetBeforeTermination() async throws {
        let updater = UpdaterViewModel(startUpdater: false)
        updater.availableGitHubRelease = GitHubReleaseInfo(
            tagName: "v1.2.2",
            version: "1.2.2",
            title: "v1.2.2",
            body: "Notes",
            htmlURL: try #require(URL(string: "https://github.com/MakeDieOrz/MacOver/releases/tag/v1.2.2")),
            dmgDownloadURL: nil,
            publishedAt: nil,
            isPrerelease: false,
            isDraft: false
        )
        updater.presentGitHubUpdatePrompt(target: .mainWindow)
        #expect(updater.showGitHubUpdatePrompt)

        var invocationCount = 0
        var promptWasDismissedOnTermination = false
        var stageOnTermination: HomebrewUpdateStage = .idle
        updater.performUpdateTermination = {
            invocationCount += 1
            promptWasDismissedOnTermination = !updater.showGitHubUpdatePrompt
            stageOnTermination = updater.homebrewUpdateStage
        }

        await updater.handOffToHomebrewInstaller()
        #expect(invocationCount == 1)
        #expect(promptWasDismissedOnTermination)
        #expect(stageOnTermination == .handingOffToInstaller)
        #expect(!updater.showGitHubUpdatePrompt)
        // If termination returns without exiting, handOffToHomebrewInstaller recovers out of busy state
        #expect(!updater.isHomebrewUpdating)
    }

    @MainActor
    @Test func containerRuntimeStopAllRespectsTimeoutWhenDriverHangs() async throws {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory
            .appendingPathComponent("HungStopTimeout-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpDir) }

        let runtimeRoot = tmpDir.appendingPathComponent("runtime", isDirectory: true)
        let vphoneRoot = tmpDir.appendingPathComponent("vphone", isDirectory: true)
        let store = MCContainerStore(runtimeRootURL: runtimeRoot)
        let toolchain = MCVPhoneToolchainManager(
            config: MCVPhoneToolchainConfig(runtimeRootURL: runtimeRoot, vphoneRootURL: vphoneRoot),
            environment: [:],
            homeDirectory: tmpDir,
            systemLaunchpadBundlesDirectory: tmpDir.appendingPathComponent("empty", isDirectory: true)
        )
        let driver = MockContainerMCPDriver(vphoneRootURL: vphoneRoot, stopDelaySeconds: 60)
        let manager = MCContainerManager(
            toolchain: toolchain,
            store: store,
            driver: driver,
            preflightService: MCHostPreflightService(toolchain: toolchain)
        )
        let ctr = MCContainerRecord(
            id: "ctr-hung1234",
            name: "hung-iphone",
            imageID: "img-test",
            imageReference: "ios:latest",
            vmName: "ctr-hung1234",
            state: .running,
            mode: .headless,
            cpu: 4,
            memoryMB: 4096,
            diskGB: 32,
            apiPort: 19_301,
            socketPath: driver.socketPath(forVMNamed: "ctr-hung1234"),
            labels: [:],
            createdAt: Date(),
            startedAt: Date(),
            stoppedAt: nil
        )
        try store.saveContainer(ctr)

        let coordinator = MCContainerRuntimeCoordinator(manager: manager, autoLoad: false)
        let startedAt = Date()
        await coordinator.stopAllRunningContainers(timeoutSeconds: 0.2)
        let elapsed = Date().timeIntervalSince(startedAt)
        #expect(elapsed < 2.0)
    }

    @MainActor
    @Test func runningAppsMonitorCleansUpWhenPlayAppDeallocatesBeforeTermination() async throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory
            .appendingPathComponent("Wave4DeallocCleanup-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }

        let appURL = tmp.appendingPathComponent("DeallocApp.app", isDirectory: true)
        try fm.createDirectory(at: appURL, withIntermediateDirectories: true)
        let bundleID = "com.example.dealloc.\(UUID().uuidString.prefix(8))"
        try PropertyListSerialization.data(
            fromPropertyList: [
                "CFBundleIdentifier": bundleID,
                "CFBundleDisplayName": "DeallocApp",
                "CFBundleExecutable": "DeallocApp",
                "CFBundleShortVersionString": "1.0"
            ],
            format: .xml,
            options: 0
        ).write(to: appURL.appendingPathComponent("Info.plist"))

        let deps = PlayCoverDependencies(loadInitialData: false, configureDiagnostics: false)
        let monitor = deps.runningAppsMonitor
        weak var weakApp: PlayApp?
        var containerURL: URL?
        var breadcrumbPath = ""

        do {
            let app = PlayApp(appUrl: appURL, dependencies: deps)
            weakApp = app
            let cURL = app.container.containerUrl
            containerURL = cURL
            let ptCacheDir = cURL.appendingPathComponent(
                "Data/Library/Caches/app.makedie.PlayTools",
                isDirectory: true
            )
            try fm.createDirectory(at: ptCacheDir, withIntermediateDirectories: true)
            let breadcrumbURL = ptCacheDir.appendingPathComponent(".launching_in_progress")
            breadcrumbPath = breadcrumbURL.path
            try Data("1".utf8).write(to: breadcrumbURL)

            monitor.attachProcess(
                NSRunningApplication.current,
                to: app,
                hostContext: RunningAppsMonitor.HostLaunchContext(launchDate: Date(), discordLinked: false)
            )
        }
        defer {
            if let containerURL {
                try? fm.removeItem(at: containerURL)
            }
        }
        // Release strong reference so tracked.app becomes nil before termination arrives.
        #expect(weakApp == nil)
        monitor.finalizeTermination(for: appURL, pid: NSRunningApplication.current.processIdentifier)
        #expect(
            deps.startupAlerts.activeAlert
                == .safeModeActivated(
                    appName: "DeallocApp",
                    bundleID: bundleID,
                    breadcrumbPath: breadcrumbPath
                )
        )
    }
}
