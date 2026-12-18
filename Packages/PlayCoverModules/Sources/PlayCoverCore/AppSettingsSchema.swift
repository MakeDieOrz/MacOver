//
//  AppSettingsSchema.swift
//  PlayCoverCore
//
//  Single source of truth for per-app settings plist schema shared across
//  PlayCover (host), PlayTools (Catalyst runtime), AKInterface, and tests.
//  Keep this file pure Foundation with zero AppKit or UIKit imports.
//

import Foundation

public struct AppSettingsData: Codable, Equatable, Sendable {
    public var bundleIdentifier: String = ""
    public var originalBundleName: String?
    public var originalMinimumOSVersion: String?

    public var keymapping = true
    public var sensitivity: Float = 50
    public var controllerLeftDeadzone: Float = 0.12
    public var controllerRightDeadzone: Float = 0.12
    public var controllerTriggerThreshold: Float = 0.35
    public var controllerResponseCurve: ControllerResponseCurve = .linear
    public var controllerCameraSensitivityX: Float = 6.0
    public var controllerCameraSensitivityY: Float = 6.0
    public var controllerInvertCameraY = false
    public var controllerFrameAlignedInput = true

    public var disableTimeout = false
    public var displayRotation = 0
    public var iosDeviceModel = "iPad13,8"
    public var windowWidth = 1920
    public var windowHeight = 1080
    public var customScaler = 2.0
    public var resolution = 1
    public var aspectRatio = 1
    public var notch: Bool = false
    public var bypass = true
    public var discordActivity = DiscordActivity()
    public var version = "3.0.0"
    public var playChain = true
    public var playChainDebugging = false
    public var inverseScreenValues = false
    public var metalHUD = false
    public var windowFixMethod = 0
    /// Deprecated/unused legacy plist key retained for Codable compatibility; actual
    /// introspection library injection uses `Info.plist` `LSEnvironment` (`PlayApp.introspection`).
    public var injectIntrospection = false
    public var rootWorkDir = true
    public var noKMOnInput = true
    public var enableScrollWheel = true
    public var rightClickLongPress = true
    public var hideTitleBar = false
    public var floatingWindow = false
    public var quitOnWindowClose = false
    public var checkMicPermissionSync = false
    public var limitMotionUpdateFrequency = false
    public var disableBuiltinMouse = false
    public var resizableAspectRatioType = 0
    public var resizableAspectRatioWidth = 0
    public var resizableAspectRatioHeight = 0
    public var blockSleepSpamming = false
    public var ignoreUnityKeyboardInitializationError = false
    public var interceptInlineSyscalls = false
    public var enableAutomationBridge = false
    public var enableNetworkRules = false
    public var networkBlockMock200 = true
    public var blockedURLPatterns: [String] = []
    public var networkRewriteRules: [NetworkRewriteRule] = []
    public var networkProxyMode: String = "direct"
    public var externalProxyProtocol: String = "http"
    public var externalProxyHost: String = "127.0.0.1"
    public var externalProxyPort: Int = 8888
    public var mitmPort: Int = 0
    public var mitmRuntimePort: Int = 0
    public var enableCustomCertificates: Bool = false
    public var mitmAllHosts: Bool = true
    public var mitmHostPatterns: [String] = []
    public var mitmAllowPinningBypass: Bool = false
    public var hideProxyFromApp: Bool = true
    public var mitmCaptureBodies: Bool = true
    public var mitmAllowLoopbackMapRemote: Bool = false
    public var keymappingDisabledAt: Float = 0
    public var frameRateTarget: String = FrameRateTarget.adaptive.rawValue
    public var reportedIOSVersion: String = ReportedIOSVersionMode.automatic.rawValue
    public var strictEmulationMode = false
    public var strictViewportOrientation: StrictViewportOrientation = .landscape
    public var strictViewportScaleMode: StrictViewportScaleMode = .fitScreen
    public var storedHasIntrospection = false
    public var storedHasIosFrameworks = false
    public var enableRuntimeTelemetry = true
    public var allowStealthTelemetryInStrictMode = false
    public var virtualLocationEnabled = false
    public var virtualLocationLatitude = 37.334606
    public var virtualLocationLongitude = -122.009102
    public var virtualLocationAltitude = 15.0
    public var virtualLocationHorizontalAccuracy = 6.5
    public var virtualLocationSpeed = 0.0
    public var virtualLocationCourse = -1.0
    public var virtualLocationJitterMeters = 2.5
    public var virtualLocationCoordSystem: String = VirtualLocationCoordSystem.wgs84.rawValue
    public var virtualLocationFavorites: [VirtualLocationPreset] = []
    public var virtualCameraEnabled = false
    public var virtualCameraSourceType: String = VirtualCameraSourceType.image.rawValue
    public var virtualCameraQRText: String = ""
    public var virtualCameraDetectedQRPayload: String = ""
    public var virtualCameraDetectedBarcodeType: String = "org.iso.QRCode"
    public var virtualCameraMediaRevision: Int = 0
    public var virtualCameraFPS: Int = 15
    public var virtualCameraMirror = false
    public var virtualCameraRotation: Int = 0
    public var virtualCameraPosition: String = VirtualCameraPositionScope.both.rawValue
    public var openWithLLDB = false
    public var openLLDBWithTerminal = true
    public var allowHostUserFolders = false
    public var allowDeviceMediaEntitlements = true
    public var allowPersonalInfoEntitlements = true
    public var allowNetworkServerEntitlement = true

    public init() {}

    // handle old 2.x settings where PlayChain did not exist yet
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func dec<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T {
            (try? c.decodeIfPresent(T.self, forKey: key)) ?? fallback
        }
        func str(_ key: CodingKeys) -> String? {
            try? c.decodeIfPresent(String.self, forKey: key)
        }
        bundleIdentifier = dec(.bundleIdentifier, "")
        originalBundleName = try? c.decodeIfPresent(String.self, forKey: .originalBundleName)
        originalMinimumOSVersion = try? c.decodeIfPresent(String.self, forKey: .originalMinimumOSVersion)
        keymapping = dec(.keymapping, true)
        sensitivity = Self.decodeFloat(from: c, forKey: .sensitivity, default: 50)
        disableTimeout = dec(.disableTimeout, false)
        displayRotation = dec(.displayRotation, 0)
        iosDeviceModel = dec(.iosDeviceModel, "iPad13,8")
        windowWidth = dec(.windowWidth, 1920)
        windowHeight = dec(.windowHeight, 1080)
        customScaler = Self.decodeDouble(from: c, forKey: .customScaler, default: 2.0)
        resolution = dec(.resolution, 1)
        aspectRatio = dec(.aspectRatio, 1)
        notch = dec(.notch, false)
        bypass = dec(.bypass, true)
        discordActivity = dec(.discordActivity, DiscordActivity())
        version = dec(.version, "3.0.0")
        playChain = dec(.playChain, true)
        playChainDebugging = dec(.playChainDebugging, false)
        inverseScreenValues = dec(.inverseScreenValues, false)
        metalHUD = dec(.metalHUD, false)
        windowFixMethod = dec(.windowFixMethod, 0)
        injectIntrospection = dec(.injectIntrospection, false)
        rootWorkDir = dec(.rootWorkDir, true)
        noKMOnInput = dec(.noKMOnInput, true)
        enableScrollWheel = dec(.enableScrollWheel, true)
        rightClickLongPress = dec(.rightClickLongPress, true)
        hideTitleBar = dec(.hideTitleBar, false)
        floatingWindow = dec(.floatingWindow, false)
        quitOnWindowClose = dec(.quitOnWindowClose, false)
        checkMicPermissionSync = dec(.checkMicPermissionSync, false)
        limitMotionUpdateFrequency = dec(.limitMotionUpdateFrequency, false)
        disableBuiltinMouse = dec(.disableBuiltinMouse, false)
        resizableAspectRatioType = dec(.resizableAspectRatioType, 0)
        resizableAspectRatioWidth = dec(.resizableAspectRatioWidth, 0)
        resizableAspectRatioHeight = dec(.resizableAspectRatioHeight, 0)
        blockSleepSpamming = dec(.blockSleepSpamming, false)
        ignoreUnityKeyboardInitializationError = dec(.ignoreUnityKeyboardInitializationError, false)
        interceptInlineSyscalls = dec(.interceptInlineSyscalls, false)
        enableAutomationBridge = dec(.enableAutomationBridge, false)
        enableNetworkRules = dec(.enableNetworkRules, false)
        networkBlockMock200 = dec(.networkBlockMock200, true)
        blockedURLPatterns = dec(.blockedURLPatterns, [])
        networkRewriteRules = dec(.networkRewriteRules, [])
        networkProxyMode = dec(.networkProxyMode, "direct")
        externalProxyProtocol = dec(.externalProxyProtocol, "http")
        externalProxyHost = dec(.externalProxyHost, "127.0.0.1")
        externalProxyPort = dec(.externalProxyPort, 8888)
        mitmPort = dec(.mitmPort, 0)
        mitmRuntimePort = dec(.mitmRuntimePort, 0)
        enableCustomCertificates = dec(.enableCustomCertificates, false)
        mitmAllHosts = dec(.mitmAllHosts, true)
        mitmHostPatterns = dec(.mitmHostPatterns, [])
        mitmAllowPinningBypass = dec(.mitmAllowPinningBypass, false)
        hideProxyFromApp = dec(.hideProxyFromApp, true)
        mitmCaptureBodies = dec(.mitmCaptureBodies, true)
        mitmAllowLoopbackMapRemote = dec(.mitmAllowLoopbackMapRemote, false)
        keymappingDisabledAt = Self.decodeFloat(from: c, forKey: .keymappingDisabledAt, default: 0)
        frameRateTarget = FrameRateTarget(rawSetting: str(.frameRateTarget)).rawValue
        reportedIOSVersion = ReportedIOSVersionMode(rawSetting: str(.reportedIOSVersion)).rawValue
        strictEmulationMode = dec(.strictEmulationMode, false)
        strictViewportOrientation = StrictViewportOrientation(rawSetting: str(.strictViewportOrientation))
        strictViewportScaleMode = StrictViewportScaleMode(rawSetting: str(.strictViewportScaleMode))
        storedHasIntrospection = dec(.storedHasIntrospection, false)
        storedHasIosFrameworks = dec(.storedHasIosFrameworks, false)
        enableRuntimeTelemetry = dec(.enableRuntimeTelemetry, true)
        allowStealthTelemetryInStrictMode = dec(.allowStealthTelemetryInStrictMode, false)
        virtualLocationEnabled = dec(.virtualLocationEnabled, false)
        virtualLocationLatitude = Self.decodeDouble(from: c, forKey: .virtualLocationLatitude, default: 37.334606)
        virtualLocationLongitude = Self.decodeDouble(from: c, forKey: .virtualLocationLongitude, default: -122.009102)
        virtualLocationAltitude = Self.decodeDouble(from: c, forKey: .virtualLocationAltitude, default: 15.0)
        virtualLocationHorizontalAccuracy = Self.decodeDouble(
            from: c, forKey: .virtualLocationHorizontalAccuracy, default: 6.5
        )
        virtualLocationSpeed = Self.decodeDouble(from: c, forKey: .virtualLocationSpeed, default: 0.0)
        virtualLocationCourse = Self.decodeDouble(from: c, forKey: .virtualLocationCourse, default: -1.0)
        virtualLocationJitterMeters = Self.decodeDouble(
            from: c, forKey: .virtualLocationJitterMeters, default: 2.5
        )
        virtualLocationCoordSystem = VirtualLocationCoordSystem(
            rawSetting: str(.virtualLocationCoordSystem)
        ).rawValue
        virtualLocationFavorites = dec(.virtualLocationFavorites, [])
        virtualCameraEnabled = dec(.virtualCameraEnabled, false)
        virtualCameraSourceType = VirtualCameraSourceType(rawSetting: str(.virtualCameraSourceType)).rawValue
        virtualCameraQRText = dec(.virtualCameraQRText, "")
        virtualCameraDetectedQRPayload = dec(.virtualCameraDetectedQRPayload, "")
        virtualCameraDetectedBarcodeType = dec(.virtualCameraDetectedBarcodeType, "org.iso.QRCode")
        virtualCameraMediaRevision = dec(.virtualCameraMediaRevision, 0)
        virtualCameraFPS = min(30, max(5, dec(.virtualCameraFPS, 15)))
        virtualCameraMirror = dec(.virtualCameraMirror, false)
        virtualCameraRotation = dec(.virtualCameraRotation, 0)
        virtualCameraPosition = VirtualCameraPositionScope(rawSetting: str(.virtualCameraPosition)).rawValue
        openWithLLDB = dec(.openWithLLDB, false)
        openLLDBWithTerminal = dec(.openLLDBWithTerminal, true)
        allowHostUserFolders = dec(.allowHostUserFolders, false)
        allowDeviceMediaEntitlements = dec(.allowDeviceMediaEntitlements, true)
        allowPersonalInfoEntitlements = dec(.allowPersonalInfoEntitlements, true)
        allowNetworkServerEntitlement = dec(.allowNetworkServerEntitlement, true)
        controllerLeftDeadzone = Self.clampDeadzone(dec(.controllerLeftDeadzone, 0.12))
        controllerRightDeadzone = Self.clampDeadzone(dec(.controllerRightDeadzone, 0.12))
        controllerTriggerThreshold = Self.clampTriggerThreshold(dec(.controllerTriggerThreshold, 0.35))
        controllerResponseCurve = dec(.controllerResponseCurve, .linear)
        controllerCameraSensitivityX = Self.clampCameraSensitivity(dec(.controllerCameraSensitivityX, 6.0))
        controllerCameraSensitivityY = Self.clampCameraSensitivity(dec(.controllerCameraSensitivityY, 6.0))
        controllerInvertCameraY = dec(.controllerInvertCameraY, false)
        controllerFrameAlignedInput = dec(.controllerFrameAlignedInput, true)
    }

    public static func clampDeadzone(_ value: Float) -> Float {
        guard value.isFinite else { return 0.12 }
        return min(max(value, 0.0), 0.45)
    }

    public static func clampTriggerThreshold(_ value: Float) -> Float {
        guard value.isFinite else { return 0.35 }
        return min(max(value, 0.05), 0.95)
    }

    public static func clampCameraSensitivity(_ value: Float) -> Float {
        guard value.isFinite else { return 6.0 }
        return min(max(value, 1.0), 24.0)
    }

    private static func decodeFloat<K: CodingKey>(
        from container: KeyedDecodingContainer<K>,
        forKey key: K,
        default defaultValue: Float
    ) -> Float {
        if let value = try? container.decodeIfPresent(Float.self, forKey: key) {
            return value
        }
        if let value = try? container.decodeIfPresent(Double.self, forKey: key) {
            return Float(value)
        }
        if let value = try? container.decodeIfPresent(Int.self, forKey: key) {
            return Float(value)
        }
        return defaultValue
    }

    private static func decodeDouble<K: CodingKey>(
        from container: KeyedDecodingContainer<K>,
        forKey key: K,
        default defaultValue: Double
    ) -> Double {
        if let value = try? container.decodeIfPresent(Double.self, forKey: key) {
            return value
        }
        if let value = try? container.decodeIfPresent(Float.self, forKey: key) {
            return Double(value)
        }
        if let value = try? container.decodeIfPresent(Int.self, forKey: key) {
            return Double(value)
        }
        return defaultValue
    }

    public var windowCompatibility: WindowCompatibilityMode {
        get {
            WindowCompatibilityMode(inverseScreenValues: inverseScreenValues, windowFixMethod: windowFixMethod)
        }
        set {
            let legacy = newValue.legacyValues
            inverseScreenValues = legacy.inverseScreenValues
            windowFixMethod = legacy.windowFixMethod
            if newValue.requiresAdaptiveResolutionOff {
                resolution = 0
            }
        }
    }

    public var frameRateTargetMode: FrameRateTarget {
        get { FrameRateTarget(rawSetting: frameRateTarget) }
        set { frameRateTarget = newValue.rawValue }
    }

    public var reportedIOSVersionMode: ReportedIOSVersionMode {
        get { ReportedIOSVersionMode(rawSetting: reportedIOSVersion) }
        set { reportedIOSVersion = newValue.rawValue }
    }

    public var effectiveIOSDeviceModel: String {
        ReportedIOSVersionMode.effectiveDeviceModel(iosDeviceModel, for: reportedIOSVersionMode)
    }

    public var strictDeviceDisplaySpec: StrictDeviceDisplaySpec {
        StrictDeviceDisplaySpec.resolve(for: effectiveIOSDeviceModel)
    }

    public var effectiveBypass: Bool {
        strictEmulationMode ? true : bypass
    }

    public var effectiveInterceptInlineSyscalls: Bool {
        strictEmulationMode ? true : interceptInlineSyscalls
    }

    public var effectiveRootWorkDir: Bool {
        strictEmulationMode ? true : rootWorkDir
    }

    public var effectiveMetalHUD: Bool {
        strictEmulationMode ? false : metalHUD
    }

    public var effectivePlayChainDebugging: Bool {
        strictEmulationMode ? false : playChainDebugging
    }

    public var effectiveNotch: Bool {
        strictEmulationMode ? false : notch
    }

    public var effectiveRuntimeTelemetry: Bool {
        enableRuntimeTelemetry && (!strictEmulationMode || allowStealthTelemetryInStrictMode)
    }

    public func effectiveHasIntrospection(_ storedHasIntrospection: Bool) -> Bool {
        strictEmulationMode ? false : storedHasIntrospection
    }

    public func effectiveHasIosFrameworks(_ storedHasIosFrameworks: Bool) -> Bool {
        strictEmulationMode ? false : storedHasIosFrameworks
    }

    public func effectiveOpenWithLLDB(_ storedOpenWithLLDB: Bool) -> Bool {
        strictEmulationMode ? false : storedOpenWithLLDB
    }

    public var effectiveAllowHostUserFolders: Bool {
        strictEmulationMode ? false : allowHostUserFolders
    }

    public var effectiveAllowDeviceMediaEntitlements: Bool {
        allowDeviceMediaEntitlements
    }

    public var effectiveAllowPersonalInfoEntitlements: Bool {
        allowPersonalInfoEntitlements
    }

    public var effectiveAllowNetworkServerEntitlement: Bool {
        allowNetworkServerEntitlement
    }

    public var effectiveCustomScaler: Double {
        strictEmulationMode ? strictDeviceDisplaySpec.nativeScale : customScaler
    }

    public var effectiveLogicalWindowSize: (width: Int, height: Int) {
        if strictEmulationMode {
            return strictDeviceDisplaySpec.logicalSize(orientation: strictViewportOrientation)
        }
        return (windowWidth, windowHeight)
    }

    public var effectiveWindowWidth: Int {
        effectiveLogicalWindowSize.width
    }

    public var effectiveWindowHeight: Int {
        effectiveLogicalWindowSize.height
    }

    public var effectiveResolution: Int {
        strictEmulationMode ? 5 : resolution
    }

    public var effectiveWindowCompatibility: WindowCompatibilityMode {
        strictEmulationMode ? .standard : windowCompatibility
    }

    public var effectiveDisplayRotation: Int {
        strictEmulationMode ? strictViewportOrientation.displayRotationTag : displayRotation
    }

    public func effectivePixelBudget(
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) -> PixelBudget {
        PixelBudget(
            width: effectiveWindowWidth,
            height: effectiveWindowHeight,
            scaler: effectiveCustomScaler,
            physicalMemoryBytes: physicalMemoryBytes
        )
    }

    public var pixelBudget: PixelBudget {
        effectivePixelBudget()
    }

    public static func normalizedDimensions(
        resolution: Int,
        aspectRatio: Int,
        customWidth: Int,
        customHeight: Int,
        autoResolution: (width: Int, height: Int) = (1920, 1080)
    ) -> (width: Int, height: Int) {
        func widthForAspect(_ ratioTag: Int, height: Int) -> Int {
            let ratio: (width: Int, height: Int)
            switch ratioTag {
            case 0: ratio = (4, 3)
            case 2: ratio = (16, 10)
            default: ratio = (16, 9)
            }
            return (height / ratio.height) * ratio.width
        }
        switch resolution {
        case 1:
            return autoResolution
        case 2:
            return (widthForAspect(aspectRatio, height: 1080), 1080)
        case 3:
            return (widthForAspect(aspectRatio, height: 1440), 1440)
        case 4:
            return (widthForAspect(aspectRatio, height: 2160), 2160)
        case 5:
            return (max(1, customWidth), max(1, customHeight))
        default:
            return (max(1, customWidth), max(1, customHeight))
        }
    }

    public static func normalizedResizableAspectRatio(
        type: Int,
        customWidth: Int,
        customHeight: Int
    ) -> (width: Int, height: Int) {
        switch type {
        case 0:
            return (0, 0)
        case 1:
            return (max(1, customWidth), max(1, customHeight))
        case 2:
            return (4, 3)
        case 3:
            return (16, 9)
        case 4:
            return (16, 10)
        default:
            return (16, 9)
        }
    }

    public mutating func normalizeDisplaySettings(
        previous: AppSettingsData? = nil,
        autoResolution: (width: Int, height: Int)? = nil
    ) {
        guard !strictEmulationMode else { return }

        let resolutionChanged = previous == nil || resolution != previous?.resolution
        let aspectRatioChanged = previous == nil || aspectRatio != previous?.aspectRatio
        let sizeExplicitlyChanged = previous != nil && (
            windowWidth != previous?.windowWidth || windowHeight != previous?.windowHeight
        )
        if (resolutionChanged || aspectRatioChanged) && !sizeExplicitlyChanged {
            switch resolution {
            case 1:
                if let autoResolution {
                    windowWidth = autoResolution.width
                    windowHeight = autoResolution.height
                }
            case 2, 3, 4:
                let dims = Self.normalizedDimensions(
                    resolution: resolution,
                    aspectRatio: aspectRatio,
                    customWidth: windowWidth,
                    customHeight: windowHeight
                )
                windowWidth = dims.width
                windowHeight = dims.height
            case 5:
                windowWidth = max(1, windowWidth)
                windowHeight = max(1, windowHeight)
            default:
                break
            }
        } else if resolution == 5 {
            windowWidth = max(1, windowWidth)
            windowHeight = max(1, windowHeight)
        }

        let resizableTypeChanged = previous == nil || resizableAspectRatioType != previous?.resizableAspectRatioType
        if resizableTypeChanged {
            let pair = Self.normalizedResizableAspectRatio(
                type: resizableAspectRatioType,
                customWidth: resizableAspectRatioWidth,
                customHeight: resizableAspectRatioHeight
            )
            resizableAspectRatioWidth = pair.width
            resizableAspectRatioHeight = pair.height
        } else if resizableAspectRatioType == 0 {
            resizableAspectRatioWidth = 0
            resizableAspectRatioHeight = 0
        }
    }

    public func restartRequiredChanges(comparedTo snapshot: AppSettingsData) -> [PlayCoverRestartField] {
        var changed: [PlayCoverRestartField] = []
        func add(_ field: PlayCoverRestartField, if differ: Bool) {
            if differ { changed.append(field) }
        }
        let eitherStrict = strictEmulationMode || snapshot.strictEmulationMode
        let neitherStrict = !strictEmulationMode && !snapshot.strictEmulationMode
        add(.iosDeviceModel, if: iosDeviceModel != snapshot.iosDeviceModel)
        add(.resolution, if: effectiveResolution != snapshot.effectiveResolution)
        add(.strictEmulationMode, if: strictEmulationMode != snapshot.strictEmulationMode)
        if eitherStrict {
            add(.strictViewportOrientation, if: strictViewportOrientation != snapshot.strictViewportOrientation)
            add(.strictViewportScaleMode, if: strictViewportScaleMode != snapshot.strictViewportScaleMode)
        }
        add(.windowSize, if: effectiveWindowWidth != snapshot.effectiveWindowWidth ||
            effectiveWindowHeight != snapshot.effectiveWindowHeight ||
            (neitherStrict && (
                resizableAspectRatioType != snapshot.resizableAspectRatioType ||
                resizableAspectRatioWidth != snapshot.resizableAspectRatioWidth ||
                resizableAspectRatioHeight != snapshot.resizableAspectRatioHeight
            )))
        add(.aspectRatio, if: neitherStrict && aspectRatio != snapshot.aspectRatio)
        add(.customScaler, if: effectiveCustomScaler != snapshot.effectiveCustomScaler)
        add(.windowCompatibility, if: effectiveWindowCompatibility != snapshot.effectiveWindowCompatibility)
        add(.frameRateTarget, if: frameRateTargetMode != snapshot.frameRateTargetMode)
        add(.reportedIOSVersion, if: reportedIOSVersionMode != snapshot.reportedIOSVersionMode)
        add(.notch, if: effectiveNotch != snapshot.effectiveNotch)
        add(.bypass, if: effectiveBypass != snapshot.effectiveBypass)
        add(.playChain, if: playChain != snapshot.playChain)
        add(.playChainDebugging, if: effectivePlayChainDebugging != snapshot.effectivePlayChainDebugging)
        add(.metalHUD, if: effectiveMetalHUD != snapshot.effectiveMetalHUD)
        add(.injectIntrospection, if: effectiveHasIntrospection(storedHasIntrospection)
            != snapshot.effectiveHasIntrospection(snapshot.storedHasIntrospection))
        add(.injectIosFrameworks, if: effectiveHasIosFrameworks(storedHasIosFrameworks)
            != snapshot.effectiveHasIosFrameworks(snapshot.storedHasIosFrameworks))
        add(.rootWorkDir, if: effectiveRootWorkDir != snapshot.effectiveRootWorkDir)
        add(.hideTitleBar, if: hideTitleBar != snapshot.hideTitleBar)
        add(.floatingWindow, if: floatingWindow != snapshot.floatingWindow)
        add(.enableNetworkRules, if: enableNetworkRules != snapshot.enableNetworkRules)
        add(.blockedURLPatterns, if: blockedURLPatterns != snapshot.blockedURLPatterns)
        add(.networkProxy, if: networkProxyMode != snapshot.networkProxyMode ||
            externalProxyProtocol != snapshot.externalProxyProtocol ||
            externalProxyHost != snapshot.externalProxyHost ||
            externalProxyPort != snapshot.externalProxyPort ||
            mitmPort != snapshot.mitmPort)
        add(.enableCustomCertificates, if: enableCustomCertificates != snapshot.enableCustomCertificates)
        add(.mitmAllowPinningBypass, if: mitmAllowPinningBypass != snapshot.mitmAllowPinningBypass)
        add(.hideProxyFromApp, if: hideProxyFromApp != snapshot.hideProxyFromApp)
        add(.keymapping, if: keymapping != snapshot.keymapping || rightClickLongPress != snapshot.rightClickLongPress ||
            controllerLeftDeadzone != snapshot.controllerLeftDeadzone ||
            controllerRightDeadzone != snapshot.controllerRightDeadzone ||
            controllerTriggerThreshold != snapshot.controllerTriggerThreshold ||
            controllerResponseCurve != snapshot.controllerResponseCurve ||
            controllerCameraSensitivityX != snapshot.controllerCameraSensitivityX ||
            controllerCameraSensitivityY != snapshot.controllerCameraSensitivityY ||
            controllerInvertCameraY != snapshot.controllerInvertCameraY ||
            controllerFrameAlignedInput != snapshot.controllerFrameAlignedInput)
        add(.disableBuiltinMouse, if: disableBuiltinMouse != snapshot.disableBuiltinMouse)
        add(.blockSleepSpamming, if: blockSleepSpamming != snapshot.blockSleepSpamming)
        add(.ignoreUnityKeyboardInitializationError,
            if: ignoreUnityKeyboardInitializationError != snapshot.ignoreUnityKeyboardInitializationError)
        add(.interceptInlineSyscalls, if: effectiveInterceptInlineSyscalls != snapshot.effectiveInterceptInlineSyscalls)
        add(.enableAutomationBridge, if: enableAutomationBridge != snapshot.enableAutomationBridge)
        add(.runtimeTelemetry, if: effectiveRuntimeTelemetry != snapshot.effectiveRuntimeTelemetry)
        add(.sandboxPermissions, if: effectiveAllowHostUserFolders != snapshot.effectiveAllowHostUserFolders ||
            effectiveAllowDeviceMediaEntitlements != snapshot.effectiveAllowDeviceMediaEntitlements ||
            effectiveAllowPersonalInfoEntitlements != snapshot.effectiveAllowPersonalInfoEntitlements ||
            effectiveAllowNetworkServerEntitlement != snapshot.effectiveAllowNetworkServerEntitlement)
        return changed
    }

    public var hasConfiguredNetworkRules: Bool {
        enableNetworkRules
            || !blockedURLPatterns.isEmpty
            || !networkRewriteRules.isEmpty
            || networkProxyMode != "direct"
            || enableCustomCertificates
            || !mitmHostPatterns.isEmpty
    }

    public mutating func copyNetworkConfig(from other: AppSettingsData) {
        enableNetworkRules = other.enableNetworkRules
        networkBlockMock200 = other.networkBlockMock200
        blockedURLPatterns = other.blockedURLPatterns
        networkRewriteRules = other.networkRewriteRules
        networkProxyMode = other.networkProxyMode
        externalProxyProtocol = other.externalProxyProtocol
        externalProxyHost = other.externalProxyHost
        externalProxyPort = other.externalProxyPort
        mitmPort = other.mitmPort
        enableCustomCertificates = other.enableCustomCertificates
        mitmAllHosts = other.mitmAllHosts
        mitmHostPatterns = other.mitmHostPatterns
        mitmAllowPinningBypass = other.mitmAllowPinningBypass
        hideProxyFromApp = other.hideProxyFromApp
        mitmCaptureBodies = other.mitmCaptureBodies
        mitmAllowLoopbackMapRemote = other.mitmAllowLoopbackMapRemote
    }

    public mutating func resetNetworkConfig() {
        copyNetworkConfig(from: AppSettingsData())
        mitmRuntimePort = 0
    }
}
