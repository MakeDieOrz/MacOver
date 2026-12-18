import Foundation
import SQLite3
import Synchronization
import Testing
@testable import PlayCoverCore

private final class MockHomebrewProcessExecutor: HomebrewProcessExecutor {
    struct Invocation: Equatable, Sendable {
        let executablePath: String
        let arguments: [String]
    }

    let handler: @Sendable (String, [String]) -> HomebrewCommandResult
    let invocations = Mutex<[Invocation]>([])

    init(handler: @escaping @Sendable (String, [String]) -> HomebrewCommandResult) {
        self.handler = handler
    }

    func run(
        executablePath: String,
        arguments: [String],
        environment: [String: String],
        onOutputLine: @escaping @Sendable (String) -> Void
    ) async throws -> HomebrewCommandResult {
        invocations.withLock { $0.append(Invocation(executablePath: executablePath, arguments: arguments)) }
        let result = handler(executablePath, arguments)
        for line in result.output.split(separator: "\n", omittingEmptySubsequences: true) {
            onOutputLine(String(line))
        }
        return result
    }
}

@Suite(.serialized)
struct PlayCoverCoreSPMTests {
    @Test
    func networkRuleParserAndPlayRules() {
        #expect(NetworkRuleParser.isRuleEnabled("example.com"))
        #expect(!NetworkRuleParser.isRuleEnabled("#!OFF example.com"))
        #expect(NetworkRuleParser.isImportableRuleLine("DOMAIN-SUFFIX,example.com"))
        #expect(!NetworkRuleParser.isImportableRuleLine("   # comment"))

        let blockMeta = NetworkRuleParser.classifyRule("api.tracker.example # telemetry")
        #expect(blockMeta.isEnabled)
        #expect(!blockMeta.isAllow)
        #expect(NetworkRuleParser.stripInlineComment(blockMeta.body) == "api.tracker.example")

        let allowMeta = NetworkRuleParser.classifyRule("!https://allowed.example/path")
        #expect(allowMeta.isAllow)
        #expect(NetworkRuleParser.normalizedAllowRule("allowed.example") == "@@allowed.example")

        let built = PlayRules.buildRules(rules: ["host-a", "HOST-B"], bundleID: "com.example.game")
        #expect(!built.isEmpty)
        let template = RuleTemplate(data: ["bundle": "com.example.game"])
        #expect(template.render(template: "id=${bundle}") == "id=com.example.game")
    }

    @Test
    func urlExtensionsAndAppInfoRoundTrip() throws {
        #expect("hello world".esc == "hello\\ world")
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PlayCoverCoreSPMTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let escaped = tmpDir.appendingEscapedPathComponent("a/b")
        #expect(escaped.lastPathComponent == "a:b")

        let sampleFile = tmpDir.appendingPathComponent("sample.bin")
        try Data("playcover".utf8).write(to: sampleFile)
        #expect(sampleFile.sha256?.count == 64)

        let plistURL = tmpDir.appendingPathComponent("Info.plist")
        let initial: [String: Any] = [
            "CFBundleIdentifier": "com.example.spm",
            "CFBundleExecutable": "SampleApp",
            "CFBundleShortVersionString": "1.2.3",
            "MinimumOSVersion": "16.0"
        ]
        let binData = try PropertyListSerialization.data(fromPropertyList: initial, format: .binary, options: 0)
        try binData.write(to: plistURL)

        let info = AppInfo(contentsOf: plistURL)
        #expect(info.bundleIdentifier == "com.example.spm")
        #expect(info.executableName == "SampleApp")
        info.setApplicationCategoryType(.games, persist: true)
        info.assert(minimumVersion: 14.0)
        try info.write()

        let reloaded = AppInfo(contentsOf: plistURL)
        #expect(reloaded.applicationCategoryType == .games)
        #expect(reloaded.minimumOSVersion == "14.0")

        let lazyInfo = AppInfo(
            cachedPlistURL: plistURL,
            cachedFields: AppInfo.CachedFields(
                bundleIdentifier: "com.example.spm",
                bundleName: "SampleApp",
                displayName: "SampleApp",
                bundleVersion: "1.2.3",
                cfBundleVersion: "1",
                executableName: "SampleApp",
                installGeneration: "",
                primaryIconName: "CustomIcon"
            )
        )
        #expect(lazyInfo.bundleIdentifier == "com.example.spm")
        #expect(lazyInfo.primaryIconName == "CustomIcon")
        #expect(lazyInfo.minimumOSVersion == "14.0")
        #expect(lazyInfo.applicationCategoryType == .games)
    }

    @Test
    func playCoverDiagnosticsThreadSafeHooksAndReset() {
        defer { PlayCoverDiagnostics.reset() }
        struct CapturedState {
            var logs: [(String, Bool)] = []
            var errors: [String] = []
            var messages: [String] = []
            var toasts: [(PlayCoverDiagnosticToastKind, String)] = []
        }
        let captured = Mutex(CapturedState())

        PlayCoverDiagnostics.configure(
            logHandler: { msg, isError in captured.withLock { $0.logs.append((msg, isError)) } },
            errorHandler: { msg in captured.withLock { $0.errors.append(msg) } },
            messageHandler: { msg in captured.withLock { $0.messages.append(msg) } },
            toastHandler: { kind, msg, _ in captured.withLock { $0.toasts.append((kind, msg)) } },
            activeToastChecker: { $0 == .network }
        )

        PlayCoverDiagnostics.log("hello", isError: false)
        PlayCoverDiagnostics.reportError(PlayCoverError.infoPlistNotFound)
        PlayCoverDiagnostics.reportMessage("done")
        PlayCoverDiagnostics.showToast(toastType: .notice, toastDetails: "toast-body")

        let snap = captured.withLock { $0 }
        #expect(snap.logs.count == 1)
        #expect(snap.errors.count == 1)
        #expect(snap.messages == ["done"])
        #expect(snap.toasts.first?.0 == .notice)
        #expect(PlayCoverDiagnostics.hasActiveToast(ofType: .network))
        #expect(!PlayCoverDiagnostics.hasActiveToast(ofType: .error))

        PlayCoverDiagnostics.reset()
        #expect(!PlayCoverDiagnostics.hasActiveToast(ofType: .network))
    }

    @Test
    func windowCompatibilityAndPixelBudgetModels() {
        #expect(WindowCompatibilityMode(inverseScreenValues: false, windowFixMethod: 0) == .standard)
        #expect(WindowCompatibilityMode(inverseScreenValues: false, windowFixMethod: 1) == .standard)
        #expect(WindowCompatibilityMode(inverseScreenValues: true, windowFixMethod: 0) == .invertedMetrics)
        #expect(WindowCompatibilityMode(inverseScreenValues: true, windowFixMethod: 1) == .invertedLegacyResize)

        #expect(!WindowCompatibilityMode.standard.legacyValues.inverseScreenValues)
        #expect(WindowCompatibilityMode.standard.legacyValues.windowFixMethod == 0)
        #expect(!WindowCompatibilityMode.standard.requiresAdaptiveResolutionOff)

        #expect(WindowCompatibilityMode.invertedMetrics.legacyValues.inverseScreenValues)
        #expect(WindowCompatibilityMode.invertedMetrics.legacyValues.windowFixMethod == 0)
        #expect(!WindowCompatibilityMode.invertedMetrics.requiresAdaptiveResolutionOff)

        #expect(WindowCompatibilityMode.invertedLegacyResize.legacyValues.inverseScreenValues)
        #expect(WindowCompatibilityMode.invertedLegacyResize.legacyValues.windowFixMethod == 1)
        #expect(WindowCompatibilityMode.invertedLegacyResize.requiresAdaptiveResolutionOff)

        let gib: UInt64 = 1_073_741_824
        #expect(PixelBudget.limit == 2_621_440.0 * 2.0)
        #expect(PixelBudget.adaptiveLimit(forPhysicalMemoryBytes: 8 * gib) == 4_500_000)
        #expect(PixelBudget.adaptiveLimit(forPhysicalMemoryBytes: 16 * gib) == 6_000_000)
        #expect(PixelBudget.adaptiveLimit(forPhysicalMemoryBytes: 24 * gib) == 9_000_000)
        #expect(PixelBudget.adaptiveLimit(forPhysicalMemoryBytes: 32 * gib) == 12_000_000)

        let okBudget = PixelBudget(width: 1920, height: 1080, scaler: 1.0, physicalMemoryBytes: 8 * gib)
        #expect(abs(okBudget.weightedPixels - 2_073_600) <= 0.5)
        #expect(okBudget.renderedWidth == 1920)
        #expect(okBudget.renderedHeight == 1080)
        #expect(!okBudget.exceedsMaxTextureEdge)
        #expect(okBudget.level == .ok)

        let cautionBudget = PixelBudget(width: 1920, height: 1080, scaler: 2.0, physicalMemoryBytes: 24 * gib)
        #expect(abs(cautionBudget.weightedPixels - 8_294_400) <= 0.5)
        #expect(cautionBudget.renderedWidth == 3840)
        #expect(cautionBudget.renderedHeight == 2160)
        #expect(!cautionBudget.exceedsMaxTextureEdge)
        #expect(cautionBudget.level == .caution)

        let highMemBudget = PixelBudget(width: 1920, height: 1080, scaler: 2.0, physicalMemoryBytes: 32 * gib)
        #expect(highMemBudget.level == .ok)

        let edge4096Exact = PixelBudget(width: 2048, height: 1536, scaler: 2.0, physicalMemoryBytes: 32 * gib)
        #expect(edge4096Exact.renderedWidth == 4096)
        #expect(edge4096Exact.renderedHeight == 3072)
        #expect(!edge4096Exact.exceedsMaxTextureEdge)

        let edgeOver4096 = PixelBudget(width: 1920, height: 1080, scaler: 2.2, physicalMemoryBytes: 32 * gib)
        #expect(edgeOver4096.renderedWidth == 4224)
        #expect(edgeOver4096.renderedHeight == 2376)
        #expect(edgeOver4096.exceedsMaxTextureEdge)

        let overBudget = PixelBudget(width: 2560, height: 1440, scaler: 2.0, physicalMemoryBytes: 16 * gib)
        #expect(abs(overBudget.weightedPixels - 14_745_600) <= 0.5)
        #expect(overBudget.level == .over)
        #expect(overBudget.exceedsMaxTextureEdge)
        #expect(abs(overBudget.fittedScaler - 1.2) <= 0.001)
        let fitted = PixelBudget(
            width: 2560, height: 1440, scaler: overBudget.fittedScaler, physicalMemoryBytes: 16 * gib
        )
        #expect(fitted.level != .over)

        let over8GB = PixelBudget(width: 1920, height: 1080, scaler: 2.0, physicalMemoryBytes: 8 * gib)
        #expect(over8GB.level == .over)
        #expect(abs(over8GB.fittedScaler - 1.4) <= 0.001)
        #expect(
            PixelBudget(width: 1920, height: 1080, scaler: over8GB.fittedScaler, physicalMemoryBytes: 8 * gib).level
                != .over
        )

        #expect(PixelBudget(width: 0, height: 1080, scaler: 2.0).weightedPixels == 0)
        #expect(PixelBudget(width: 0, height: 1080, scaler: 2.0).renderedWidth == 0)
        #expect(PixelBudget(width: 0, height: 1080, scaler: 2.0).fittedScaler == 1.0)
        #expect(PixelBudget(width: 1920, height: 1080, scaler: -1.0).weightedPixels == 0)
        #expect(!PixelBudget(width: 1920, height: 1080, scaler: -1.0).exceedsMaxTextureEdge)

        let exactBoundary8GB = PixelBudget(width: 3000, height: 1500, scaler: 1.5, physicalMemoryBytes: 8 * gib)
        #expect(exactBoundary8GB.level == .over)
        #expect(abs(exactBoundary8GB.fittedScaler - 0.9) <= 0.001)
        let fittedBoundary8GB = PixelBudget(
            width: 3000,
            height: 1500,
            scaler: exactBoundary8GB.fittedScaler,
            physicalMemoryBytes: 8 * gib
        )
        #expect(fittedBoundary8GB.ratio < 1.0)
        #expect(fittedBoundary8GB.level != .over)

        let exactBoundary16GB = PixelBudget(width: 3000, height: 2000, scaler: 1.4, physicalMemoryBytes: 16 * gib)
        #expect(abs(exactBoundary16GB.fittedScaler - 0.9) <= 0.001)
        #expect(
            PixelBudget(
                width: 3000,
                height: 2000,
                scaler: exactBoundary16GB.fittedScaler,
                physicalMemoryBytes: 16 * gib
            ).ratio < 1.0
        )

        let extremeBudget = PixelBudget(width: 7680, height: 4320, scaler: 2.0, physicalMemoryBytes: 8 * gib)
        #expect(abs(extremeBudget.fittedScaler - 0.5) <= 0.001)

        let hugeBudget = PixelBudget(width: 7680, height: 4320, scaler: 1e16, physicalMemoryBytes: 8 * gib)
        #expect(hugeBudget.renderedWidth == Int.max)
        #expect(hugeBudget.renderedHeight == Int.max)
        #expect(hugeBudget.exceedsMaxTextureEdge)
        let infBudget = PixelBudget(width: 7680, height: 4320, scaler: .infinity, physicalMemoryBytes: 8 * gib)
        #expect(infBudget.renderedWidth == 0)
        #expect(infBudget.renderedHeight == 0)
    }

    @Test
    func strictEmulationEnumsAndDeviceDisplaySpecs() {
        #expect(StrictViewportOrientation(rawSetting: nil) == .landscape)
        #expect(StrictViewportOrientation(rawSetting: " Portrait \n") == .portrait)
        #expect(StrictViewportOrientation(rawSetting: "bogus") == .landscape)
        #expect(StrictViewportOrientation.landscape.displayRotationTag == 0)
        #expect(StrictViewportOrientation.portrait.displayRotationTag == 1)

        #expect(StrictViewportScaleMode(rawSetting: nil) == .fitScreen)
        #expect(StrictViewportScaleMode(rawSetting: "native1x") == .native1x)
        #expect(StrictViewportScaleMode(rawSetting: "NATIVE") == .native1x)
        #expect(StrictViewportScaleMode(rawSetting: "unknown") == .fitScreen)

        let expectedSpecs: [(String, Int, Int, Double, Int, Bool)] = [
            ("iPad6,7", 2048, 2732, 2.0, 60, true),
            ("iPad8,6", 2048, 2732, 2.0, 120, true),
            ("iPad13,8", 2048, 2732, 2.0, 120, true),
            ("iPad14,5", 2048, 2732, 2.0, 120, true),
            ("iPad16,6", 2064, 2752, 2.0, 120, true),
            ("iPad17,3", 2064, 2752, 2.0, 120, true),
            ("iPhone12,5", 1242, 2688, 3.0, 60, false),
            ("iPhone14,3", 1284, 2778, 3.0, 120, false),
            ("iPhone15,3", 1290, 2796, 3.0, 120, false),
            ("iPhone16,2", 1290, 2796, 3.0, 120, false),
            ("iPhone17,2", 1320, 2868, 3.0, 120, false),
            ("iPhone18,2", 1320, 2868, 3.0, 120, false)
        ]
        for (model, pxW, pxH, scale, fps, isIPad) in expectedSpecs {
            let spec = StrictDeviceDisplaySpec.resolve(for: model)
            #expect(spec.portraitPixelWidth == pxW)
            #expect(spec.portraitPixelHeight == pxH)
            #expect(spec.nativeScale == scale)
            #expect(spec.maxFrameRateHz == fps)
            #expect(spec.isIPad == isIPad)
        }

        let m4Pad = StrictDeviceDisplaySpec.resolve(for: "iPad16,6")
        #expect(m4Pad.isMSeriesIPad)
        #expect(m4Pad.logicalSize(orientation: .portrait).width == 1032)
        #expect(m4Pad.logicalSize(orientation: .portrait).height == 1376)
        #expect(m4Pad.logicalSize(orientation: .landscape).width == 1376)
        #expect(m4Pad.logicalSize(orientation: .landscape).height == 1032)

        let a12xPad = StrictDeviceDisplaySpec.resolve(for: "iPad8,6")
        #expect(!a12xPad.isMSeriesIPad)

        let unknownPhone = StrictDeviceDisplaySpec.resolve(for: "iPhone99,1")
        #expect(!unknownPhone.isIPad)
        #expect(unknownPhone.nativeScale == 3.0)
        #expect(unknownPhone.portraitPixelWidth == 1320)

        let unknownPad = StrictDeviceDisplaySpec.resolve(for: "")
        #expect(unknownPad.isIPad)
        #expect(unknownPad.nativeScale == 2.0)
        #expect(unknownPad.portraitPixelWidth == 2048)
    }

    @Test
    func frameRateTargetReportedIOSVersionAndRestartFields() {
        #expect(FrameRateTarget(rawSetting: nil) == .adaptive)
        #expect(FrameRateTarget.adaptive.targetHz == nil)
        #expect(FrameRateTarget(rawSetting: "unknown") == .adaptive)
        #expect(FrameRateTarget(rawSetting: " 120 ").targetHz == 120)
        #expect(FrameRateTarget(rawSetting: "60Hz").targetHz == 60)
        #expect(FrameRateTarget(rawSetting: "fixed30").targetHz == 30)

        #expect(ReportedIOSVersionMode(rawSetting: nil) == .automatic)
        #expect(ReportedIOSVersionMode(rawSetting: "unexpected") == .automatic)
        #expect(ReportedIOSVersionMode(rawSetting: "follow_host") == .followHost)
        #expect(ReportedIOSVersionMode(rawSetting: "host") == .followHost)
        #expect(ReportedIOSVersionMode(rawSetting: "18.3") == .compat18_3)
        #expect(ReportedIOSVersionMode(rawSetting: "ios18_3") == .compat18_3)
        #expect(ReportedIOSVersionMode.compat18_3Version == "18.3")
        #expect(ReportedIOSVersionMode.compat18_3Build == "22D63")
        #expect(ReportedIOSVersionMode.compat18_3KernelRelease == "24.3.0")

        #expect(ReportedIOSVersionMode(rawSetting: "compat13_7") == .compat13_7)
        #expect(ReportedIOSVersionMode(rawSetting: "13.7") == .compat13_7)
        #expect(ReportedIOSVersionMode(rawSetting: "ios13_7") == .compat13_7)
        #expect(ReportedIOSVersionMode.compat13_7Version == "13.7")
        #expect(ReportedIOSVersionMode.compat13_7Build == "17H35")
        #expect(ReportedIOSVersionMode.compat13_7KernelRelease == "19.6.0")
        #expect(ReportedIOSVersionMode.supportsIOS13(deviceModel: "iPad6,7"))
        #expect(ReportedIOSVersionMode.supportsIOS13(deviceModel: "iPad8,6"))
        #expect(ReportedIOSVersionMode.supportsIOS13(deviceModel: "iPhone12,5"))
        #expect(!ReportedIOSVersionMode.supportsIOS13(deviceModel: "iPad13,8"))
        #expect(ReportedIOSVersionMode.effectiveDeviceModel("iPad13,8", for: .compat13_7) == "iPad8,6")
        #expect(ReportedIOSVersionMode.effectiveDeviceModel("iPhone17,2", for: .compat13_7) == "iPhone12,5")
        #expect(ReportedIOSVersionMode.effectiveDeviceModel("iPad6,7", for: .compat13_7) == "iPad6,7")
        #expect(ReportedIOSVersionMode.effectiveDeviceModel("iPad13,8", for: .automatic) == "iPad13,8")
        #expect(ReportedIOSVersionMode.effectiveDeviceModel("", for: .automatic) == "iPad13,8")
        #expect(ReportedIOSVersionMode.effectiveDeviceModel("   ", for: .automatic) == "iPad13,8")
        #expect(ReportedIOSVersionMode.effectiveDeviceModel("", for: .compat13_7) == "iPad8,6")

        #expect(!ReportedIOSVersionMode.isMinimumOSVersion("13.0", higherThan: 13, minor: 7))
        #expect(!ReportedIOSVersionMode.isMinimumOSVersion("13.7", higherThan: 13, minor: 7))
        #expect(ReportedIOSVersionMode.isMinimumOSVersion("13.7.1", higherThan: 13, minor: 7))
        #expect(ReportedIOSVersionMode.isMinimumOSVersion("14.0", higherThan: 13, minor: 7))
        #expect(!ReportedIOSVersionMode.isMinimumOSVersion("12.4", higherThan: 13, minor: 7))
        #expect(!ReportedIOSVersionMode.isMinimumOSVersion("", higherThan: 13, minor: 7))

        #expect(PlayCoverRestartField.allCases.count == 35)
        #expect(PlayCoverRestartField.allCases.contains(.networkProxy))
        #expect(PlayCoverRestartField.allCases.contains(.sandboxPermissions))
        #expect(PlayCoverRestartField.allCases.contains(.windowCompatibility))
        #expect(PlayCoverRestartField.allCases.contains(.frameRateTarget))
        #expect(PlayCoverRestartField.allCases.contains(.reportedIOSVersion))
        #expect(PlayCoverRestartField.allCases.contains(.interceptInlineSyscalls))
        #expect(PlayCoverRestartField.allCases.contains(.enableAutomationBridge))
        #expect(PlayCoverRestartField.allCases.contains(.enableCustomCertificates))
        #expect(PlayCoverRestartField.allCases.contains(.mitmAllowPinningBypass))
        #expect(PlayCoverRestartField.allCases.contains(.hideProxyFromApp))
        #expect(PlayCoverRestartField.allCases.contains(.strictEmulationMode))
        #expect(PlayCoverRestartField.allCases.contains(.strictViewportOrientation))
        #expect(PlayCoverRestartField.allCases.contains(.strictViewportScaleMode))
        #expect(PlayCoverRestartField.allCases.contains(.injectIosFrameworks))
        #expect(PlayCoverRestartField.allCases.contains(.runtimeTelemetry))
    }

    @Test
    func networkVMConnectivityCheckIsThreadSafeAndFast() async {
        let initial = await NetworkVM.isConnectedToNetworkAsync()
        let results = await withTaskGroup(of: Bool.self, returning: [Bool].self) { group in
            for _ in 0..<8 {
                group.addTask {
                    NetworkVM.isConnectedToNetwork()
                }
            }
            var collected: [Bool] = []
            for await value in group {
                collected.append(value)
            }
            return collected
        }
        #expect(results.count == 8)
        #expect(results.allSatisfy { $0 == initial })
    }

    @Test
    func appSettingsSchemaRoundTripMalformedFallbackAndOEMIDs() throws {
        var original = AppSettingsData()
        #expect(!original.quitOnWindowClose)
        original.bundleIdentifier = "com.example.schema"
        original.strictEmulationMode = true
        original.strictViewportOrientation = .portrait
        original.strictViewportScaleMode = .native1x
        original.iosDeviceModel = "iPhone15,3"
        original.bypass = false
        original.quitOnWindowClose = true

        let encoded = try PropertyListEncoder().encode(original)
        let decoded = try PropertyListDecoder().decode(AppSettingsData.self, from: encoded)
        #expect(decoded == original)
        #expect(decoded.quitOnWindowClose)
        #expect(decoded.effectiveBypass)
        #expect(decoded.effectiveWindowWidth == 430)
        #expect(decoded.effectiveWindowHeight == 932)
        #expect(decoded.effectiveCustomScaler == 3.0)
        #expect(decoded.effectiveDisplayRotation == 1)
        #expect(StrictDeviceDisplaySpec.oemID(for: "iPhone15,3") == "D74AP")
        #expect(StrictDeviceDisplaySpec.oemID(for: "unknown") == "J522AP")

        let malformed = Data(#"{"sensitivity":"bad","customScaler":3,"strictViewportOrientation":99}"#.utf8)
        let tolerant = try JSONDecoder().decode(AppSettingsData.self, from: malformed)
        #expect(tolerant.sensitivity == 50)
        #expect(tolerant.customScaler == 3.0)
        #expect(tolerant.strictViewportOrientation == .landscape)
        #expect(tolerant.strictViewportScaleMode == .fitScreen)
        #expect(!tolerant.quitOnWindowClose)
    }

    @Test
    func keyCoverVaultStorePBKDF2PermsAndKeyEncryption() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("KeyCoverVaultSPM-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let storeDir = root.appendingPathComponent("KeyCover", isDirectory: true)
        let chainDir = root.appendingPathComponent("PlayChain", isDirectory: true)
        try FileManager.default.createDirectory(at: chainDir, withIntermediateDirectories: true)

        let vault = KeyCoverVaultStore(storeDirectory: storeDir)
        let record = try #require(vault.makePasswordVerifierRecord(password: "correct-horse", iterations: 10_000))
        try vault.writeRecord(record)

        let attrs = try FileManager.default.attributesOfItem(atPath: vault.recordURL.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(perms == 0o600)

        let loaded = try #require(vault.readRecord())
        #expect(vault.verify(password: "correct-horse", against: loaded))
        #expect(!vault.verify(password: "wrong-password", against: loaded))

        let selfRecord = vault.makeSelfGeneratedRecord(key: KeyCoverVaultStore.generateSecurePassword())
        try vault.writeRecord(selfRecord)
        #expect(vault.readRecord() == selfRecord)

        let key = KeyCoverKey(appBundleID: "com.example.vault", playChainDirectory: chainDir)
        try Data("sqlite-bytes".utf8).write(to: key.decryptedKeyDB)
        try Data("wal".utf8).write(to: URL(fileURLWithPath: key.decryptedKeyDB.path + "-wal"))
        #expect(KeyCoverVaultStore.listKeychains(in: chainDir) == [key])
        #expect(KeyCoverVaultStore.unlockedCount(in: [key]) == 1)

        try key.encryptKeyDB(plainTextKey: "secret-pass")
        #expect(key.chainEncryptionStatus)
        #expect(!FileManager.default.fileExists(atPath: key.decryptedKeyDB.path))
        #expect(!FileManager.default.fileExists(atPath: key.decryptedKeyDB.path + "-wal"))
        #expect(key.canDecrypt(plainTextKey: "secret-pass"))
        #expect(!key.canDecrypt(plainTextKey: "bad-pass"))

        try key.decryptKeyDB(plainTextKey: "secret-pass")
        #expect(!key.chainEncryptionStatus)
        #expect(try Data(contentsOf: key.decryptedKeyDB) == Data("sqlite-bytes".utf8))
    }

    @Test
    func appSettingsPersistencePreservesDiskKeysAndAutoResolution() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppSettingsPersistenceSPM-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let settingsURL = dir.appendingPathComponent("com.example.app.plist")
        let initialPlist = try PropertyListSerialization.data(
            fromPropertyList: [
                "bundleIdentifier": "com.example.app",
                "keymappingDisabledAt": 42.5,
                "customExtraKey": "keep-me"
            ],
            format: .xml,
            options: 0
        )
        try initialPlist.write(to: settingsURL)

        var snapshot = try AppSettingsPersistence.decode(from: settingsURL)
        snapshot.bypass = false
        let persisted = try AppSettingsPersistence.encode(snapshot, to: settingsURL, preservingExistingKeys: true)
        #expect(persisted.keymappingDisabledAt == 42.5)

        let rawDisk = try PropertyListSerialization.propertyList(
            from: Data(contentsOf: settingsURL), options: [], format: nil
        ) as? [String: Any]
        #expect(rawDisk?["customExtraKey"] as? String == "keep-me")
        #expect(rawDisk?["bypass"] as? Bool == false)

        let bakURL = AppSettingsPersistence.preserveUnreadableFileIfPresent(
            at: settingsURL,
            bundleIdentifier: "com.example.app"
        )
        #expect(bakURL != nil)
        #expect(FileManager.default.fileExists(atPath: settingsURL.appendingPathExtension("bak").path))

        let notchAuto = AppSettingsPersistence.autoResolution(screenWidth: 1512, screenHeight: 982, hasNotch: true)
        #expect(notchAuto.width == 1512)
        #expect(notchAuto.height == 945)
        let plainAuto = AppSettingsPersistence.autoResolution(screenWidth: 1920, screenHeight: 1080, hasNotch: false)
        #expect(plainAuto == (1920, 1080))
    }

    @Test
    func appRunStateTransitionsAndSortRanks() {
        #expect(AppRunState.idle.sortRank == 2)
        #expect(!AppRunState.idle.isRunning && !AppRunState.idle.isBusy)

        let prep = AppRunState.preparing(.verifying)
        #expect(prep.isStarting && prep.isBusy && !prep.isRunning)
        #expect(prep.sortRank == 1)
        #expect(AppLaunchStage.verifying.localizationKey == "app.state.preparing.verifying")
        #expect(AppLaunchStage.unlocking.localizationKey == "app.state.preparing.unlocking")
        #expect(AppLaunchStage.opening.localizationKey == "app.state.preparing.opening")

        #expect(AppRunState.launching.isStarting && AppRunState.launching.sortRank == 1)
        #expect(AppRunState.terminating.isTerminating && AppRunState.terminating.isBusy)
        #expect(AppRunState.terminating.sortRank == 1)

        let bgRunning = AppRunState.running(isActive: false)
        #expect(bgRunning.isRunning && !bgRunning.isActive && !bgRunning.isBusy)
        #expect(bgRunning.sortRank == 0)

        let fgRunning = AppRunState.running(isActive: true)
        #expect(fgRunning.isRunning && fgRunning.isActive && fgRunning.sortRank == 0)
    }

    @Test
    func reportedIOS183CoercionDisplayNormalizationAndNewRestartFields() {
        #expect(ReportedIOSVersionMode.supportsIOS18_3(deviceModel: "iPhone17,2"))
        #expect(!ReportedIOSVersionMode.supportsIOS18_3(deviceModel: "iPhone18,2"))
        #expect(ReportedIOSVersionMode.supportsIOS18_3(deviceModel: "iPad16,6"))
        #expect(!ReportedIOSVersionMode.supportsIOS18_3(deviceModel: "iPad17,3"))
        #expect(ReportedIOSVersionMode.effectiveDeviceModel("iPhone18,2", for: .compat18_3) == "iPhone17,2")
        #expect(ReportedIOSVersionMode.effectiveDeviceModel("iPad17,3", for: .compat18_3) == "iPad16,6")
        #expect(ReportedIOSVersionMode.effectiveDeviceModel("iPhone18,2", for: .automatic) == "iPhone18,2")

        let base = AppSettingsData()
        var updated = base
        updated.resolution = 2
        updated.aspectRatio = 2
        updated.normalizeDisplaySettings(previous: base)
        #expect(updated.windowWidth == 1728)
        #expect(updated.windowHeight == 1080)

        var customResize = base
        customResize.resizableAspectRatioType = 3
        customResize.normalizeDisplaySettings(previous: base)
        #expect(customResize.resizableAspectRatioWidth == 16)
        #expect(customResize.resizableAspectRatioHeight == 9)

        var resetResize = customResize
        resetResize.resizableAspectRatioType = 0
        resetResize.normalizeDisplaySettings(previous: customResize)
        #expect(resetResize.resizableAspectRatioWidth == 0)
        #expect(resetResize.resizableAspectRatioHeight == 0)

        var explicitWidth = base
        explicitWidth.windowWidth = 2560
        explicitWidth.normalizeDisplaySettings(previous: base)
        #expect(explicitWidth.windowWidth == 2560)

        var netChanged = base
        netChanged.enableCustomCertificates = true
        netChanged.mitmAllowPinningBypass = true
        netChanged.hideProxyFromApp = false
        let restartFields = netChanged.restartRequiredChanges(comparedTo: base)
        #expect(restartFields.contains(.enableCustomCertificates))
        #expect(restartFields.contains(.mitmAllowPinningBypass))
        #expect(restartFields.contains(.hideProxyFromApp))
    }

    @Test
    func shellBundleIdentifierValidationRejectsFlagsAndTraversal() {
        #expect(Shell.isValidBundleIdentifier("com.example.game"))
        #expect(Shell.isValidBundleIdentifier("app.makedie.MacOver"))
        #expect(Shell.isValidBundleIdentifier("com.a-b.c_1"))
        #expect(!Shell.isValidBundleIdentifier(""))
        #expect(!Shell.isValidBundleIdentifier("-globalDomain"))
        #expect(!Shell.isValidBundleIdentifier(".leading"))
        #expect(!Shell.isValidBundleIdentifier("trailing."))
        #expect(!Shell.isValidBundleIdentifier("nodot"))
        #expect(!Shell.isValidBundleIdentifier("com..double"))
        #expect(!Shell.isValidBundleIdentifier("../escape"))
        #expect(!Shell.isValidBundleIdentifier("com.bad/slash"))
        #expect(!Shell.isValidBundleIdentifier(String(repeating: "a.", count: 70)))

        #expect(throws: (any Error).self) {
            try Shell.setMetalHUD("-globalDomain", enabled: true)
        }
    }

    @Test
    func canonicalNetworkRuleEngineMatchesRuntimeSemantics() {
        let engine = CanonicalNetworkRuleEngine(rawPatterns: [
            "DOMAIN,exact.example.com",
            "DOMAIN-SUFFIX,suffix.example.com",
            "DOMAIN-KEYWORD,telemetry",
            "URL-REGEX,^https://api\\.example\\.com/v[0-9]{1,3}/events$,MOCK-200",
            "DOMAIN,drop.example.com,REJECT-DROP",
            "||ads.example.com^$third-party",
            "@@||safe.ads.example.com",
            "#!OFF DOMAIN,disabled.example.com"
        ])

        #expect(
            engine.evaluate(host: "exact.example.com", urlString: "https://exact.example.com/")
                == .block(.defaultBlock)
        )
        #expect(
            engine.evaluate(host: "sub.exact.example.com", urlString: "https://sub.exact.example.com/")
                == .pass
        )
        #expect(
            engine.evaluate(host: "a.suffix.example.com", urlString: "https://a.suffix.example.com/")
                == .block(.defaultBlock)
        )
        #expect(
            engine.evaluate(host: "notsuffix.example.com", urlString: "https://notsuffix.example.com/")
                == .pass
        )

        // DOMAIN-KEYWORD must inspect host only, not URL path
        #expect(
            engine.evaluate(host: "telemetry.app.com", urlString: "https://telemetry.app.com/")
                == .block(.defaultBlock)
        )
        #expect(
            engine.evaluate(host: "safe.app.com", urlString: "https://safe.app.com/telemetry/ping")
                == .pass
        )

        // URL-REGEX preserves commas inside quantifiers and honors per-rule action
        #expect(
            engine.evaluate(host: "api.example.com", urlString: "https://api.example.com/v12/events")
                == .block(.forceMock200)
        )
        #expect(
            engine.evaluate(host: "drop.example.com", urlString: "https://drop.example.com/ping")
                == .block(.forceFail)
        )

        // Adblock || with $options and @@ allow override
        #expect(
            engine.evaluate(host: "sub.ads.example.com", urlString: "https://sub.ads.example.com/ad")
                == .block(.defaultBlock)
        )
        #expect(
            engine.evaluate(host: "safe.ads.example.com", urlString: "https://safe.ads.example.com/ok")
                == .allow
        )
        #expect(
            engine.evaluate(host: "disabled.example.com", urlString: "https://disabled.example.com/")
                == .pass
        )

        // Tunnel host-level decision
        #expect(engine.evaluateHostForTunnel(host: "exact.example.com") == .block(.defaultBlock))
        #expect(engine.evaluateHostForTunnel(host: "sub.exact.example.com") == .pass)
        #expect(engine.evaluateHostForTunnel(host: "safe.ads.example.com") == .allow)
    }

    @Test
    func keyCoverVaultCheckpointsRealSQLiteWALAndRejectsTamperedGCM() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("KeyCoverWAL-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let key = KeyCoverKey(appBundleID: "com.example.wal", playChainDirectory: root)
        var db: OpaquePointer?
        #expect(sqlite3_open(key.decryptedKeyDB.path, &db) == SQLITE_OK)
        #expect(sqlite3_exec(db, "PRAGMA journal_mode=WAL;", nil, nil, nil) == SQLITE_OK)
        #expect(sqlite3_exec(db, "CREATE TABLE kv (k TEXT PRIMARY KEY, v TEXT);", nil, nil, nil) == SQLITE_OK)
        #expect(sqlite3_exec(db, "INSERT INTO kv VALUES ('token', 'super-secret-wal');", nil, nil, nil) == SQLITE_OK)
        // Hold WAL contents on disk by disabling auto-checkpoint before closing
        #expect(sqlite3_exec(db, "PRAGMA wal_autocheckpoint=0;", nil, nil, nil) == SQLITE_OK)
        #expect(sqlite3_exec(db, "INSERT INTO kv VALUES ('token2', 'wal-only-row');", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)

        try key.encryptKeyDB(plainTextKey: "pass-123")
        #expect(key.chainEncryptionStatus)
        let encData = try Data(contentsOf: key.encryptedKeyDB)
        #expect(encData.starts(with: Data("MCKV1\0\0\0".utf8)))
        let encPerms = (try FileManager.default.attributesOfItem(
            atPath: key.encryptedKeyDB.path
        )[.posixPermissions] as? NSNumber)?.intValue
        #expect(encPerms == 0o600)

        // Wrong password must throw without deleting .keyCover
        #expect(throws: (any Error).self) {
            try key.decryptKeyDB(plainTextKey: "wrong-pass")
        }
        #expect(FileManager.default.fileExists(atPath: key.encryptedKeyDB.path))

        // Tampered ciphertext must fail authentication without deleting .keyCover
        var tampered = encData
        tampered[tampered.count - 1] ^= 0xFF
        try tampered.write(to: key.encryptedKeyDB)
        #expect(!key.canDecrypt(plainTextKey: "pass-123"))
        #expect(throws: (any Error).self) {
            try key.decryptKeyDB(plainTextKey: "pass-123")
        }
        #expect(FileManager.default.fileExists(atPath: key.encryptedKeyDB.path))

        // Restore valid ciphertext, plant stale -wal sidecar, and verify decrypt removes it and keeps WAL rows
        try encData.write(to: key.encryptedKeyDB)
        let staleWAL = URL(fileURLWithPath: key.decryptedKeyDB.path + "-wal")
        try Data("stale-garbage-wal".utf8).write(to: staleWAL)

        try key.decryptKeyDB(plainTextKey: "pass-123")
        #expect(!FileManager.default.fileExists(atPath: staleWAL.path))
        let decPerms = (try FileManager.default.attributesOfItem(
            atPath: key.decryptedKeyDB.path
        )[.posixPermissions] as? NSNumber)?.intValue
        #expect(decPerms == 0o600)

        var reopened: OpaquePointer?
        #expect(sqlite3_open_v2(key.decryptedKeyDB.path, &reopened, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
        defer { if let reopened { sqlite3_close(reopened) } }
        var stmt: OpaquePointer?
        #expect(sqlite3_prepare_v2(reopened, "SELECT v FROM kv WHERE k = 'token2';", -1, &stmt, nil) == SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        #expect(sqlite3_step(stmt) == SQLITE_ROW)
        let value = sqlite3_column_text(stmt, 0).map { String(cString: $0) }
        #expect(value == "wal-only-row")
    }

    @Test
    func appInfoDefaultInstallGenerationKeyMatchesInstaller() {
        let missingPlist = URL(fileURLWithPath: "/nonexistent/Info.plist")
        let lazyInfo = AppInfo(
            cachedPlistURL: missingPlist,
            cachedFields: AppInfo.CachedFields(
                bundleIdentifier: "com.example.gen",
                bundleName: "Gen",
                displayName: "Gen",
                bundleVersion: "1.0",
                cfBundleVersion: "1",
                executableName: "Gen",
                installGeneration: "gen-42",
                primaryIconName: "AppIcon"
            )
        )
        #expect(lazyInfo[string: "PCInstallGeneration"] == "gen-42")
    }

    @Test
    func reportedIOSVersionModeEnforcesDeviceModelMinMaxBounds() {
        // iPad6,7 max iPadOS 16 -> coerced on 18.3 and 26, valid on 13.7
        #expect(ReportedIOSVersionMode.effectiveDeviceModel("iPad6,7", for: .compat13_7) == "iPad6,7")
        #expect(!ReportedIOSVersionMode.supportsIOS18_3(deviceModel: "iPad6,7"))
        #expect(ReportedIOSVersionMode.effectiveDeviceModel("iPad6,7", for: .compat18_3) == "iPad13,8")
        #expect(
            ReportedIOSVersionMode.effectiveDeviceModel("iPad6,7", for: .automatic, hostIOSMajor: 26) == "iPad13,8"
        )

        // iPad8,6 valid on 18.3, coerced on iOS 26; iPhone12,5 valid on 13.7, 18.3, and 26 (PTSystemSpoofer parity)
        #expect(ReportedIOSVersionMode.effectiveDeviceModel("iPad8,6", for: .compat18_3) == "iPad8,6")
        #expect(ReportedIOSVersionMode.effectiveDeviceModel("iPhone12,5", for: .compat18_3) == "iPhone12,5")
        #expect(
            ReportedIOSVersionMode.effectiveDeviceModel("iPad8,6", for: .automatic, hostIOSMajor: 26) == "iPad13,8"
        )
        let iphone12On26 = ReportedIOSVersionMode.effectiveDeviceModel(
            "iPhone12,5",
            for: .followHost,
            hostIOSMajor: 26
        )
        #expect(iphone12On26 == "iPhone12,5")

        // iPhone18,2 / iPad17,3 min iOS 26 -> coerced to newest compatible model on iOS 17/18 and preserved on 26
        #expect(
            ReportedIOSVersionMode.effectiveDeviceModel("iPhone18,2", for: .automatic, hostIOSMajor: 18) == "iPhone17,2"
        )
        #expect(
            ReportedIOSVersionMode.effectiveDeviceModel("iPhone18,2", for: .automatic, hostIOSMajor: 17) == "iPhone16,2"
        )
        #expect(
            ReportedIOSVersionMode.effectiveDeviceModel("iPad17,3", for: .automatic, hostIOSMajor: 18) == "iPad16,6"
        )
        #expect(
            ReportedIOSVersionMode.effectiveDeviceModel("iPad17,3", for: .automatic, hostIOSMajor: 16) == "iPad14,5"
        )
        #expect(
            ReportedIOSVersionMode.effectiveDeviceModel("iPhone18,2", for: .compat13_7) == "iPhone12,5"
        )
        #expect(
            ReportedIOSVersionMode.effectiveDeviceModel("iPhone18,2", for: .automatic, hostIOSMajor: 26) == "iPhone18,2"
        )
        #expect(
            ReportedIOSVersionMode.effectiveDeviceModel("iPad17,3", for: .automatic, hostIOSMajor: 26) == "iPad17,3"
        )
    }

    @Test
    func appIntegrityDetectsCaseInsensitiveApplicationsPath() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("AppIntegrityTest-\(UUID().uuidString)")
        let fakeApps = tempRoot.appendingPathComponent("Applications", isDirectory: true)
        let fakeDownloads = tempRoot.appendingPathComponent("Downloads", isDirectory: true)
        try fm.createDirectory(at: fakeApps, withIntermediateDirectories: true)
        try fm.createDirectory(at: fakeDownloads, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let lowerApp = fakeApps.appendingPathComponent("macover.app", isDirectory: true)
        let expectedApp = fakeApps.appendingPathComponent("MacOver.app", isDirectory: true)
        let downloadsApp = fakeDownloads.appendingPathComponent("MacOver.app", isDirectory: true)
        try fm.createDirectory(at: lowerApp, withIntermediateDirectories: true)
        try fm.createDirectory(at: downloadsApp, withIntermediateDirectories: true)

        #expect(AppIntegrity.isURLInsideApplications(
            lowerApp,
            expectedAppURL: expectedApp,
            applicationsDirURL: fakeApps
        ))
        #expect(!AppIntegrity.isURLInsideApplications(
            downloadsApp,
            expectedAppURL: expectedApp,
            applicationsDirURL: fakeApps
        ))
    }

    @Test
    func appInfoConcurrentHydrationAndMutationIsThreadSafe() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppInfoConcurrency-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let plistURL = dir.appendingPathComponent("Info.plist")
        let plistData = try PropertyListSerialization.data(
            fromPropertyList: [
                "CFBundleIdentifier": "com.example.concurrent",
                "CFBundleName": "Concurrent",
                "CFBundleDisplayName": "Concurrent",
                "CFBundleShortVersionString": "1.0",
                "CFBundleExecutable": "Concurrent",
                "MinimumOSVersion": "15.0",
                "CFBundleIcons": ["CFBundlePrimaryIcon": ["CFBundleIconFiles": ["AppIcon60x60"]]]
            ],
            format: .xml,
            options: 0
        )
        try plistData.write(to: plistURL)

        let info = AppInfo(
            cachedPlistURL: plistURL,
            cachedFields: AppInfo.CachedFields(
                bundleIdentifier: "com.example.concurrent",
                bundleName: "Concurrent",
                displayName: "Concurrent",
                bundleVersion: "1.0",
                cfBundleVersion: "1",
                executableName: "Concurrent",
                installGeneration: "1",
                primaryIconName: "AppIcon"
            )
        )

        await withTaskGroup(of: Void.self) { group in
            for idx in 0..<24 {
                group.addTask {
                    _ = info.minimumOSVersion
                    _ = info.primaryIconName
                    _ = info.lsEnvironment
                    _ = info.bundleIdentifier
                    info[string: "CustomKey\(idx % 4)"] = "val-\(idx)"
                }
            }
        }
        #expect(info.minimumOSVersion == "15.0")
        #expect(info.primaryIconName == "AppIcon60x60")
    }

    @Test
    func canonicalNetworkRuleEngineAllowRegexMatchesPTNetworkRulesParity() {
        // Grouped scheme+host allow regex exempts only matching hosts from tunnel block
        let grouped = CanonicalNetworkRuleEngine(rawPatterns: [
            "example.com",
            "@@/^https?://(api|cdn)\\.example\\.com(:443)?/v1/"
        ])
        #expect(grouped.evaluateHostForTunnel(host: "api.example.com") == .allow)
        #expect(grouped.evaluateHostForTunnel(host: "cdn.example.com") == .allow)
        #expect(grouped.evaluateHostForTunnel(host: "ads.example.com") == .block(.defaultBlock))

        // Scheme-less host-bounded allow regex exempts matching host without failing open globally
        let schemeless = CanonicalNetworkRuleEngine(rawPatterns: [
            "example.com",
            "@@/safe\\.example\\.com:8443/health/"
        ])
        #expect(schemeless.evaluateHostForTunnel(host: "safe.example.com") == .allow)
        #expect(schemeless.evaluateHostForTunnel(host: "tracker.example.com") == .block(.defaultBlock))

        // Broad canary-matching regex fails open (hostless) so tunnel isn't falsely blocked
        let canary = CanonicalNetworkRuleEngine(rawPatterns: [
            "example.com",
            "@@/^https?://.*/allow/"
        ])
        #expect(canary.evaluateHostForTunnel(host: "any.example.com") == .pass)
    }

    @Test
    func unifiedRulesMITMDirectivesAttributionDryRunAndRewritePlistRoundTrip() throws {
        let rules = [
            "DOMAIN,blocked.example.com,REJECT",
            "DOMAIN-SUFFIX,pinning.example.com,NO-MITM",
            "DOMAIN,custom.example.com,MITM",
            "||safe.blocked.example.com^,ALLOW"
        ]
        let engine = CanonicalNetworkRuleEngine(rawPatterns: rules)

        // MITM / NO-MITM directives never accidentally block traffic
        #expect(
            engine.evaluate(host: "sub.pinning.example.com", urlString: "https://sub.pinning.example.com/a") == .pass
        )
        #expect(engine.evaluate(host: "custom.example.com", urlString: "https://custom.example.com/b") == .pass)

        let blockAttr = engine.evaluateWithAttribution(
            host: "blocked.example.com",
            urlString: "https://blocked.example.com/track"
        )
        #expect(blockAttr.decision == .block(.defaultBlock))
        #expect(blockAttr.matchedRuleIndex == 0)
        #expect(blockAttr.matchedRule == "DOMAIN,blocked.example.com,REJECT")

        // NO-MITM overrides mitmAllHosts = true
        let bypassScope = engine.evaluateMITMScope(
            host: "auth.pinning.example.com",
            mitmAllHosts: true,
            legacyPatterns: []
        )
        #expect(!bypassScope.decrypt)
        #expect(bypassScope.matchedRuleIndex == 1)

        // MITM matches when mitmAllHosts = false
        let decryptScope = engine.evaluateMITMScope(
            host: "custom.example.com",
            mitmAllHosts: false,
            legacyPatterns: []
        )
        #expect(decryptScope.decrypt)
        #expect(decryptScope.matchedRuleIndex == 2)

        // Rule parser directive classification
        let mitmMeta = NetworkRuleParser.classifyRule("DOMAIN,custom.example.com,MITM")
        #expect(mitmMeta.directive == .mitm)
        #expect(!mitmMeta.isAllow)
        let noMitmMeta = NetworkRuleParser.classifyRule("DOMAIN-SUFFIX,pinning.example.com,NO-MITM")
        #expect(noMitmMeta.directive == .noMitm)

        // Dry run combines MITM scope, filtering attribution, and rewrite rules
        let rewrite = NetworkRewriteRule(
            name: "VIP Patch",
            matcher: NetworkRewriteMatcher(urlPattern: "||custom.example.com^", methods: ["POST"]),
            action: .jsonPatchBody(phase: .response, operations: [
                JSONBodyPatchOp(op: .set, path: "data.vip", valueJSON: "true")
            ])
        )
        let dry = engine.dryRun(
            method: "POST",
            urlString: "https://custom.example.com/v1/profile",
            enableNetworkRules: true,
            networkBlockMock200: true,
            mitmAllHosts: false,
            mitmHostPatterns: [],
            rewriteRules: [rewrite]
        )
        #expect(dry.mitmDecrypt)
        #expect(dry.decision == "pass")
        #expect(dry.matchedRewriteRuleIDs == [rewrite.id])

        // AppSettingsData plist round-trip preserves all NetworkRewriteAction variants
        var settings = AppSettingsData()
        settings.networkRewriteRules = [
            rewrite,
            NetworkRewriteRule(
                name: "Mock 201",
                matcher: NetworkRewriteMatcher(urlPattern: "||mock.example.com^", methods: ["GET"]),
                action: .mockResponse(
                    statusCode: 201,
                    headers: ["X-Mock": "yes"],
                    body: "{\"ok\":true}",
                    bodyIsBase64: false,
                    delayMs: 10
                )
            ),
            NetworkRewriteRule(
                name: "Redirect",
                matcher: NetworkRewriteMatcher(urlPattern: "old.example.com"),
                action: .redirect(targetURL: "https://new.example.com/v2", statusCode: 302)
            ),
            NetworkRewriteRule(
                name: "Header + Fault",
                matcher: NetworkRewriteMatcher(urlPattern: "fault.example.com"),
                action: .fault(kind: .httpStatus(503))
            )
        ]
        let plistData = try PropertyListEncoder().encode(settings)
        let decoded = try PropertyListDecoder().decode(AppSettingsData.self, from: plistData)
        #expect(decoded.networkRewriteRules == settings.networkRewriteRules)
    }

    @Test
    func gitHubReleaseUpdateParserAndComparator() throws {
        #expect(MacOverVersionComparator.normalizeVersion(" v1.0.13-beta.1 ") == "1.0.13")
        #expect(MacOverVersionComparator.isNewer("v1.0.13", than: "1.0.12"))
        #expect(MacOverVersionComparator.isNewer("1.1.0", than: "1.0.99"))
        #expect(!MacOverVersionComparator.isNewer("v1.0.12", than: "1.0.12"))
        #expect(!MacOverVersionComparator.isNewer("1.0.11", than: "1.0.12"))
        #expect(!MacOverVersionComparator.isNewer("invalid", than: "1.0.12"))

        let bodyText = [
            "## MacOver v1.0.13",
            "",
            "English summary.",
            "",
            "### Installation & Verification",
            "DMG instructions",
            "---",
            "## 简体中文",
            "",
            "中文更新摘要。",
            "",
            "### 安装与校验",
            "校验命令",
            "---",
            "## 日本語",
            "",
            "日本語の要約。"
        ].joined(separator: "\\n")
        let dmgURL = "https://github.com/MakeDieOrz/MacOver/releases/download/v1.0.13/MacOver_v1.0.13.dmg"
        let shaURL = dmgURL + ".sha256"
        let json = """
        {
          "tag_name": "v1.0.13",
          "name": "MacOver v1.0.13",
          "draft": false,
          "prerelease": false,
          "html_url": "https://github.com/MakeDieOrz/MacOver/releases/tag/v1.0.13",
          "published_at": "2026-12-01T04:00:44Z",
          "body": "\(bodyText)",
          "assets": [
            {
              "name": "MacOver_v1.0.13.dmg",
              "browser_download_url": "\(dmgURL)"
            },
            {
              "name": "MacOver_v1.0.13.dmg.sha256",
              "browser_download_url": "\(shaURL)"
            }
          ]
        }
        """
        let parsed = try GitHubReleaseUpdateParser.parseLatestRelease(from: Data(json.utf8))
        let release = try #require(parsed)
        #expect(release.tagName == "v1.0.13")
        #expect(release.version == "1.0.13")
        #expect(release.dmgDownloadURL?.lastPathComponent == "MacOver_v1.0.13.dmg")
        #expect(release.publishedAt != nil)

        let zhSummary = GitHubReleaseUpdateParser.localizedNotesSummary(
            from: release.body,
            localeIdentifier: "zh_CN"
        )
        #expect(zhSummary.contains("中文更新摘要"))
        #expect(!zhSummary.contains("校验命令"))

        let enSummary = GitHubReleaseUpdateParser.localizedNotesSummary(
            from: release.body,
            localeIdentifier: "en_US"
        )
        #expect(enSummary.contains("English summary"))
        #expect(!enSummary.contains("DMG instructions"))

        let draftJSON = """
        {
          "tag_name": "v1.0.99",
          "draft": true,
          "prerelease": false,
          "html_url": "https://github.com/MakeDieOrz/MacOver/releases/tag/v1.0.99",
          "assets": []
        }
        """
        #expect(try GitHubReleaseUpdateParser.parseLatestRelease(from: Data(draftJSON.utf8)) == nil)
    }

    @Test
    func prereleaseSemverAndReleaseChannelSelection() throws {
        #expect(MacOverVersionComparator.normalizeFullVersion(" v1.3.0-alpha2+135 ") == "1.3.0-alpha2")
        #expect(MacOverVersionComparator.isPrerelease("1.3.0-alpha1"))
        #expect(!MacOverVersionComparator.isPrerelease("1.3.0"))
        #expect(!MacOverVersionComparator.isPrerelease("1.3.0+135"))

        #expect(MacOverReleaseChannel.defaultChannel(forVersion: "1.3.0-alpha1") == .prerelease)
        #expect(MacOverReleaseChannel.defaultChannel(forVersion: "1.2.3") == .stable)
        #expect(MacOverReleaseChannel.stable.sparkleAllowedChannels.isEmpty)
        #expect(MacOverReleaseChannel.prerelease.sparkleAllowedChannels == ["prerelease"])

        #expect(MacOverVersionComparator.isNewer("1.3.0-alpha1", than: "1.2.3"))
        #expect(MacOverVersionComparator.isNewer("1.3.0-alpha2", than: "1.3.0-alpha1"))
        #expect(MacOverVersionComparator.isNewer("1.3.0-alpha10", than: "1.3.0-alpha2"))
        #expect(MacOverVersionComparator.isNewer("1.3.0-beta.1", than: "1.3.0-alpha10"))
        #expect(MacOverVersionComparator.isNewer("1.3.0-rc1", than: "1.3.0-beta.1"))
        #expect(MacOverVersionComparator.isNewer("1.3.0", than: "1.3.0-alpha1"))
        #expect(!MacOverVersionComparator.isNewer("1.2.3", than: "1.3.0-alpha1"))

        let releasesJSON = """
        [
          {
            "tag_name": "v1.3.0-draft",
            "draft": true,
            "prerelease": true,
            "html_url": "https://github.com/MakeDieOrz/MacOver/releases/tag/v1.3.0-draft",
            "assets": []
          },
          {
            "tag_name": "v1.3.0-alpha2",
            "draft": false,
            "prerelease": true,
            "html_url": "https://github.com/MakeDieOrz/MacOver/releases/tag/v1.3.0-alpha2",
            "published_at": "2026-12-08T12:00:00Z",
            "assets": []
          },
          {
            "tag_name": "v1.2.3",
            "draft": false,
            "prerelease": false,
            "html_url": "https://github.com/MakeDieOrz/MacOver/releases/tag/v1.2.3",
            "published_at": "2026-12-07T12:00:00Z",
            "assets": []
          }
        ]
        """
        let stableList = try GitHubReleaseUpdateParser.parseReleases(
            from: Data(releasesJSON.utf8),
            channel: .stable
        )
        #expect(stableList.map(\.tagName) == ["v1.2.3"])

        let preList = try GitHubReleaseUpdateParser.parseReleases(
            from: Data(releasesJSON.utf8),
            channel: .prerelease
        )
        #expect(preList.map(\.tagName) == ["v1.3.0-alpha2", "v1.2.3"])

        #expect(
            GitHubReleaseUpdateParser.selectBestUpdate(
                from: preList,
                channel: .stable,
                currentVersion: "1.3.0-alpha1"
            ) == nil
        )
        #expect(
            GitHubReleaseUpdateParser.selectBestUpdate(
                from: preList,
                channel: .prerelease,
                currentVersion: "1.3.0-alpha1"
            )?.tagName == "v1.3.0-alpha2"
        )
    }

    @Test
    func gitHubReleaseNotesMarkdownParsingAndInlineRendering() throws {
        // 1. Multi-language extraction ignores `---` inside code fences and trailing whitespace after `---`
        let rawNotes = """
        ## MacOver v1.0.13

        ```bash
        echo "before"
        ---
        echo "after"
        ```

        English notes.

        ### Full Changelog
        https://example.com/compare
        ---\("   ")
        ## 简体中文

        本次带来**虚拟定位模拟（`PTLocationVirtualizer` / `PTWebKitScripts`）：**

        * 支持 **图片、二维码、循环视频** 喂流
          * 扩展命令 `macover_ext` 与 [authoring.md](docs/guides/authoring.md)

        1. 第一项说明
        2. 第二项说明

        > 引用提示 **v1.0.14：**修复若干问题

        ```bash
        xattr -cr /Applications/MacOver.app
        ```

        ### 安装与校验
        shasum -a 256 MacOver.dmg
        ---
        ## 日本語

        日本語セクション
        """

        let zhNotes = GitHubReleaseUpdateParser.localizedNotesSummary(
            from: rawNotes,
            localeIdentifier: "zh-Hans-CN"
        )
        #expect(zhNotes.contains("## 简体中文"))
        #expect(zhNotes.contains("虚拟定位模拟"))
        #expect(!zhNotes.contains("shasum"))
        #expect(!zhNotes.contains("日本語セクション"))

        let hansTWNotes = GitHubReleaseUpdateParser.localizedNotesSummary(
            from: """
            ## English

            Hello

            ---
            ## 简体中文

            简体内容

            ### Install & Checksum Verification
            shasum -a 256 Foo.dmg

            ---
            ## 繁體中文

            繁體內容
            """,
            localeIdentifier: "zh-Hans-TW"
        )
        #expect(hansTWNotes.contains("简体内容"))
        #expect(!hansTWNotes.contains("繁體內容"))
        #expect(!hansTWNotes.contains("shasum"))

        let enNotes = GitHubReleaseUpdateParser.localizedNotesSummary(
            from: rawNotes,
            localeIdentifier: "en_US"
        )
        #expect(enNotes.contains("echo \"after\""))
        #expect(enNotes.contains("English notes."))
        #expect(!enNotes.contains("compare"))

        // 2. Truncation respects complete lines and never leaves unclosed fenced code blocks
        let longBody = (["## 简体中文", "概览说明", "```bash"]
            + Array(repeating: "echo line_of_command_output_0123456789_0123456789", count: 95)
            + ["```"]).joined(separator: "\n")
        let truncated = GitHubReleaseUpdateParser.localizedNotesSummary(
            from: longBody,
            localeIdentifier: "zh_CN"
        )
        #expect(truncated.hasSuffix("\n..."))
        #expect(!truncated.contains("```bash"))

        // 3. Block parsing covers headings, bullets, nested bullets, ordered items, code blocks, quotes, dividers
        let blocksMarkdown = zhNotes + "\n---\n结尾段落"
        let blocks = GitHubReleaseUpdateParser.parseMarkdownBlocks(from: blocksMarkdown)
        #expect(blocks.contains(.heading(level: 2, text: "简体中文")))
        #expect(blocks.contains(.bulletItem(indent: 0, text: "支持 **图片、二维码、循环视频** 喂流")))
        let expectedSubItem = "扩展命令 `macover_ext` 与 [authoring.md](docs/guides/authoring.md)"
        #expect(blocks.contains(.bulletItem(indent: 1, text: expectedSubItem)))
        #expect(blocks.contains(.orderedItem(indent: 0, ordinal: "1", text: "第一项说明")))
        #expect(blocks.contains(.blockquote("引用提示 **v1.0.14：**修复若干问题")))
        #expect(blocks.contains(.codeBlock(language: "bash", code: "xattr -cr /Applications/MacOver.app")))
        #expect(blocks.contains(.divider))
        #expect(blocks.contains(.paragraph("结尾段落")))

        // 4. Inline rendering handles CJK punctuation next to `**`, nested code spans, and underscores
        let cjkCases = [
            "**（测试）**你好",
            "**v1.0.14：**修复若干问题",
            "本次**`PlayTools`**更新",
            "**虚拟定位模拟（`PTLocationVirtualizer` / `PTWebKitScripts`）：**"
        ]
        for sample in cjkCases {
            let attr = GitHubReleaseUpdateParser.renderInlineMarkdown(sample)
            let plain = String(attr.characters)
            #expect(!plain.contains("**"))
            #expect(!plain.contains("`"))
            let hasBold = attr.runs.contains {
                $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true
            }
            #expect(hasBold)
        }

        let codeInsideBold = GitHubReleaseUpdateParser.renderInlineMarkdown("本次**`PlayTools`**更新")
        let playToolsRun = codeInsideBold.runs.first {
            String(codeInsideBold[$0.range].characters) == "PlayTools"
        }
        #expect(playToolsRun?.inlinePresentationIntent?.contains(.stronglyEmphasized) == true)
        #expect(playToolsRun?.inlinePresentationIntent?.contains(.code) == true)

        // Snake-case identifiers stay literal without emphasis
        let snakeAttr = GitHubReleaseUpdateParser.renderInlineMarkdown("扩展 `macover_ext` 与 foo_bar_baz 参数")
        let plainSnake = String(snakeAttr.characters)
        #expect(plainSnake.contains("macover_ext"))
        #expect(plainSnake.contains("foo_bar_baz"))
        #expect(!snakeAttr.runs.contains { $0.inlinePresentationIntent?.contains(.emphasized) == true })

        // 5. Link resolution: relative repo paths, bare autolinks, and unsafe scheme rejection
        let linkSample = "见 [app-extension-authoring.md](docs/guides/app-extension-authoring.md) "
            + "与 https://github.com/MakeDieOrz/MacOver。"
        let linkAttr = GitHubReleaseUpdateParser.renderInlineMarkdown(
            linkSample,
            releaseTag: "v1.0.13"
        )
        let relRun = linkAttr.runs.first {
            String(linkAttr[$0.range].characters) == "app-extension-authoring.md"
        }
        #expect(
            relRun?.link?.absoluteString
                == "https://github.com/MakeDieOrz/MacOver/blob/v1.0.13/docs/guides/app-extension-authoring.md"
        )
        let autoRun = linkAttr.runs.first {
            String(linkAttr[$0.range].characters) == "https://github.com/MakeDieOrz/MacOver"
        }
        #expect(autoRun?.link?.absoluteString == "https://github.com/MakeDieOrz/MacOver")

        let unsafeAttr = GitHubReleaseUpdateParser.renderInlineMarkdown(
            "[bad1](javascript:alert(1)) [bad2](../secret.txt)",
            releaseTag: "v1.0.13"
        )
        #expect(!unsafeAttr.runs.contains { $0.link != nil })

        // 6. Underscore emphasis with inner snake_case & URL underscore, plus nested *italic **bold***
        let underscoreAttr = GitHubReleaseUpdateParser.renderInlineMarkdown("_prefix foo_bar_baz suffix_")
        #expect(String(underscoreAttr.characters) == "prefix foo_bar_baz suffix")
        #expect(underscoreAttr.runs.allSatisfy { $0.inlinePresentationIntent?.contains(.emphasized) == true })

        let underscoreWithLinkAttr = GitHubReleaseUpdateParser.renderInlineMarkdown(
            "_see [doc](https://example.com/a_b) now_"
        )
        #expect(String(underscoreWithLinkAttr.characters) == "see doc now")
        #expect(underscoreWithLinkAttr.runs.allSatisfy { $0.inlinePresentationIntent?.contains(.emphasized) == true })

        let nestedAttr = GitHubReleaseUpdateParser.renderInlineMarkdown("*italic **bold*** and ***both***")
        #expect(String(nestedAttr.characters) == "italic bold and both")
        let nestedBoldRun = nestedAttr.runs.first { String(nestedAttr[$0.range].characters) == "bold" }
        #expect(nestedBoldRun?.inlinePresentationIntent?.contains(.stronglyEmphasized) == true)
        #expect(nestedBoldRun?.inlinePresentationIntent?.contains(.emphasized) == true)
        let nestedBothRun = nestedAttr.runs.first { String(nestedAttr[$0.range].characters) == "both" }
        #expect(nestedBothRun?.inlinePresentationIntent?.contains(.stronglyEmphasized) == true)
        #expect(nestedBothRun?.inlinePresentationIntent?.contains(.emphasized) == true)

        // 7. Relative #fragment/?query links, dotted schemes, CJK-adjacent autolinks, escaped targets, images, headings
        let fragmentAttr = GitHubReleaseUpdateParser.renderInlineMarkdown(
            "[changelog](CHANGELOG.md?raw=1#v1015) [sys](x-apple.systempreferences:com.apple.Security)",
            releaseTag: "v1.0.15"
        )
        let changelogRun = fragmentAttr.runs.first { String(fragmentAttr[$0.range].characters) == "changelog" }
        #expect(
            changelogRun?.link?.absoluteString
                == "https://github.com/MakeDieOrz/MacOver/blob/v1.0.15/CHANGELOG.md?raw=1#v1015"
        )
        let sysRun = fragmentAttr.runs.first { String(fragmentAttr[$0.range].characters) == "sys" }
        #expect(sysRun?.link == nil)

        let cjkAutolink = GitHubReleaseUpdateParser.renderInlineMarkdown(
            "详见https://github.com/MakeDieOrz/MacOver查看详情 和 [https://example.org/a]"
        )
        let urls = cjkAutolink.runs.compactMap(\.link?.absoluteString)
        #expect(urls == ["https://github.com/MakeDieOrz/MacOver", "https://example.org/a"])

        let escapedTarget = GitHubReleaseUpdateParser.renderInlineMarkdown("[esc](https://example.com/a_\\(b\\))")
        #expect(escapedTarget.runs.compactMap(\.link?.absoluteString) == ["https://example.com/a_(b)"])

        let imageAttr = GitHubReleaseUpdateParser.renderInlineMarkdown("![Demo](https://example.com/demo.png)")
        #expect(String(imageAttr.characters) == "Demo")
        #expect(imageAttr.runs.first?.link?.absoluteString == "https://example.com/demo.png")

        let headingBlocks = GitHubReleaseUpdateParser.parseMarkdownBlocks(from: "## Release Notes ##\n## C#")
        #expect(headingBlocks.contains(.heading(level: 2, text: "Release Notes")))
        #expect(headingBlocks.contains(.heading(level: 2, text: "C#")))

        // 8. Truncation enforces maxChars on overly long single line, and unclosed delimiters stay fast (< 0.1s)
        let singleLongLine = String(repeating: "a", count: 5200)
        let singleTruncated = GitHubReleaseUpdateParser.localizedNotesSummary(
            from: singleLongLine,
            localeIdentifier: "en_US"
        )
        #expect(singleTruncated.count <= 4004)
        #expect(singleTruncated.hasSuffix("\n..."))

        let pathological = [
            String(repeating: "*a", count: 2000),
            String(repeating: "_a", count: 2000),
            String(repeating: "`a", count: 2000),
            String(repeating: "[a", count: 2000)
        ]
        let perfStart = Date()
        for input in pathological {
            _ = GitHubReleaseUpdateParser.renderInlineMarkdown(input)
        }
        let perfElapsed = Date().timeIntervalSince(perfStart)
        #expect(perfElapsed < 0.25)
    }

    @Test
    func coordinateConverterAndVirtualSimulationSettings() throws {
        // Out-of-China coordinates pass through unchanged
        let sfWGS = CoordinateConverter.wgs84ToGcj02(latitude: 37.334606, longitude: -122.009102)
        #expect(abs(sfWGS.latitude - 37.334606) < 1e-9)
        #expect(abs(sfWGS.longitude - (-122.009102)) < 1e-9)

        // China coordinates offset measurably in GCJ-02 and invert back accurately
        let bjLat = 39.907500
        let bjLon = 116.391200
        let bjGCJ = CoordinateConverter.wgs84ToGcj02(latitude: bjLat, longitude: bjLon)
        #expect(abs(bjGCJ.latitude - bjLat) > 0.0005)
        #expect(abs(bjGCJ.longitude - bjLon) > 0.003)
        let bjBack = CoordinateConverter.gcj02ToWgs84(latitude: bjGCJ.latitude, longitude: bjGCJ.longitude)
        #expect(abs(bjBack.latitude - bjLat) < 1e-5)
        #expect(abs(bjBack.longitude - bjLon) < 1e-5)

        // AppSettingsData round-trip & live hot-switch (no restart required)
        var base = AppSettingsData()
        var updated = base
        updated.virtualLocationEnabled = true
        updated.virtualLocationLatitude = 31.2397
        updated.virtualLocationLongitude = 121.4998
        updated.virtualLocationCoordSystem = VirtualLocationCoordSystem.gcj02.rawValue
        updated.virtualLocationFavorites = [
            VirtualLocationPreset(name: "Office", latitude: 31.2397, longitude: 121.4998, coordSystem: .gcj02)
        ]
        updated.virtualCameraEnabled = true
        updated.virtualCameraSourceType = VirtualCameraSourceType.qrText.rawValue
        updated.virtualCameraQRText = "https://example.test/pay"
        updated.virtualCameraDetectedQRPayload = "https://example.test/pay"
        updated.virtualCameraFPS = 24
        updated.virtualCameraRotation = 90
        updated.virtualCameraMirror = true
        updated.virtualCameraPosition = VirtualCameraPositionScope.back.rawValue
        #expect(updated.restartRequiredChanges(comparedTo: base).isEmpty)

        let data = try PropertyListEncoder().encode(updated)
        let decoded = try PropertyListDecoder().decode(AppSettingsData.self, from: data)
        #expect(decoded.virtualLocationEnabled == true)
        #expect(decoded.virtualLocationFavorites.first?.name == "Office")
        #expect(decoded.virtualCameraFPS == 24)
        #expect(decoded.virtualCameraMirror == true)
        #expect(decoded.virtualCameraDetectedQRPayload == "https://example.test/pay")

        base.virtualLocationEnabled = false
        #expect(decoded.restartRequiredChanges(comparedTo: base).isEmpty)
    }

    @Test
    func keyCoverVaultRejectsSymlinksOnEncryptAndDecrypt() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("KeyCoverSymlink-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let targetSecret = tmpDir.appendingPathComponent("host-secret.txt")
        try Data("sensitive-host-data".utf8).write(to: targetSecret)

        // Case 1: .db itself is a symlink
        let symDBKey = KeyCoverKey(appBundleID: "com.example.symdb", playChainDirectory: tmpDir)
        try FileManager.default.createSymbolicLink(at: symDBKey.decryptedKeyDB, withDestinationURL: targetSecret)
        var didThrowDB = false
        do {
            try symDBKey.encryptKeyDB(plainTextKey: "passphrase-123")
        } catch {
            didThrowDB = true
        }
        #expect(didThrowDB)

        // Case 2: .db-wal sidecar is a symlink while .db is regular
        let symWalKey = KeyCoverKey(appBundleID: "com.example.symwal", playChainDirectory: tmpDir)
        try Data("plain-db-content".utf8).write(to: symWalKey.decryptedKeyDB)
        let walURL = URL(fileURLWithPath: symWalKey.decryptedKeyDB.path + "-wal")
        try FileManager.default.createSymbolicLink(at: walURL, withDestinationURL: targetSecret)
        var didThrowWal = false
        do {
            try symWalKey.encryptKeyDB(plainTextKey: "passphrase-123")
        } catch {
            didThrowWal = true
        }
        #expect(didThrowWal)

        // Case 3: encrypted .keyCover file is a symlink
        let symEncKey = KeyCoverKey(appBundleID: "com.example.symenc", playChainDirectory: tmpDir)
        try FileManager.default.createSymbolicLink(at: symEncKey.encryptedKeyDB, withDestinationURL: targetSecret)
        var didThrowEnc = false
        do {
            try symEncKey.decryptKeyDB(plainTextKey: "passphrase-123")
        } catch {
            didThrowEnc = true
        }
        #expect(didThrowEnc)
    }

    @Test
    func shellEscapingAndLLDBCommandSanitization() throws {
        // Backwards compatibility for space escaping in ConfigInputPane / PlayTools
        #expect("hello world".esc == "hello\\ world")

        // Issue #15: control characters are neutralized
        let dirty = "bad\n;id\r\t\u{0007}\u{007F}end"
        let sanitized = dirty.esc
        #expect(!sanitized.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F })

        // POSIX single-quote wrapper safely quotes embedded quotes & metacharacters
        let trickyURL = URL(fileURLWithPath: "/Applications/Test'App\";$(touch /tmp/pwn).app")
        let cmd = try Shell.buildLLDBTerminalCommand(for: trickyURL)
        #expect(cmd.hasPrefix("/usr/bin/lldb -o run '"))
        #expect(cmd.contains("'\\''"))
        #expect(cmd.hasSuffix("' -o exit"))

        let script = try Shell.buildLLDBAppleScript(for: trickyURL)
        #expect(script.contains("tell app \"Terminal\""))
        #expect(script.contains("\\\""))

        // Control characters in URL path are rejected synchronously
        let newlineURL = URL(fileURLWithPath: "/Applications/Evil\ntouch.app")
        var didReject = false
        do {
            _ = try Shell.buildLLDBTerminalCommand(for: newlineURL)
        } catch {
            didReject = true
        }
        #expect(didReject)

        var lldbRejected = false
        do {
            try Shell.lldb(newlineURL, withTerminalWindow: false)
        } catch {
            lldbRejected = true
        }
        #expect(lldbRejected)

        // #43: Shell.buildLLDBTerminalCommand preserves sanitized non-secret env vars and strips secret tokens
        let envCmd = try Shell.buildLLDBTerminalCommand(
            for: URL(fileURLWithPath: "/Applications/Sample.app"),
            environment: [
                "MACOVER_AUTOMATION_PORT": "19000",
                "MACOVER_AUTOMATION_TOKEN": "tok-123",
                "BAD-KEY": "skip",
                "BAD_VAL": "a\nb"
            ]
        )
        #expect(envCmd.contains("MACOVER_AUTOMATION_PORT='19000'"))
        #expect(!envCmd.contains("MACOVER_AUTOMATION_TOKEN"))
        #expect(!envCmd.contains("BAD-KEY"))
        #expect(!envCmd.contains("BAD_VAL"))
    }

    @Test
    func secureContainerFSBlocksMultiHopAndRootSymlinks() throws {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory
            .appendingPathComponent("SecureContainerFS-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpDir) }

        let outsideDir = tmpDir.appendingPathComponent("outside", isDirectory: true)
        try fm.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        let outsideSentinel = outsideDir.appendingPathComponent("keep.txt")
        try Data("do-not-delete".utf8).write(to: outsideSentinel)

        // Multi-hop symlink inside container Data/Documents -> ../hop -> outsideDir
        let containerURL = tmpDir.appendingPathComponent("com.example.container", isDirectory: true)
        let dataURL = containerURL.appendingPathComponent("Data", isDirectory: true)
        let docsURL = dataURL.appendingPathComponent("Documents", isDirectory: true)
        let prefsURL = dataURL.appendingPathComponent("Library/Preferences", isDirectory: true)
        try fm.createDirectory(at: docsURL, withIntermediateDirectories: true)
        try fm.createDirectory(at: prefsURL, withIntermediateDirectories: true)

        let hopURL = dataURL.appendingPathComponent("hop")
        try fm.createSymbolicLink(at: hopURL, withDestinationURL: outsideDir)
        let multiHopEscape = docsURL.appendingPathComponent("escape")
        try fm.createSymbolicLink(at: multiHopEscape, withDestinationURL: hopURL)

        let realInsideFile = docsURL.appendingPathComponent("save.dat")
        try Data("game-save".utf8).write(to: realInsideFile)

        // Symlinked Preferences directory must be rejected by unlinkRelativeFile
        let symPrefsContainer = tmpDir.appendingPathComponent("com.example.symprefs", isDirectory: true)
        let symPrefsLib = symPrefsContainer.appendingPathComponent("Data/Library", isDirectory: true)
        try fm.createDirectory(at: symPrefsLib, withIntermediateDirectories: true)
        try fm.createSymbolicLink(
            at: symPrefsLib.appendingPathComponent("Preferences"),
            withDestinationURL: outsideDir
        )

        #expect(throws: Error.self) {
            try SecureContainerFS.unlinkRelativeFile(
                under: symPrefsContainer,
                relativeDirectories: ["Data", "Library", "Preferences"],
                fileName: "keep.txt"
            )
        }
        #expect(fm.fileExists(atPath: outsideSentinel.path))

        // Clear container must delete realInsideFile without touching outsideSentinel
        try SecureContainerFS.clearAppContainer(at: containerURL)
        #expect(!fm.fileExists(atPath: realInsideFile.path))
        #expect(fm.fileExists(atPath: outsideSentinel.path))
        #expect(fm.fileExists(atPath: docsURL.path))

        // Root container symlink must never be traversed
        let rootSymlink = tmpDir.appendingPathComponent("com.example.rootlink")
        try fm.createSymbolicLink(at: rootSymlink, withDestinationURL: outsideDir)
        try SecureContainerFS.clearAppContainer(at: rootSymlink)
        #expect(fm.fileExists(atPath: outsideSentinel.path))
    }

    @Test
    func keyCoverVaultRejectsOutOfRangeIterationsAndDecryptsLegacySaltedInProcess() throws {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory
            .appendingPathComponent("KeyCoverHardening-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpDir) }

        let store = KeyCoverVaultStore(storeDirectory: tmpDir)
        let validRecord = try #require(store.makePasswordVerifierRecord(password: "correct-horse", iterations: 1_000))
        #expect(store.verify(password: "correct-horse", against: validRecord))

        var zeroIter = validRecord
        zeroIter.iterations = 0
        #expect(!store.verify(password: "correct-horse", against: zeroIter))

        var negativeIter = validRecord
        negativeIter.iterations = -5
        #expect(!store.verify(password: "correct-horse", against: negativeIter))

        var hugeIter = validRecord
        hugeIter.iterations = 50_000_000
        #expect(!store.verify(password: "correct-horse", against: hugeIter))

        #expect(KeyCoverVaultStore.derivePBKDF2(
            password: "pw",
            salt: Data(repeating: 1, count: 16),
            iterations: -1,
            byteCount: 32
        ) == nil)
        #expect(KeyCoverVaultStore.derivePBKDF2(
            password: "pw",
            salt: Data(repeating: 1, count: 16),
            iterations: Int(UInt32.max) + 10,
            byteCount: 32
        ) == nil)

        // Legacy LibreSSL AES-256-CBC Salted__ format with embedded newline in password
        let plainDB = tmpDir.appendingPathComponent("legacy.db")
        let encURL = tmpDir.appendingPathComponent("com.example.legacy.keyCover")
        let sqliteHeader = Data("SQLite format 3\0".utf8) + Data(repeating: 0x2A, count: 64)
        try sqliteHeader.write(to: plainDB)

        let legacyPass = "pass\nwith-newline"
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        proc.arguments = ["enc", "-aes-256-cbc", "-A", "-in", plainDB.path, "-out", encURL.path, "-pass", "env:KC_PW"]
        var env = ProcessInfo.processInfo.environment
        env["KC_PW"] = legacyPass
        proc.environment = env
        try proc.run()
        proc.waitUntilExit()
        #expect(proc.terminationStatus == 0)

        let kcKey = KeyCoverKey(appBundleID: "com.example.legacy", playChainDirectory: tmpDir)
        #expect(kcKey.canDecrypt(plainTextKey: legacyPass))
        try kcKey.decryptKeyDB(plainTextKey: legacyPass)
        #expect(try Data(contentsOf: kcKey.decryptedKeyDB) == sqliteHeader)
    }

    @Test
    func appSettingsDataPersistsLLDBFlags() throws {
        var settings = AppSettingsData()
        settings.bundleIdentifier = "com.example.lldb"
        settings.openWithLLDB = true
        settings.openLLDBWithTerminal = false

        let data = try PropertyListEncoder().encode(settings)
        let decoded = try PropertyListDecoder().decode(AppSettingsData.self, from: data)
        #expect(decoded.openWithLLDB == true)
        #expect(decoded.openLLDBWithTerminal == false)
        #expect(decoded.allowNetworkServerEntitlement == true)
        #expect(decoded.allowDeviceMediaEntitlements == true)
        #expect(decoded.allowPersonalInfoEntitlements == true)
        #expect(decoded.allowHostUserFolders == false)

        // Legacy plist keys such as allowPlaySignTCCBypass decode cleanly without error.
        let legacyPlist: [String: Any] = [
            "bundleIdentifier": "com.example.legacykeys",
            "allowPlaySignTCCBypass": true
        ]
        let legacyData = try PropertyListSerialization.data(fromPropertyList: legacyPlist, format: .xml, options: 0)
        let decodedLegacy = try PropertyListDecoder().decode(AppSettingsData.self, from: legacyData)
        #expect(decodedLegacy.bundleIdentifier == "com.example.legacykeys")

        var changed = decoded
        changed.allowNetworkServerEntitlement = false
        #expect(changed.restartRequiredChanges(comparedTo: decoded).contains(.sandboxPermissions))
    }

    @Test
    func keyCoverVaultCheckpointsUnclosedWALAndPreservesSplitBrainAndBase64Legacy() throws {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory
            .appendingPathComponent("KeyCoverWAL-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpDir) }

        let key = "wal-regression-key"
        let kcKey = KeyCoverKey(appBundleID: "com.example.wal", playChainDirectory: tmpDir)

        // 1. Simulate app process exiting without sqlite3_close so tables+rows exist ONLY in .db-wal.
        let writerProc = Process()
        writerProc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        writerProc.arguments = [
            "-c",
            """
            import os, sqlite3, sys
            c = sqlite3.connect(sys.argv[1], isolation_level=None)
            c.execute("PRAGMA journal_mode=WAL;")
            c.execute("CREATE TABLE genp (acct TEXT PRIMARY KEY, val TEXT);")
            c.execute("INSERT INTO genp VALUES ('session', 'secret_token_v16');")
            os._exit(0)
            """,
            kcKey.decryptedKeyDB.path
        ]
        try writerProc.run()
        writerProc.waitUntilExit()
        #expect(writerProc.terminationStatus == 0)

        let mainBytesBefore = try Data(contentsOf: kcKey.decryptedKeyDB)
        #expect(mainBytesBefore.count == 4096)
        #expect(fm.fileExists(atPath: kcKey.decryptedKeyDB.path + "-wal"))

        try kcKey.encryptKeyDB(plainTextKey: key)
        #expect(kcKey.chainEncryptionStatus)
        #expect(!fm.fileExists(atPath: kcKey.decryptedKeyDB.path))

        try kcKey.decryptKeyDB(plainTextKey: key)
        #expect(!kcKey.chainEncryptionStatus)

        var db: OpaquePointer?
        #expect(sqlite3_open_v2(kcKey.decryptedKeyDB.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
        defer { if let db { sqlite3_close(db) } }
        var stmt: OpaquePointer?
        #expect(sqlite3_prepare_v2(db, "SELECT val FROM genp WHERE acct='session';", -1, &stmt, nil) == SQLITE_OK)
        defer { if let stmt { sqlite3_finalize(stmt) } }
        #expect(sqlite3_step(stmt) == SQLITE_ROW)
        let recovered = try #require(sqlite3_column_text(stmt, 0)).withMemoryRebound(
            to: CChar.self,
            capacity: 1
        ) { String(cString: $0) }
        #expect(recovered == "secret_token_v16")

        // 2. Split-brain protection: empty .keyCover must NOT overwrite a populated live .db + .db-wal.
        let splitKey = KeyCoverKey(appBundleID: "com.example.split", playChainDirectory: tmpDir)
        let emptySQLiteProc = Process()
        emptySQLiteProc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        emptySQLiteProc.arguments = [
            "-c",
            """
            import sqlite3, sys
            c = sqlite3.connect(sys.argv[1])
            c.execute('PRAGMA page_size=4096')
            c.execute('VACUUM')
            c.close()
            """,
            splitKey.decryptedKeyDB.path
        ]
        try emptySQLiteProc.run()
        emptySQLiteProc.waitUntilExit()
        #expect(emptySQLiteProc.terminationStatus == 0)
        try splitKey.encryptKeyDB(plainTextKey: key)

        let liveProc = Process()
        liveProc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        liveProc.arguments = [
            "-c",
            """
            import os, sqlite3, sys
            c = sqlite3.connect(sys.argv[1], isolation_level=None)
            c.execute("PRAGMA journal_mode=WAL;")
            c.execute("CREATE TABLE genp (acct TEXT PRIMARY KEY);")
            c.execute("INSERT INTO genp VALUES ('kept_account');")
            os._exit(0)
            """,
            splitKey.decryptedKeyDB.path
        ]
        try liveProc.run()
        liveProc.waitUntilExit()
        #expect(liveProc.terminationStatus == 0)

        try splitKey.decryptKeyDB(plainTextKey: key)
        #expect(!splitKey.chainEncryptionStatus)
        var splitDB: OpaquePointer?
        #expect(sqlite3_open_v2(splitKey.decryptedKeyDB.path, &splitDB, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
        defer { if let splitDB { sqlite3_close(splitDB) } }
        var splitStmt: OpaquePointer?
        #expect(sqlite3_prepare_v2(splitDB, "SELECT count(*) FROM genp;", -1, &splitStmt, nil) == SQLITE_OK)
        defer { if let splitStmt { sqlite3_finalize(splitStmt) } }
        #expect(sqlite3_step(splitStmt) == SQLITE_ROW)
        #expect(sqlite3_column_int64(splitStmt, 0) == 1)

        // 3. Legacy Base64-encoded OpenSSL (-a -A) ciphertext decryption
        let b64Key = KeyCoverKey(appBundleID: "com.example.legacyb64", playChainDirectory: tmpDir)
        let plainB64DB = tmpDir.appendingPathComponent("legacy_b64_src.db")
        let sqliteHeader = Data("SQLite format 3\0".utf8) + Data(repeating: 0x5A, count: 64)
        try sqliteHeader.write(to: plainB64DB)
        let b64Proc = Process()
        b64Proc.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        b64Proc.arguments = [
            "enc", "-aes-256-cbc", "-a", "-A",
            "-in", plainB64DB.path, "-out", b64Key.encryptedKeyDB.path, "-pass", "pass:legacy-b64-pw"
        ]
        try b64Proc.run()
        b64Proc.waitUntilExit()
        #expect(b64Proc.terminationStatus == 0)
        #expect(b64Key.canDecrypt(plainTextKey: "legacy-b64-pw"))
        try b64Key.decryptKeyDB(plainTextKey: "legacy-b64-pw")
        #expect(try Data(contentsOf: b64Key.decryptedKeyDB) == sqliteHeader)
    }

    @Test
    func homebrewEnvironmentDetectorRecognizesAllThreeStatesAndPaths() throws {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory
            .appendingPathComponent("HomebrewDetector-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpDir) }

        let prefixDir = tmpDir.appendingPathComponent("opt/homebrew", isDirectory: true)
        let binDir = prefixDir.appendingPathComponent("bin", isDirectory: true)
        let appsDir = tmpDir.appendingPathComponent("Applications", isDirectory: true)
        try fm.createDirectory(at: binDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: appsDir, withIntermediateDirectories: true)

        let fakeBrew = binDir.appendingPathComponent("brew")

        // State 3: no executable brew
        let unavailable = HomebrewEnvironmentDetector.detect(
            fileManager: fm,
            candidateBrewPaths: [fakeBrew.path],
            applicationsDirectory: appsDir.path,
            currentBundlePath: "\(tmpDir.path)/Downloads/MacOver.app"
        )
        #expect(unavailable.status == .brewUnavailable)
        #expect(!unavailable.isHomebrewAvailable)
        #expect(!unavailable.canPerformInAppHomebrewUpdate)
        #expect(unavailable.isRunningOutsideApplications)

        // Create executable fake brew
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: fakeBrew)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeBrew.path)

        // State 2: brew exists, empty/dot-only Caskroom -> brewAvailableNotManaged
        let caskroomDir = prefixDir.appendingPathComponent("Caskroom/macover", isDirectory: true)
        try fm.createDirectory(at: caskroomDir, withIntermediateDirectories: true)
        try Data().write(to: caskroomDir.appendingPathComponent(".DS_Store"))

        let notManaged = HomebrewEnvironmentDetector.detect(
            fileManager: fm,
            candidateBrewPaths: [fakeBrew.path],
            applicationsDirectory: appsDir.path,
            currentBundlePath: appsDir.appendingPathComponent("MacOver.app").path
        )
        #expect(notManaged.status == .brewAvailableNotManaged(brewPath: fakeBrew.path, prefixPath: prefixDir.path))
        #expect(notManaged.isHomebrewAvailable)
        #expect(!notManaged.isManagedByHomebrew)
        #expect(notManaged.isApplicationsWritable)
        #expect(!notManaged.isRunningOutsideApplications)
        #expect(notManaged.canPerformInAppHomebrewUpdate)

        // State 1: visible version directory without .metadata is still unmanaged
        try fm.createDirectory(
            at: caskroomDir.appendingPathComponent("1.2.0", isDirectory: true),
            withIntermediateDirectories: true
        )
        let orphanCaskroom = HomebrewEnvironmentDetector.detect(
            fileManager: fm,
            candidateBrewPaths: [fakeBrew.path],
            applicationsDirectory: appsDir.path,
            currentBundlePath: appsDir.appendingPathComponent("MacOver.app").path
        )
        #expect(orphanCaskroom.status == .brewAvailableNotManaged(brewPath: fakeBrew.path, prefixPath: prefixDir.path))
        #expect(!orphanCaskroom.isManagedByHomebrew)

        // With .metadata present -> managedByHomebrew
        try fm.createDirectory(
            at: caskroomDir.appendingPathComponent(".metadata/1.2.0", isDirectory: true),
            withIntermediateDirectories: true
        )
        let managed = HomebrewEnvironmentDetector.detect(
            fileManager: fm,
            candidateBrewPaths: [fakeBrew.path],
            applicationsDirectory: appsDir.path,
            currentBundlePath: appsDir.appendingPathComponent("MacOver.app").path
        )
        #expect(managed.status == .managedByHomebrew(brewPath: fakeBrew.path, prefixPath: prefixDir.path))
        #expect(managed.isManagedByHomebrew)

        // Exact /Applications/MacOver.app check: sibling/nested paths inside /Applications count as outside
        let siblingBundle = HomebrewEnvironmentDetector.detect(
            fileManager: fm,
            candidateBrewPaths: [fakeBrew.path],
            applicationsDirectory: appsDir.path,
            currentBundlePath: appsDir.appendingPathComponent("MacOver Backup.app").path
        )
        #expect(siblingBundle.isRunningOutsideApplications)
    }

    @Test
    func homebrewProcessEnvironmentInjectsNoAskAndSystemProxies() {
        let settings: [String: Any] = [
            "HTTPEnable": 1,
            "HTTPProxy": "127.0.0.1",
            "HTTPPort": 7890,
            "HTTPSEnable": 1,
            "HTTPSProxy": "127.0.0.1",
            "HTTPSPort": 7890,
            "SOCKSEnable": 1,
            "SOCKSProxy": "127.0.0.1",
            "SOCKSPort": 7891,
            "ExceptionsList": ["localhost", "127.0.0.1", "bad\nline"]
        ]

        let built = HomebrewProcessEnvironment.build(
            brewPrefix: "/opt/homebrew",
            baseEnvironment: [
                "PATH": "/custom/bin",
                "HTTPS_PROXY": "http://preset.local:9999"
            ],
            systemProxySettings: settings
        )

        #expect(built["HOMEBREW_NO_ASK"] == "1")
        #expect(built["HOMEBREW_NO_AUTO_UPDATE"] == "1")
        #expect(built["HOMEBREW_NO_COLOR"] == "1")
        #expect(built["HOMEBREW_NO_ENV_HINTS"] == "1")
        #expect(built["HOMEBREW_NO_ANALYTICS"] == "1")
        #expect(built["HTTP_PROXY"] == "http://127.0.0.1:7890")
        #expect(built["HTTPS_PROXY"] == "http://preset.local:9999")
        #expect(built["ALL_PROXY"] == "socks5://127.0.0.1:7891")
        #expect(built["NO_PROXY"] == "localhost,127.0.0.1")
        #expect(built["PATH"]?.hasPrefix("/opt/homebrew/bin:") == true)
        #expect(built["PATH"]?.contains("/custom/bin") == true)
    }

    @Test
    func homebrewCaskParserAndApplyScriptFollowSafetyContract() {
        let ruby = """
        cask "macover" do
          version "1.2.1"
          sha256 "abcd"
        end
        """
        #expect(HomebrewCaskParser.parseVersion(from: ruby) == "1.2.1")
        #expect(HomebrewCaskParser.parseVersion(from: "cask \"macover\" do\nend") == nil)

        let script = HomebrewUpdateScriptBuilder.buildApplyScript()
        #expect(script.hasPrefix("#!/bin/sh\n"))
        #expect(!script.contains("--no-quarantine"))
        #expect(script.contains("\"$BREW_BIN\" upgrade --cask MakeDieOrz/tap/macover"))
        #expect(script.contains("\"$BREW_BIN\" install --cask --force MakeDieOrz/tap/macover"))
        #expect(script.contains("kill -0 \"$OLD_PID\""))
        #expect(script.contains("write_failure_marker"))
        #expect(script.contains("relaunch_app"))
        #expect(script.contains("OPEN_OUTPUT=\"$(/usr/bin/open -a \"/Applications/MacOver.app\" 2>&1)\""))
        #expect(script.contains("STATUS=\"$OPEN_STATUS\""))

        // Classic /usr/local/Homebrew repository path detection
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory
            .appendingPathComponent("HomebrewTapPath-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmpDir) }
        let usrLocalPrefix = tmpDir.appendingPathComponent("usr/local", isDirectory: true)
        let nestedRepoRoot = usrLocalPrefix.appendingPathComponent("Homebrew", isDirectory: true)
        try? fm.createDirectory(at: nestedRepoRoot, withIntermediateDirectories: true)
        let resolvedUsrLocalTap = HomebrewCaskParser.tapRepositoryURL(
            brewPrefix: usrLocalPrefix.path,
            fileManager: fm
        )
        #expect(resolvedUsrLocalTap.path == nestedRepoRoot
            .appendingPathComponent("Library/Taps/makedieorz/homebrew-tap")
            .path)
    }

    @Test
    func liveHomebrewExecutorThrowsCancellationErrorWithoutHanging() async throws {
        let executor = LiveHomebrewProcessExecutor()
        let task = Task {
            try await executor.run(
                executablePath: "/bin/sh",
                arguments: ["-c", "sleep 30"],
                environment: [:],
                onOutputLine: { _ in }
            )
        }
        try await Task.sleep(for: .milliseconds(150))
        task.cancel()
        var didThrowCancel = false
        do {
            _ = try await task.value
        } catch is CancellationError {
            didThrowCancel = true
        }
        #expect(didThrowCancel)
    }

    @Test
    func homebrewUpdateRunnerPrepareTrustAndFailureStore() async throws {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory
            .appendingPathComponent("HomebrewRunner-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpDir) }

        let prefixDir = tmpDir.appendingPathComponent("opt/homebrew", isDirectory: true)
        let brewPath = prefixDir.appendingPathComponent("bin/brew").path
        let snapshot = HomebrewEnvironmentSnapshot(
            status: .brewAvailableNotManaged(brewPath: brewPath, prefixPath: prefixDir.path),
            isApplicationsWritable: true,
            isRunningOutsideApplications: false
        )

        let tapDir = HomebrewCaskParser.tapRepositoryURL(brewPrefix: prefixDir.path)
        let caskURL = HomebrewCaskParser.tapCaskFileURL(brewPrefix: prefixDir.path)

        // 1. Fresh tap triggers UntrustedTapError when brew fetch says untrusted tap
        let untrustedExec = MockHomebrewProcessExecutor { _, args in
            if args == ["tap", "MakeDieOrz/tap"] {
                try? FileManager.default.createDirectory(
                    at: caskURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try? "version \"1.2.1\"\n".write(to: caskURL, atomically: true, encoding: .utf8)
                return HomebrewCommandResult(exitCode: 0, output: "Tapped 1 cask.")
            }
            if args.first == "fetch" {
                return HomebrewCommandResult(
                    exitCode: 1,
                    output: "Error: Refusing to load cask makedieorz/tap/macover from untrusted tap makedieorz/tap."
                )
            }
            return HomebrewCommandResult(exitCode: 0, output: "")
        }

        var caughtTrustError: HomebrewUpdateError?
        do {
            _ = try await HomebrewUpdateRunner.prepareUpdate(
                snapshot: snapshot,
                targetVersion: "1.2.1",
                executor: untrustedExec,
                fileManager: fm,
                onStageChange: { _ in },
                onLogLine: { _ in }
            )
        } catch let err as HomebrewUpdateError {
            caughtTrustError = err
        }
        #expect(caughtTrustError == .tapTrustRequired(caskName: "MakeDieOrz/tap/macover"))

        // 2. Explicit trustCask runs `brew trust --cask MakeDieOrz/tap/macover`
        let trustExec = MockHomebrewProcessExecutor { _, _ in
            HomebrewCommandResult(exitCode: 0, output: "Trusted cask: makedieorz/tap/macover")
        }
        try await HomebrewUpdateRunner.trustCask(
            snapshot: snapshot,
            executor: trustExec,
            onStageChange: { _ in },
            onLogLine: { _ in }
        )
        #expect(trustExec.invocations.withLock { $0.first?.arguments } == [
            "trust", "--cask", "MakeDieOrz/tap/macover"
        ])

        // 3. Existing tap git pull failure falls back to brew update and prepares .install for unmanaged user
        #expect(fm.fileExists(atPath: tapDir.path))
        let readyExec = MockHomebrewProcessExecutor { exe, _ in
            if exe == "/usr/bin/git" {
                return HomebrewCommandResult(exitCode: 1, output: "not possible to fast-forward")
            }
            return HomebrewCommandResult(exitCode: 0, output: "ok")
        }
        let prepared = try await HomebrewUpdateRunner.prepareUpdate(
            snapshot: snapshot,
            targetVersion: "1.2.1",
            executor: readyExec,
            fileManager: fm,
            onStageChange: { _ in },
            onLogLine: { _ in }
        )
        #expect(prepared.mode == .install)
        let ranArgs = readyExec.invocations.withLock { $0.map(\.arguments) }
        #expect(ranArgs.contains { $0 == ["update"] })
        #expect(ranArgs.contains { $0 == ["fetch", "--cask", "--retry", "MakeDieOrz/tap/macover"] })

        // 4. Tap version lagging check
        try "version \"1.2.0\"\n".write(to: caskURL, atomically: true, encoding: .utf8)
        let passPullExec = MockHomebrewProcessExecutor { _, _ in
            HomebrewCommandResult(exitCode: 0, output: "Already up to date.")
        }
        var caughtLagError: HomebrewUpdateError?
        do {
            _ = try await HomebrewUpdateRunner.prepareUpdate(
                snapshot: snapshot,
                targetVersion: "1.2.1",
                executor: passPullExec,
                fileManager: fm,
                onStageChange: { _ in },
                onLogLine: { _ in }
            )
        } catch let err as HomebrewUpdateError {
            caughtLagError = err
        }
        #expect(caughtLagError == .tapVersionLagging(expected: "1.2.1", found: "1.2.0"))

        // 5. Binary path conflict pre-check (<prefix>/bin/macover)
        let prefixBinDir = prefixDir.appendingPathComponent("bin", isDirectory: true)
        try fm.createDirectory(at: prefixBinDir, withIntermediateDirectories: true)
        let conflictBinURL = prefixBinDir.appendingPathComponent("macover")
        try Data("#!/bin/sh\necho conflict\n".utf8).write(to: conflictBinURL)
        var caughtConflictPath: String?
        do {
            _ = try await HomebrewUpdateRunner.prepareUpdate(
                snapshot: snapshot,
                targetVersion: "1.2.0",
                executor: passPullExec,
                fileManager: fm,
                onStageChange: { _ in },
                onLogLine: { _ in }
            )
        } catch let HomebrewUpdateError.binaryPathConflict(path) {
            caughtConflictPath = path
        }
        #expect(caughtConflictPath == conflictBinURL.path)
        try fm.removeItem(at: conflictBinURL)

        // 6. Real /bin/sh helper script failure escaping + HomebrewUpdateFailureStore round-trip
        let scriptURL = tmpDir.appendingPathComponent("apply-update.sh")
        let fakeBrewURL = tmpDir.appendingPathComponent("fake-brew.sh")
        let logURL = tmpDir.appendingPathComponent("logs/homebrew-update.log")
        let markerURL = tmpDir.appendingPathComponent("last-failure.json")
        let dummyFallback = tmpDir.appendingPathComponent("DummyFallbackNotAnApp", isDirectory: true)
        try fm.createDirectory(at: dummyFallback, withIntermediateDirectories: true)

        let fakeBrewScript = #"""
        #!/bin/sh
        printf 'line1 "quoted" \001control\\path\n'
        printf 'line2 error detail\n' >&2
        exit 42
        """#
        try fakeBrewScript.write(to: fakeBrewURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeBrewURL.path)

        try HomebrewUpdateScriptBuilder.buildApplyScript().write(to: scriptURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = [
            scriptURL.path,
            "999999",
            fakeBrewURL.path,
            "upgrade",
            dummyFallback.path,
            logURL.path,
            markerURL.path,
            "1.2.1"
        ]
        try proc.run()
        proc.waitUntilExit()
        #expect(proc.terminationStatus == 42)
        #expect(!fm.fileExists(atPath: scriptURL.path))

        let consumed = HomebrewUpdateFailureStore.consumeLastFailure(at: markerURL, fileManager: fm)
        #expect(consumed?.targetVersion == "1.2.1")
        #expect(consumed?.exitCode == 42)
        #expect(consumed?.logPath == logURL.path)
        #expect(consumed?.tail.contains("\"quoted\"") == true)
        #expect(consumed?.tail.contains("\\path") == true)
        #expect(consumed?.tail.contains("line2 error detail") == true)
        #expect(!fm.fileExists(atPath: markerURL.path))
    }

    @Test
    func wave4SecureFileWriterPermissionsAndFIFORejection() throws {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory
            .appendingPathComponent("Wave4VaultFIFO-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpDir) }

        let looseDir = tmpDir.appendingPathComponent("loose-dir", isDirectory: true)
        try fm.createDirectory(
            at: looseDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o755]
        )
        let secretURL = looseDir.appendingPathComponent("secret.bin")
        try SecureFileWriter.writeSecretFileAtomically(Data("secret".utf8), to: secretURL)

        let attrs = try fm.attributesOfItem(atPath: looseDir.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(perms == 0o700)

        let chainDir = tmpDir.appendingPathComponent("playchain", isDirectory: true)
        try fm.createDirectory(at: chainDir, withIntermediateDirectories: true)
        let chain = KeyCoverKey(appBundleID: "com.example.fifo", playChainDirectory: chainDir)
        #expect(Darwin.mkfifo(chain.decryptedKeyDB.path, 0o600) == 0)

        var threwOnFIFO = false
        do {
            try chain.encryptKeyDB(plainTextKey: "pass-123")
        } catch {
            threwOnFIFO = true
        }
        #expect(threwOnFIFO)
    }

    @Test
    func localCodeSigningIdentityParsingAndAuthorities() {
        let validSHA = "0123456789ABCDEF0123456789ABCDEF01234567"
        let legacySHA = "FEDCBA9876543210FEDCBA9876543210FEDCBA98"
        let sampleFind = """
          1) AAAABBBBCCCCDDDDEEEEFFFF0000111122223333 "MakeDieOrz Local Signer" (CSSMERR_TP_NOT_TRUSTED)
          2) \(validSHA.lowercased()) "MakeDieOrz Local Signer"
             1 valid identities found
        """
        #expect(LocalCodeSigningManager.parseIdentitySHA1(fromFindIdentityOutput: sampleFind) == validSHA)
        #expect(LocalCodeSigningManager.parseIdentitySHA1(fromFindIdentityOutput: "0 valid identities found") == nil)

        final class LegacyFindExecutor: LocalSigningCommandExecuting, @unchecked Sendable {
            let legacySHA: String
            init(legacySHA: String) { self.legacySHA = legacySHA }
            func run(executablePath: String, arguments: [String]) throws -> LocalSigningCommandResult {
                LocalSigningCommandResult(
                    exitCode: 0,
                    output: "  1) \(legacySHA) \"MacOver Local Signer\"\n"
                )
            }
        }
        let legacyIdentity = LocalCodeSigningManager.findLocalSigningIdentity(
            executor: LegacyFindExecutor(legacySHA: legacySHA)
        )
        #expect(legacyIdentity?.sha1 == legacySHA)
        #expect(legacyIdentity?.commonName == "MacOver Local Signer")

        let localCodesign = LocalCodeSigningManager.parseCodesignAuthority(from: """
        Executable=/Applications/MacOver.app/Contents/MacOS/MacOver
        Authority=MakeDieOrz Local Signer
        """)
        #expect(localCodesign.authorities == ["MakeDieOrz Local Signer"])
        #expect(!localCodesign.isAdHoc)

        let adHocCodesign = LocalCodeSigningManager.parseCodesignAuthority(from: """
        Executable=/Applications/MacOver.app/Contents/MacOS/MacOver
        Signature=adhoc
        """)
        #expect(adHocCodesign.authorities.isEmpty)
        #expect(adHocCodesign.isAdHoc)

        let dr = LocalCodeSigningManager.designatedRequirement(forIdentitySHA1: validSHA.lowercased())
        #expect(dr == "=designated => identifier \"app.makedie.MacOver\" and certificate leaf = H\"\(validSHA)\"")
    }

    @Test
    func localCodeSigningSetupResignAndRemoveFlow() throws {
        final class RecordingExecutor: LocalSigningCommandExecuting, @unchecked Sendable {
            private let lock = NSLock()
            var recorded: [(String, [String])] = []
            var recordedStdins: [String?] = []
            var identityCreated = false

            func run(executablePath: String, arguments: [String]) throws -> LocalSigningCommandResult {
                try run(executablePath: executablePath, arguments: arguments, stdin: nil)
            }

            func run(
                executablePath: String,
                arguments: [String],
                stdin: Data?
            ) throws -> LocalSigningCommandResult {
                let stdinText = stdin.flatMap { String(data: $0, encoding: .utf8) }
                lock.withLock {
                    recorded.append((executablePath, arguments))
                    recordedStdins.append(stdinText)
                }
                let sha = "11223344556677889900AABBCCDDEEFF00112233"
                if executablePath == "/usr/bin/security", arguments.first == "find-identity" {
                    let hasCert = lock.withLock { identityCreated }
                    return LocalSigningCommandResult(
                        exitCode: 0,
                        output: hasCert ? "  1) \(sha) \"MakeDieOrz Local Signer\"\n" : "0 valid identities found\n"
                    )
                }
                if executablePath == "/usr/bin/security",
                   arguments == ["-i"],
                   stdinText?.contains("import ") == true {
                    lock.withLock { identityCreated = true }
                    return LocalSigningCommandResult(exitCode: 0, output: "")
                }
                if executablePath == "/usr/bin/codesign",
                   arguments.first == "-d",
                   arguments.contains("--entitlements") {
                    let entKey = "com.apple.security.automation.apple-events"
                    let xml = """
                    <?xml version="1.0" encoding="UTF-8"?>
                    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
                     "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
                    <plist version="1.0"><dict><key>\(entKey)</key><true/></dict></plist>
                    """
                    return LocalSigningCommandResult(exitCode: 0, output: xml)
                }
                return LocalSigningCommandResult(exitCode: 0, output: "")
            }
        }

        let fm = FileManager.default
        let tmpRoot = fm.temporaryDirectory
            .appendingPathComponent("MacOverLocalSignTest-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpRoot) }

        let appURL = tmpRoot.appendingPathComponent("MacOver.app", isDirectory: true)
        let pathsToCreate = [
            "Contents/Frameworks/Sparkle.framework/Versions/B",
            "Contents/Frameworks/Sparkle.framework/Versions/B/Updater.app",
            "Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices/Downloader.xpc",
            "Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices/Installer.xpc",
            "Contents/Frameworks/PlayTools.framework",
            "Contents/Library/HelperTools",
            "Contents/MacOS"
        ]
        for rel in pathsToCreate {
            try fm.createDirectory(at: appURL.appendingPathComponent(rel), withIntermediateDirectories: true)
        }
        for binRel in [
            "Contents/Frameworks/Sparkle.framework/Versions/B/Autoupdate",
            "Contents/Library/HelperTools/PlayCoverHelper",
            "Contents/MacOS/macover-mcp",
            "Contents/MacOS/macover-cli"
        ] {
            fm.createFile(atPath: appURL.appendingPathComponent(binRel).path, contents: Data("bin".utf8))
        }

        let exec = RecordingExecutor()
        let identity = try LocalCodeSigningManager.setupLocalCertificate(
            keychainPath: tmpRoot.appendingPathComponent("login.keychain-db").path,
            executor: exec,
            fileManager: fm
        )
        #expect(identity.sha1 == "11223344556677889900AABBCCDDEEFF00112233")

        try LocalCodeSigningManager.resignApp(
            at: appURL.path,
            identitySHA1: identity.sha1,
            keychainPath: tmpRoot.appendingPathComponent("login.keychain-db").path,
            executor: exec,
            fileManager: fm
        )

        let signInvocations = exec.recorded
            .filter { $0.0 == "/usr/bin/codesign" && $0.1.contains("--sign") }
            .map { $0.1.last ?? "" }
        #expect(signInvocations.last == appURL.path)
        #expect(signInvocations.contains(appURL.appendingPathComponent("Contents/MacOS/macover-mcp").path))
        #expect(signInvocations.contains(appURL.appendingPathComponent("Contents/MacOS/macover-cli").path))
        #expect(!signInvocations.contains { $0.contains("PlayTools.framework") })

        let lastSign = exec.recorded.last {
            $0.0 == "/usr/bin/codesign" && $0.1.contains("--sign")
        }
        let outerSignArgs = try #require(lastSign?.1)
        #expect(outerSignArgs.contains("--requirements"))
        #expect(outerSignArgs.contains("--entitlements"))

        let pkcsCall = exec.recorded.first {
            $0.0 == "/usr/bin/openssl" && $0.1.first == "pkcs12"
        }
        let opensslPkcsArgs = try #require(pkcsCall?.1)
        #expect(!opensslPkcsArgs.contains("-legacy"))

        try LocalCodeSigningManager.removeLocalCertificate(
            keychainPath: tmpRoot.appendingPathComponent("login.keychain-db").path,
            executor: exec
        )
        #expect(exec.recorded.contains { $0.0 == "/usr/bin/security" && $0.1.first == "delete-certificate" })
        #expect(!exec.recorded.contains { $0.0 == "/usr/bin/security" && $0.1.contains("-P") })
        #expect(exec.recorded.contains { $0.0 == "/usr/bin/security" && $0.1 == ["-i"] })
        #expect(exec.recordedStdins.contains { ($0 ?? "").contains("import ") })
    }

    @Test
    func sanitizedBaseEnvironmentAndHomebrewEnvStripSecrets() {
        let dirtyEnv = [
            "PATH": "/usr/bin:/bin",
            "HOME": "/Users/tester",
            "GITHUB_TOKEN": "ghp_secret1234567890",
            "OPENAI_API_KEY": "sk-secret1234567890",
            "DB_PASSWORD": "hunter2",
            "AWS_SECRET_ACCESS_KEY": "secret",
            "HTTPS_PROXY": "http://127.0.0.1:8080",
            "HOMEBREW_CASK_OPTS": "--no-quarantine"
        ]
        let cleaned = Shell.sanitizedBaseEnvironment(from: dirtyEnv, preserveProxy: false)
        #expect(cleaned["PATH"] == "/usr/bin:/bin")
        #expect(cleaned["GITHUB_TOKEN"] == nil)
        #expect(cleaned["OPENAI_API_KEY"] == nil)
        #expect(cleaned["DB_PASSWORD"] == nil)
        #expect(cleaned["AWS_SECRET_ACCESS_KEY"] == nil)
        #expect(cleaned["HTTPS_PROXY"] == nil)

        let hbEnv = HomebrewProcessEnvironment.build(
            brewPrefix: "/opt/homebrew",
            baseEnvironment: dirtyEnv,
            systemProxySettings: nil
        )
        #expect(hbEnv["GITHUB_TOKEN"] == nil)
        #expect(hbEnv["OPENAI_API_KEY"] == nil)
        #expect(hbEnv["HTTPS_PROXY"] == "http://127.0.0.1:8080")
        #expect(hbEnv["HOMEBREW_CASK_OPTS"] == "--no-quarantine")
    }

    @Test
    func homebrewApplyScriptIncludesPlanCLocalResignHook() {
        let script = HomebrewUpdateScriptBuilder.buildApplyScript()
        #expect(script.contains("(MakeDieOrz|MacOver) Local Signer"))
        #expect(script.contains("local-sign apply"))
        guard let upgradeRange = script.range(of: "\"$BREW_BIN\" upgrade --cask"),
              let resignRange = script.range(of: "(MakeDieOrz|MacOver) Local Signer"),
              let openRange = script.range(of: "OPEN_OUTPUT=\"$(/usr/bin/open -a \"/Applications/MacOver.app\"") else {
            Issue.record("Expected upgrade, local-resign hook, and open calls in apply script")
            return
        }
        #expect(upgradeRange.lowerBound < resignRange.lowerBound)
        #expect(resignRange.lowerBound < openRange.lowerBound)
    }

    @Test
    func localCodeSigningLiveIsolatedKeychainEndToEnd() throws {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory
            .appendingPathComponent("MacOverLivePlanC-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        let kcPath = tmpDir.appendingPathComponent("isolated.keychain-db").path
        let exec = LiveLocalSigningExecutor()
        defer {
            _ = try? exec.run(executablePath: "/usr/bin/security", arguments: ["delete-keychain", kcPath])
            try? fm.removeItem(at: tmpDir)
        }

        let createRes = try exec.run(
            executablePath: "/usr/bin/security",
            arguments: ["create-keychain", "-p", "testpass", kcPath]
        )
        #expect(createRes.exitCode == 0)
        let unlockRes = try exec.run(
            executablePath: "/usr/bin/security",
            arguments: ["unlock-keychain", "-p", "testpass", kcPath]
        )
        #expect(unlockRes.exitCode == 0)

        let appURL = tmpDir.appendingPathComponent("MacOver.app", isDirectory: true)
        let macOSDir = appURL.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try fm.createDirectory(at: macOSDir, withIntermediateDirectories: true)
        let plistXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
         "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
        <key>CFBundleIdentifier</key><string>app.makedie.MacOver</string>
        <key>CFBundleExecutable</key><string>MacOver</string>
        <key>CFBundlePackageType</key><string>APPL</string>
        <key>CFBundleShortVersionString</key><string>1.3.0-alpha1</string>
        </dict></plist>
        """
        try Data(plistXML.utf8).write(to: appURL.appendingPathComponent("Contents/Info.plist"))
        try fm.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: macOSDir.appendingPathComponent("MacOver"))
        try fm.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: macOSDir.appendingPathComponent("macover-cli"))

        let identity = try LocalCodeSigningManager.setupLocalCertificate(
            keychainPath: kcPath,
            trustForCodeSigning: false,
            executor: exec,
            fileManager: fm
        )
        #expect(identity.commonName == "MakeDieOrz Local Signer")
        #expect(LocalCodeSigningManager.isValidSHA1(identity.sha1))

        try LocalCodeSigningManager.resignApp(
            at: appURL.path,
            identitySHA1: identity.sha1,
            keychainPath: kcPath,
            executor: exec,
            fileManager: fm
        )

        let status = LocalCodeSigningManager.inspectStatus(
            appPath: appURL.path,
            keychainPath: kcPath,
            requireTrusted: false,
            executor: exec,
            fileManager: fm
        )
        #expect(status.state == .active(sha1: identity.sha1))
        #expect(status.isAppSignedWithLocalCert)
        #expect(status.appSignatureSummary == "MakeDieOrz Local Signer")

        let drRes = try exec.run(executablePath: "/usr/bin/codesign", arguments: ["-dr", "-", appURL.path])
        #expect(drRes.exitCode == 0)
        #expect(drRes.output.contains("app.makedie.MacOver"))
        #expect(drRes.output.contains(identity.sha1.lowercased()))

        try LocalCodeSigningManager.removeLocalCertificate(keychainPath: kcPath, executor: exec)
        let afterRemove = LocalCodeSigningManager.inspectStatus(
            appPath: appURL.path,
            keychainPath: kcPath,
            requireTrusted: false,
            executor: exec,
            fileManager: fm
        )
        #expect(afterRemove.state == .notConfigured)
    }

    @Test
    func appSettingsControllerFieldsDecodeClampAndRestartDiff() throws {
        var baseline = AppSettingsData()
        #expect(abs(baseline.controllerLeftDeadzone - 0.12) < 0.0001)
        #expect(abs(baseline.controllerRightDeadzone - 0.12) < 0.0001)
        #expect(abs(baseline.controllerTriggerThreshold - 0.35) < 0.0001)
        #expect(baseline.controllerResponseCurve == .linear)
        #expect(abs(baseline.controllerCameraSensitivityX - 6.0) < 0.0001)
        #expect(abs(baseline.controllerCameraSensitivityY - 6.0) < 0.0001)
        #expect(!baseline.controllerInvertCameraY)
        #expect(baseline.controllerFrameAlignedInput)

        var updated = baseline
        updated.controllerResponseCurve = .sCurve
        updated.controllerInvertCameraY = true
        updated.controllerCameraSensitivityX = 12.0
        #expect(updated.restartRequiredChanges(comparedTo: baseline) == [.keymapping])

        let json = Data("""
        {
          "controllerLeftDeadzone": 2.0,
          "controllerRightDeadzone": -1.0,
          "controllerTriggerThreshold": 0.0,
          "controllerResponseCurve": 1,
          "controllerCameraSensitivityX": 100.0,
          "controllerCameraSensitivityY": 0.0,
          "controllerInvertCameraY": true,
          "controllerFrameAlignedInput": false
        }
        """.utf8)
        let decoded = try JSONDecoder().decode(AppSettingsData.self, from: json)
        #expect(abs(decoded.controllerLeftDeadzone - 0.45) < 0.0001)
        #expect(abs(decoded.controllerRightDeadzone - 0.0) < 0.0001)
        #expect(abs(decoded.controllerTriggerThreshold - 0.05) < 0.0001)
        #expect(decoded.controllerResponseCurve == .exponential)
        #expect(abs(decoded.controllerCameraSensitivityX - 24.0) < 0.0001)
        #expect(abs(decoded.controllerCameraSensitivityY - 1.0) < 0.0001)
        #expect(decoded.controllerInvertCameraY)
        #expect(!decoded.controllerFrameAlignedInput)
        baseline = decoded
        #expect(baseline.controllerResponseCurve == .exponential)
    }

    @Test
    func preLaunchAutoResignHandlesFastPathsAntiLoopAndReexec() throws {
        let suiteName = "app.makedie.PlayCoverCoreTests.PreLaunchResign.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let sha = "9946600CC3C1CDC16BBF242FF06D680ED0E93D63"
        let info: [String: Any] = [
            "CFBundleShortVersionString": "1.3.0-beta3",
            "CFBundleVersion": "139"
        ]
        let expectedStamp = LocalCodeSigningManager.bundleAutoResignStamp(infoDictionary: info)
        let appPath = "/Applications/MacOver.app"
        let execPath = "/Applications/MacOver.app/Contents/MacOS/MacOver"

        // 1. Fast path when current process already holds local cert
        var keychainChecked = 0
        var inspectCount = 0
        var resignCount = 0
        let signedOutcome = LocalCodeSigningManager.performPreLaunchAutoResignIfNeeded(
            infoDictionary: info,
            userDefaults: defaults,
            runningBundlePath: appPath,
            executablePath: execPath,
            isWritable: { _ in true },
            isAlreadyReexeced: { false },
            isCurrentProcessSigned: { true },
            hasKeychainCandidate: {
                keychainChecked += 1
                return true
            },
            inspectStatus: { _ in
                inspectCount += 1
                fatalError("should not inspect")
            },
            resignApp: { _ in resignCount += 1 },
            reexec: { _ in 0 }
        )
        #expect(signedOutcome == .skipped)
        #expect(keychainChecked == 0 && inspectCount == 0 && resignCount == 0)

        // 2. Fast path when no local cert exists in Keychain
        let noCertOutcome = LocalCodeSigningManager.performPreLaunchAutoResignIfNeeded(
            infoDictionary: info,
            userDefaults: defaults,
            runningBundlePath: appPath,
            executablePath: execPath,
            isWritable: { _ in true },
            isAlreadyReexeced: { false },
            isCurrentProcessSigned: { false },
            hasKeychainCandidate: { false },
            inspectStatus: { _ in
                inspectCount += 1
                fatalError("should not inspect")
            },
            resignApp: { _ in resignCount += 1 },
            reexec: { _ in 0 }
        )
        #expect(noCertOutcome == .skipped)
        #expect(inspectCount == 0 && resignCount == 0)

        // 3. Anti-loop env guard clears itself and skips
        var clearedGuard = false
        let guardOutcome = LocalCodeSigningManager.performPreLaunchAutoResignIfNeeded(
            infoDictionary: info,
            userDefaults: defaults,
            runningBundlePath: appPath,
            executablePath: execPath,
            isWritable: { _ in true },
            isAlreadyReexeced: { true },
            clearReexecGuard: { clearedGuard = true },
            isCurrentProcessSigned: { false },
            hasKeychainCandidate: { true }
        )
        #expect(guardOutcome == .skipped)
        #expect(clearedGuard)

        // 4. Resigns, persists stamp, and calls reexec on .certificateReadyNeedsResign
        var isSignedOnDisk = false
        var reexecPaths: [String] = []
        let resignOutcome = LocalCodeSigningManager.performPreLaunchAutoResignIfNeeded(
            infoDictionary: info,
            userDefaults: defaults,
            runningBundlePath: appPath,
            executablePath: execPath,
            isWritable: { _ in true },
            isAlreadyReexeced: { false },
            isCurrentProcessSigned: { false },
            hasKeychainCandidate: { true },
            inspectStatus: { path in
                LocalSigningStatusSnapshot(
                    state: isSignedOnDisk ? .active(sha1: sha) : .certificateReadyNeedsResign(sha1: sha),
                    identitySHA1: sha,
                    appPath: path,
                    appSignatureSummary: isSignedOnDisk ? LocalCodeSigningManager.certificateCommonName : "ad-hoc",
                    isAppSignedWithLocalCert: isSignedOnDisk,
                    isAppWritable: true
                )
            },
            resignApp: { _ in
                resignCount += 1
                isSignedOnDisk = true
            },
            reexec: { path in
                reexecPaths.append(path)
                return 0
            }
        )
        #expect(resignOutcome == .resignedAndReexecuted)
        #expect(resignCount == 1)
        #expect(reexecPaths == [execPath])
        #expect(defaults.string(forKey: LocalCodeSigningManager.lastAutoResignStampDefaultsKey) == expectedStamp)

        // 5. Same stamp on subsequent launch skips resigning
        let repeatOutcome = LocalCodeSigningManager.performPreLaunchAutoResignIfNeeded(
            infoDictionary: info,
            userDefaults: defaults,
            runningBundlePath: appPath,
            executablePath: execPath,
            isWritable: { _ in true },
            isAlreadyReexeced: { false },
            isCurrentProcessSigned: { false },
            hasKeychainCandidate: { true },
            resignApp: { _ in resignCount += 1 }
        )
        #expect(repeatOutcome == .skipped)
        #expect(resignCount == 1)

        // 6. Resign error returns .failed without reexec
        defaults.removeObject(forKey: LocalCodeSigningManager.lastAutoResignStampDefaultsKey)
        let failOutcome = LocalCodeSigningManager.performPreLaunchAutoResignIfNeeded(
            infoDictionary: info,
            userDefaults: defaults,
            runningBundlePath: appPath,
            executablePath: execPath,
            isWritable: { _ in true },
            isAlreadyReexeced: { false },
            isCurrentProcessSigned: { false },
            hasKeychainCandidate: { true },
            inspectStatus: { path in
                LocalSigningStatusSnapshot(
                    state: .certificateReadyNeedsResign(sha1: sha),
                    identitySHA1: sha,
                    appPath: path,
                    appSignatureSummary: "ad-hoc",
                    isAppSignedWithLocalCert: false,
                    isAppWritable: true
                )
            },
            resignApp: { _ in throw LocalCodeSigningError.codesignFailed("mock failure") },
            reexec: { path in
                reexecPaths.append(path)
                return 0
            }
        )
        #expect(failOutcome == .failed(LocalCodeSigningError.codesignFailed("mock failure").localizedDescription))
        #expect(reexecPaths.count == 1)
    }

    @Test
    func zipMmapValidationAndSystemProxyPortFallback() throws {
        func makeMinimalZip(name: String, method: UInt16, payload: Data, declaredUncomp: UInt32) -> Data {
            let nameData = Data(name.utf8)
            var out = Data()
            ZipBinaryIO.appendLE(UInt32(0x0403_4B50), to: &out)
            ZipBinaryIO.appendLE(UInt16(20), to: &out)
            ZipBinaryIO.appendLE(UInt16(0), to: &out)
            ZipBinaryIO.appendLE(method, to: &out)
            ZipBinaryIO.appendLE(UInt16(0), to: &out)
            ZipBinaryIO.appendLE(UInt16(0), to: &out)
            ZipBinaryIO.appendLE(UInt32(0), to: &out)
            ZipBinaryIO.appendLE(UInt32(payload.count), to: &out)
            ZipBinaryIO.appendLE(declaredUncomp, to: &out)
            ZipBinaryIO.appendLE(UInt16(nameData.count), to: &out)
            ZipBinaryIO.appendLE(UInt16(0), to: &out)
            out.append(nameData)
            out.append(payload)
            let cdOff = UInt32(out.count)
            ZipBinaryIO.appendLE(UInt32(0x0201_4B50), to: &out)
            ZipBinaryIO.appendLE(UInt16(0x031E), to: &out)
            ZipBinaryIO.appendLE(UInt16(20), to: &out)
            ZipBinaryIO.appendLE(UInt16(0), to: &out)
            ZipBinaryIO.appendLE(method, to: &out)
            ZipBinaryIO.appendLE(UInt16(0), to: &out)
            ZipBinaryIO.appendLE(UInt16(0), to: &out)
            ZipBinaryIO.appendLE(UInt32(0), to: &out)
            ZipBinaryIO.appendLE(UInt32(payload.count), to: &out)
            ZipBinaryIO.appendLE(declaredUncomp, to: &out)
            ZipBinaryIO.appendLE(UInt16(nameData.count), to: &out)
            ZipBinaryIO.appendLE(UInt16(0), to: &out)
            ZipBinaryIO.appendLE(UInt16(0), to: &out)
            ZipBinaryIO.appendLE(UInt16(0), to: &out)
            ZipBinaryIO.appendLE(UInt16(0), to: &out)
            ZipBinaryIO.appendLE(UInt32(0), to: &out)
            ZipBinaryIO.appendLE(UInt32(0), to: &out)
            out.append(nameData)
            let cdSize = UInt32(out.count) - cdOff
            ZipBinaryIO.appendLE(UInt32(0x0605_4B50), to: &out)
            ZipBinaryIO.appendLE(UInt16(0), to: &out)
            ZipBinaryIO.appendLE(UInt16(0), to: &out)
            ZipBinaryIO.appendLE(UInt16(1), to: &out)
            ZipBinaryIO.appendLE(UInt16(1), to: &out)
            ZipBinaryIO.appendLE(cdSize, to: &out)
            ZipBinaryIO.appendLE(cdOff, to: &out)
            ZipBinaryIO.appendLE(UInt16(0), to: &out)
            return out
        }

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("zip-audit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let raw = Data(repeating: 0x41, count: 256)
        let compressed = try #require(ZipBinaryIO.deflateRaw(raw, requireSmaller: false))
        let truncatedZipURL = tmpDir.appendingPathComponent("truncated-deflate.zip")
        try makeMinimalZip(
            name: "a.txt",
            method: 8,
            payload: compressed.dropLast(2),
            declaredUncomp: UInt32(raw.count)
        ).write(to: truncatedZipURL)
        #expect(throws: ZipArchiveError.self) {
            let reader = try ZipArchiveReader(url: truncatedZipURL, enableMmap: true)
            let entries = try reader.readCentralDirectory()
            _ = try reader.extractData(for: entries[0], maxBytes: 1024, verifyCRC32: false)
        }

        let sizeMismatchURL = tmpDir.appendingPathComponent("size-mismatch.zip")
        try makeMinimalZip(
            name: "a.txt",
            method: 8,
            payload: compressed,
            declaredUncomp: UInt32(raw.count + 16)
        ).write(to: sizeMismatchURL)
        #expect(throws: ZipArchiveError.self) {
            let reader = try ZipArchiveReader(url: sizeMismatchURL, enableMmap: true)
            let entries = try reader.readCentralDirectory()
            _ = try reader.extractData(for: entries[0], maxBytes: 1024, verifyCRC32: false)
        }

        // SystemProxyConfig with requirePort: true skips portless HTTPS proxy and falls back to HTTP
        let settings: [String: Any] = [
            kCFNetworkProxiesHTTPSEnable as String: 1,
            kCFNetworkProxiesHTTPSProxy as String: "127.0.0.1",
            kCFNetworkProxiesHTTPSPort as String: 0,
            kCFNetworkProxiesHTTPEnable as String: 1,
            kCFNetworkProxiesHTTPProxy as String: "127.0.0.1",
            kCFNetworkProxiesHTTPPort as String: 7890
        ]
        let proxy = SystemProxyConfig.preferredUpstreamProxy(from: settings, requirePort: true)
        #expect(proxy?.host == "127.0.0.1")
        #expect(proxy?.port == 7890)
        #expect(proxy?.isSOCKS == false)
    }

    @Test
    func round2CorePrimitivesZipJSONHostIPSwapAndCancelledShell() async throws {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("CorePrimitives-\(UUID().uuidString)")
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpDir) }

        // 1. deflateRaw(requireSmaller: false) works on tiny incompressible inputs
        let tiny = Data([1, 2, 3, 4])
        let deflated = try #require(ZipBinaryIO.deflateRaw(tiny, requireSmaller: false))
        #expect(!deflated.isEmpty)
        #expect(ZipBinaryIO.deflateRaw(tiny, requireSmaller: true) == nil)

        // 2. ZipArchiveReader on directory reports EISDIR deterministically
        do {
            _ = try ZipArchiveReader(url: tmpDir)
            Issue.record("Expected ZipArchiveReader to fail on directory")
        } catch let ZipArchiveError.ioError(code) {
            #expect(code == EISDIR)
        }

        // 3. ZipArchiveWriter + ZipArchiveReader (enableMmap: false) round-trip + CRC mismatch detection
        let payload = Data("Round2 chunked ZIP verification payload!".utf8)
        let payloadCRC = ZipBinaryIO.crc32(payload)
        let zipURL = tmpDir.appendingPathComponent("roundtrip.zip")
        let fd = Darwin.open(zipURL.path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o644)
        #expect(fd >= 0)
        do {
            defer { if fd >= 0 { _ = Darwin.close(fd) } }
            let writer = ZipArchiveWriter(fd: fd)
            let pathData = Data("dir/hello.txt".utf8)
            var record = ZipCentralRecord(
                compressionMethod: 0,
                crc32: payloadCRC,
                compressedSize: UInt64(payload.count),
                uncompressedSize: UInt64(payload.count),
                localHeaderOffset: 0,
                externalAttributes: 0o100644 << 16,
                pathData: pathData
            )
            let localOffset = try writer.writeLocalHeader(for: record)
            record = ZipCentralRecord(
                compressionMethod: 0,
                crc32: payloadCRC,
                compressedSize: UInt64(payload.count),
                uncompressedSize: UInt64(payload.count),
                localHeaderOffset: localOffset,
                externalAttributes: 0o100644 << 16,
                pathData: pathData
            )
            try writer.write(payload)
            writer.appendRecord(record)
            try writer.finish()
            try writer.flush()
        }

        let reader = try ZipArchiveReader(url: zipURL, enableMmap: false)
        let entries = try reader.readCentralDirectory()
        #expect(entries.count == 1)
        let extracted = try reader.extractData(for: entries[0], maxBytes: 4096, verifyCRC32: true)
        #expect(extracted == payload)

        var badCRCBytes = try Data(contentsOf: zipURL)
        let payloadRange = try #require(badCRCBytes.range(of: payload))
        badCRCBytes[payloadRange.lowerBound] ^= 0xFF
        let badCRCURL = tmpDir.appendingPathComponent("badcrc.zip")
        try badCRCBytes.write(to: badCRCURL)
        let badReader = try ZipArchiveReader(url: badCRCURL, enableMmap: false)
        let badEntries = try badReader.readCentralDirectory()
        #expect(throws: ZipArchiveError.self) {
            _ = try badReader.extractData(for: badEntries[0], maxBytes: 4096, verifyCRC32: true)
        }

        // 4. PlayCoverJSONValue Foundation Bool vs NSNumber int/double disambiguation
        let rawObj: [String: Any] = ["flag": true, "intVal": 42, "dblVal": 3.5, "list": ["a", 1]]
        let jsonVal = PlayCoverJSONValue.fromFoundation(rawObj)
        #expect(jsonVal["flag"] == .bool(true))
        #expect(jsonVal["intVal"] == .int(42))
        #expect(jsonVal["dblVal"] == .double(3.5))
        let rtData = try JSONEncoder().encode(jsonVal)
        let decodedJSON = try JSONDecoder().decode(PlayCoverJSONValue.self, from: rtData)
        #expect(decodedJSON["flag"] == .bool(true))
        #expect(decodedJSON["intVal"]?.intValue == 42)

        // 5. POSIXFileIO no-follow symlink rejection + maxBytes + AtomicDirectorySwap
        let regularFile = tmpDir.appendingPathComponent("reg.txt")
        let targetPayload = Data("0123456789".utf8)
        try POSIXFileIO.writeFileAtomicallyNoFollow(data: targetPayload, to: regularFile, permissions: 0o600)
        #expect(try POSIXFileIO.readRegularFileNoFollow(at: regularFile) == targetPayload)
        #expect(throws: POSIXError.self) {
            _ = try POSIXFileIO.readRegularFileNoFollow(at: regularFile, maxBytes: 4)
        }
        let linkFile = tmpDir.appendingPathComponent("reg.link")
        try fm.createSymbolicLink(at: linkFile, withDestinationURL: regularFile)
        #expect(throws: POSIXError.self) {
            _ = try POSIXFileIO.readRegularFileNoFollow(at: linkFile)
        }
        let staged = tmpDir.appendingPathComponent("staged.txt")
        try Data("new".utf8).write(to: staged)
        try AtomicDirectorySwap.swapFileOrDirectory(tempURL: staged, into: regularFile, permissions: 0o600)
        #expect(try POSIXFileIO.readRegularFileNoFollow(at: regularFile) == Data("new".utf8))

        // 6. HostIPClassifier categories & edge cases
        #expect(HostIPClassifier.classify("localhost") == .loopback)
        #expect(HostIPClassifier.classify("127.0.0.1") == .loopback)
        #expect(HostIPClassifier.classify("[::1]") == .loopback)
        #expect(HostIPClassifier.classify("[fe80::1%en0]") == .linkLocal)
        #expect(HostIPClassifier.classify("100.64.0.1") == .cgnat)
        #expect(HostIPClassifier.classify("::ffff:192.168.1.5") == .privateLAN)
        #expect(HostIPClassifier.classify("1.1.1.1") == .publicRoute)
        #expect(HostIPClassifier.classify("0x7f.0.0.1", allowInetAton: true) == .loopback)
        #expect(HostIPClassifier.classify("0x7f.0.0.1", allowInetAton: false) == nil)

        // 7. Cancelled Shell.runBounded & Shell.runStreaming return CancellationError promptly
        let cancelledTask = Task {
            try await Shell.runBounded(
                executableURL: URL(fileURLWithPath: "/bin/sleep"),
                arguments: ["5"],
                timeoutSeconds: 30
            )
        }
        try await Task.sleep(for: .milliseconds(25))
        cancelledTask.cancel()
        do {
            _ = try await cancelledTask.value
            Issue.record("Expected CancellationError from cancelled Shell.runBounded")
        } catch is CancellationError {
            // Expected
        }

        let cancelledStreamTask = Task {
            try await Shell.runStreaming(
                executablePath: "/bin/sleep",
                arguments: ["5"],
                environment: [:]
            ) { _ in }
        }
        try await Task.sleep(for: .milliseconds(25))
        cancelledStreamTask.cancel()
        do {
            _ = try await cancelledStreamTask.value
            Issue.record("Expected CancellationError from cancelled Shell.runStreaming")
        } catch is CancellationError {
            // Expected
        }
    }

    @Test
    func batch5HostIPClassifierShellTokenAndUpdaterRegressions() throws {
        // 1. HostIPClassifier NAT64, 6to4, and multicast IPv4/IPv6
        #expect(HostIPClassifier.classify("64:ff9b::10.0.0.1") == .privateLAN)
        #expect(HostIPClassifier.classify("64:ff9b::127.0.0.1") == .loopback)
        #expect(HostIPClassifier.classify("2002:0a00:0001::1") == .privateLAN)
        #expect(HostIPClassifier.classify("2002:0808:0808::1") == .multicastReserved)
        #expect(HostIPClassifier.classify("224.0.0.1") == .multicastReserved)
        #expect(HostIPClassifier.classify("ff02::1") == .multicastReserved)

        // 2. Shell.buildLLDBTerminalCommand strips sensitive tokens while lldb non-terminal preserves
        let dummyApp = URL(fileURLWithPath: "/Applications/Sample.app/Sample")
        let termCmd = try Shell.buildLLDBTerminalCommand(
            for: dummyApp,
            environment: ["MACOVER_AUTOMATION_TOKEN": "tok-secret", "PLAYTOOLS_DEBUG": "1"]
        )
        #expect(!termCmd.contains("MACOVER_AUTOMATION_TOKEN"))
        #expect(!termCmd.contains("tok-secret"))
        #expect(termCmd.contains("PLAYTOOLS_DEBUG"))

        let nonTermEnv = Shell.sanitizedLLDBEnvironment([
            "MACOVER_AUTOMATION_TOKEN": "tok-keep",
            "BAD\nKEY": "x"
        ])
        #expect(nonTermEnv["MACOVER_AUTOMATION_TOKEN"] == "tok-keep")
        #expect(nonTermEnv["BAD\nKEY"] == nil)

        // 3. GitHubReleaseUpdateParser non-ASCII anchor resolution & prerelease ordering
        let rendered = GitHubReleaseUpdateParser.renderInlineMarkdown(
            "[节](docs/说明.md#版本-说明)",
            releaseTag: "v1.3.0"
        )
        #expect(rendered.runs.contains { $0.link?.fragment != nil })
        let hashOnly = GitHubReleaseUpdateParser.renderInlineMarkdown(
            "[节](#版本-说明)",
            releaseTag: "v1.3.0"
        )
        #expect(!hashOnly.runs.contains { $0.link != nil })
        #expect(MacOverVersionComparator.isNewer("1.3.0-rc.1", than: "1.3.0-beta.2"))
        #expect(MacOverVersionComparator.isNewer("1.3.0-rc.10", than: "1.3.0-rc.2"))
        #expect(MacOverVersionComparator.isNewer("1.3.0", than: "1.3.0-rc.1"))

        // 4. LocalCodeSigningManager rejects newline in interactive security import arguments
        struct MockSignerExec: LocalSigningCommandExecuting {
            func run(executablePath: String, arguments: [String]) throws -> LocalSigningCommandResult {
                if executablePath == "/usr/bin/security" && arguments.first == "find-identity" {
                    return LocalSigningCommandResult(exitCode: 0, output: "0 valid identities found")
                }
                return LocalSigningCommandResult(exitCode: 0, output: "")
            }
        }
        #expect(throws: LocalCodeSigningError.self) {
            _ = try LocalCodeSigningManager.setupLocalCertificate(
                keychainPath: "/tmp/evil\nimport /tmp/bad.p12",
                executor: MockSignerExec()
            )
        }
    }
}
