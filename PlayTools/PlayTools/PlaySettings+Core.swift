//
//  PlaySettings+Core.swift
//  PlayTools
//

import CoreGraphics
import Darwin
import Foundation
import ObjectiveC
import Security
import Synchronization

@_silgen_name("pt_infer_host_apple_gpu_family")
private func pt_infer_host_apple_gpu_family() -> Int32

/// Thread-safe unfair lock wrapper backed by `Synchronization.Mutex`.
public final class PTUnfairLock: Sendable {
    private let mutex = Mutex<Void>(())

    public init() {}

    @inline(__always)
    public func withLock<T>(_ body: () throws -> T) rethrows -> T {
        try mutex.withLock { _ in try body() }
    }
}

@objc public final class PlaySettings: NSObject, @unchecked Sendable {
    @objc public static let shared = PlaySettings()

    @objc public let bundleIdentifier: String
    @objc public let settingsUrl: URL
    public let keymappingStateUrl: URL

    private let stateLock = PTUnfairLock()
    private let persistenceLock = PTUnfairLock()
    private let configured: AppSettingsData
    private var _settingsData: AppSettingsData

    var settingsData: AppSettingsData {
        get { stateLock.withLock { _settingsData } }
        set { stateLock.withLock { _settingsData = newValue } }
    }

    nonisolated(unsafe) private static let internalOverlayTagObject = NSObject()

    @objc(pm_internalOverlayTagKeyAddress)
    public static var internalOverlayTagKeyAddress: UInt {
        UInt(bitPattern: Unmanaged.passUnretained(internalOverlayTagObject).toOpaque())
    }

    @objc(pm_registerSwizzledIMP:originalIMP:)
    public static func registerSwizzledIMP(_ hookIMP: UInt, originalIMP: UInt) {
        let selector = NSSelectorFromString("registerSwizzledIMP:originalIMP:")
        guard let cls = NSClassFromString("PTFakeMetaTouch"),
              let method = class_getClassMethod(cls, selector) else {
            return
        }
        typealias RegisterFn = @convention(c) (AnyClass, Selector, UInt, UInt) -> Void
        let fn = unsafeBitCast(method_getImplementation(method), to: RegisterFn.self)
        fn(cls, selector, hookIMP, originalIMP)
    }

    @objc(pm_markGracefulTermination)
    public static func markGracefulTermination() {
        PTSafeMode.shared.markGracefulTermination()
    }

    @objc public static func resolveHostUserRoot() -> String {
        PTHostSettingsLocator.resolveHostUserRoot(fallbackToUsersUsername: true)
    }

    static func resolveSettingsURL(bundleIdentifier: String) -> URL {
        PTHostSettingsLocator.resolveSettingsURL(bundleIdentifier: bundleIdentifier, fallbackToUsersUsername: true)
    }

    static func resolveKeymappingStateURL(bundleIdentifier: String) -> URL {
        if let cfHomePtr = getenv("CFFIXED_USER_HOME"),
           let cfHome = String(validatingCString: cfHomePtr),
           cfHome.hasPrefix("/") {
            return URL(fileURLWithPath: cfHome, isDirectory: true)
                .appendingPathComponent("Library", isDirectory: true)
                .appendingPathComponent("Application Support", isDirectory: true)
                .appendingPathComponent("pm_keymapping_state.plist")
        }
        let baseDir: URL
        if let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first {
            baseDir = appSupport
        } else {
            baseDir = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                .appendingPathComponent("Library", isDirectory: true)
                .appendingPathComponent("Application Support", isDirectory: true)
        }
        let sanitized = bundleIdentifier
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "_")
        let filename = sanitized.isEmpty
            ? "pm_keymapping_state.plist"
            : "pm_keymapping_state_\(sanitized).plist"
        return baseDir.appendingPathComponent(filename)
    }

    convenience override init() {
        let bundleID = Bundle.main.infoDictionary?["CFBundleIdentifier"] as? String ?? ""
        self.init(
            settingsURL: Self.resolveSettingsURL(bundleIdentifier: bundleID),
            bundleIdentifier: bundleID
        )
    }

    init(
        settingsURL: URL,
        bundleIdentifier: String = "",
        keymappingStateURL: URL? = nil,
        hostAppleGPUFamilyOverride: Int32? = nil
    ) {
        self.bundleIdentifier = bundleIdentifier
        self.settingsUrl = settingsURL
        self.keymappingStateUrl = keymappingStateURL
            ?? Self.resolveKeymappingStateURL(bundleIdentifier: bundleIdentifier)

        var decoded: AppSettingsData
        if let data = try? Data(contentsOf: settingsURL),
           let parsed = try? PropertyListDecoder().decode(AppSettingsData.self, from: data) {
            decoded = parsed
        } else {
            var defaults = AppSettingsData()
            defaults.bundleIdentifier = bundleIdentifier
            decoded = defaults
        }
        let shouldUseKeymappingState: Bool
        if let stateAttrs = try? FileManager.default.attributesOfItem(atPath: self.keymappingStateUrl.path),
           let stateMTime = stateAttrs[.modificationDate] as? Date {
            if let settingsAttrs = try? FileManager.default.attributesOfItem(atPath: settingsURL.path),
               let settingsMTime = settingsAttrs[.modificationDate] as? Date {
                shouldUseKeymappingState = stateMTime >= settingsMTime
            } else {
                shouldUseKeymappingState = true
            }
        } else {
            shouldUseKeymappingState = false
        }
        if shouldUseKeymappingState,
           let stateData = try? Data(contentsOf: self.keymappingStateUrl),
           let stateDict = (try? PropertyListSerialization.propertyList(
               from: stateData, options: [], format: nil
           )) as? [String: Any],
           let savedAt = stateDict["keymappingDisabledAt"] as? NSNumber {
            decoded.keymappingDisabledAt = savedAt.floatValue
        }

        let normalizedIOSVersion = PTWindowGeometryMath.StrictDeviceDisplaySpec.normalizedReportedIOSVersion(
            decoded.reportedIOSVersion
        )
        let trimmedModel = decoded.iosDeviceModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseDeviceModel = trimmedModel.isEmpty ? "iPad13,8" : trimmedModel
        var snapshot = decoded
        snapshot.iosDeviceModel = baseDeviceModel
        snapshot.frameRateTarget = FrameRateTarget(rawSetting: decoded.frameRateTarget).rawValue
        snapshot.reportedIOSVersion = normalizedIOSVersion
        self.configured = snapshot
        self._settingsData = decoded
        self.discordActivity = decoded.discordActivity
        self.keymapping = decoded.keymapping
        self.sensitivity = decoded.sensitivity / 100
        self._windowSizeHeight = CGFloat(decoded.windowHeight)
        self._windowSizeWidth = CGFloat(decoded.windowWidth)
        let effectiveBypass = !PTSafeMode.isActive && (decoded.strictEmulationMode || decoded.bypass)
        let hostGPUFamily: Int32 = effectiveBypass
            ? (hostAppleGPUFamilyOverride ?? pt_infer_host_apple_gpu_family())
            : 0
        self.coercedDeviceModel = PTWindowGeometryMath.StrictDeviceDisplaySpec.effectiveModel(
            for: baseDeviceModel,
            normalizedReportedIOSVersion: normalizedIOSVersion,
            hostAppleGPUFamily: hostGPUFamily > 0 ? hostGPUFamily : nil
        )
        self.playChain = decoded.playChain
        self.noKMOnInput = decoded.noKMOnInput
        self.enableScrollWheel = decoded.enableScrollWheel
        self.rightClickLongPress = decoded.rightClickLongPress
        self.hideTitleBar = decoded.hideTitleBar
        self.floatingWindow = decoded.floatingWindow
        self.quitOnWindowClose = decoded.quitOnWindowClose
        self.checkMicPermissionSync = decoded.checkMicPermissionSync
        self.limitMotionUpdateFrequency = decoded.limitMotionUpdateFrequency
        self.disableBuiltinMouse = decoded.disableBuiltinMouse
        self.blockSleepSpamming = decoded.blockSleepSpamming
        self.ignoreUnityKeyboardInitializationError = decoded.ignoreUnityKeyboardInitializationError
        self.controllerLeftDeadzone = AppSettingsData.clampDeadzone(decoded.controllerLeftDeadzone)
        self.controllerRightDeadzone = AppSettingsData.clampDeadzone(decoded.controllerRightDeadzone)
        self.controllerTriggerThreshold = AppSettingsData.clampTriggerThreshold(
            decoded.controllerTriggerThreshold
        )
        self.controllerResponseCurve = decoded.controllerResponseCurve.rawValue
        self.controllerCameraSensitivityX = AppSettingsData.clampCameraSensitivity(
            decoded.controllerCameraSensitivityX
        )
        self.controllerCameraSensitivityY = AppSettingsData.clampCameraSensitivity(
            decoded.controllerCameraSensitivityY
        )
        self.controllerInvertCameraY = decoded.controllerInvertCameraY
        self.controllerFrameAlignedInput = decoded.controllerFrameAlignedInput

        super.init()
    }

    let discordActivity: DiscordActivity

    @objc public var discordActivityEnabled: Bool {
        guard !PTSafeMode.isActive, !isStrictEmulationActive, !bypass else {
            return false
        }
        return discordActivity.enable
    }

    @objc public let keymapping: Bool

    @objc public var notch: Bool {
        isStrictEmulationActive ? false : configured.notch
    }

    @objc public let sensitivity: Float
    @objc public let controllerLeftDeadzone: Float
    @objc public let controllerRightDeadzone: Float
    @objc public let controllerTriggerThreshold: Float
    @objc public let controllerResponseCurve: Int
    @objc public let controllerCameraSensitivityX: Float
    @objc public let controllerCameraSensitivityY: Float
    @objc public let controllerInvertCameraY: Bool
    @objc public let controllerFrameAlignedInput: Bool

    @objc public var bypass: Bool {
        isStrictEmulationActive ? true : configured.bypass
    }

    private var _windowSizeHeight: CGFloat
    @objc public var windowSizeHeight: CGFloat {
        get {
            if isStrictEmulationActive {
                return strictLogicalSize.height
            }
            return stateLock.withLock { _windowSizeHeight }
        }
        set { stateLock.withLock { _windowSizeHeight = newValue } }
    }

    private var _windowSizeWidth: CGFloat
    @objc public var windowSizeWidth: CGFloat {
        get {
            if isStrictEmulationActive {
                return strictLogicalSize.width
            }
            return stateLock.withLock { _windowSizeWidth }
        }
        set { stateLock.withLock { _windowSizeWidth = newValue } }
    }

    @objc public var inverseScreenValues: Bool {
        (PTSafeMode.isActive || configured.strictEmulationMode) ? false : configured.inverseScreenValues
    }

    @objc public var interceptInlineSyscalls: Bool {
        if PTSafeMode.isActive {
            return false
        }
        return configured.strictEmulationMode ? true : configured.interceptInlineSyscalls
    }

    @objc public var adaptiveDisplay: Bool {
        isStrictEmulationActive ? true : (configured.resolution != 0)
    }

    @objc public var resizableWindow: Bool {
        isStrictEmulationActive ? false : (configured.resolution == 6)
    }

    @objc public var effectiveRuntimeTelemetry: Bool {
        if PTSafeMode.isActive {
            return false
        }
        return configured.enableRuntimeTelemetry
            && (!configured.strictEmulationMode || configured.allowStealthTelemetryInStrictMode)
    }

    private var isStrictEmulationActive: Bool {
        !PTSafeMode.isActive && configured.strictEmulationMode
    }

    private var strictDisplaySpec: PTWindowGeometryMath.StrictDeviceDisplaySpec {
        PTWindowGeometryMath.StrictDeviceDisplaySpec.resolve(forModel: coercedDeviceModel)
    }

    private var strictLogicalSize: CGSize {
        strictDisplaySpec.logicalSize(orientation: configured.strictViewportOrientation.rawValue)
    }

    @objc public var strictEmulationMode: Bool {
        isStrictEmulationActive
    }

    @objc public var rawConfiguredStrictEmulationMode: Bool {
        configured.strictEmulationMode
    }

    @objc public var strictViewportOrientation: NSString {
        configured.strictViewportOrientation.rawValue as NSString
    }

    @objc public var strictViewportScaleMode: NSString {
        configured.strictViewportScaleMode.rawValue as NSString
    }

    @objc public var isStrictPortraitOrientation: Bool {
        configured.strictViewportOrientation == .portrait
    }

    private let coercedDeviceModel: String

    @objc public var rawConfiguredDeviceModel: NSString {
        configured.iosDeviceModel as NSString
    }

    @objc public var deviceModel: NSString {
        (PTSafeMode.isActive ? configured.iosDeviceModel : coercedDeviceModel) as NSString
    }

    @objc public var oemID: NSString {
        let model = PTSafeMode.isActive ? configured.iosDeviceModel : coercedDeviceModel
        return StrictDeviceDisplaySpec.oemID(for: model) as NSString
    }

    @objc public var keymappingDisabledAt: Float {
        get {
            stateLock.withLock { _settingsData.keymappingDisabledAt }
        }
        set {
            stateLock.withLock {
                _settingsData.keymappingDisabledAt = newValue
            }
            saveKeymappingDisabledAt(newValue)
        }
    }

    private func saveKeymappingDisabledAt(_ value: Float) {
        persistenceLock.withLock {
            let stateURL = keymappingStateUrl
            let parentDir = stateURL.deletingLastPathComponent()
            let plistDict: [String: Any] = ["keymappingDisabledAt": NSNumber(value: value)]
            guard let outData = try? PropertyListSerialization.data(
                fromPropertyList: plistDict, format: .xml, options: 0
            ) else {
                return
            }

            do {
                if !FileManager.default.fileExists(atPath: parentDir.path) {
                    try FileManager.default.createDirectory(
                        at: parentDir,
                        withIntermediateDirectories: true
                    )
                }
                let tmpURL = stateURL.appendingPathExtension("tmp")
                try outData.write(to: tmpURL, options: [])
                if Darwin.rename(tmpURL.path, stateURL.path) != 0 {
                    try? FileManager.default.removeItem(at: tmpURL)
                    try outData.write(to: stateURL, options: [])
                }
            } catch {
                // Best-effort persistence inside guest app container
            }
        }
    }

    @objc public let playChain: Bool

    @objc public var playChainDebugging: Bool {
        isStrictEmulationActive ? false : configured.playChainDebugging
    }

    @objc public var metalHUD: Bool {
        isStrictEmulationActive ? false : configured.metalHUD
    }

    @objc public var windowFixMethod: Int {
        (PTSafeMode.isActive || configured.strictEmulationMode) ? 0 : configured.windowFixMethod
    }

    @objc public var customScaler: Double {
        if PTSafeMode.isActive {
            return 1.0
        }
        if configured.strictEmulationMode {
            return strictDisplaySpec.nativeScale
        }
        return configured.customScaler
    }

    @objc public var frameRateTarget: NSString {
        (PTSafeMode.isActive ? "adaptive" : configured.frameRateTarget) as NSString
    }

    @objc public var targetFrameRateHz: Int {
        guard !PTSafeMode.isActive else { return 0 }
        return FrameRateTarget(rawSetting: configured.frameRateTarget).targetHz ?? 0
    }

    @objc public var reportedIOSVersion: NSString {
        (PTSafeMode.isActive ? "automatic" : configured.reportedIOSVersion) as NSString
    }

    @objc public var rootWorkDir: Bool {
        isStrictEmulationActive ? true : configured.rootWorkDir
    }

    @objc public let noKMOnInput: Bool

    @objc public let enableScrollWheel: Bool

    @objc public let rightClickLongPress: Bool

    @objc public let hideTitleBar: Bool

    @objc public let floatingWindow: Bool

    @objc public let quitOnWindowClose: Bool

    @objc public func currentQuitOnWindowClose() -> Bool {
        if let data = try? Data(contentsOf: settingsUrl),
           let parsed = try? PropertyListDecoder().decode(AppSettingsData.self, from: data) {
            return parsed.quitOnWindowClose
        }
        return quitOnWindowClose
    }

    @objc public var hasUserConfiguredDisplayRotation: Bool {
        configured.displayRotation != 0
    }
    @objc public var displayRotation: Int {
        if isStrictEmulationActive {
            return configured.strictViewportOrientation == .portrait ? 1 : 0
        }
        return configured.displayRotation
    }

    @objc public let checkMicPermissionSync: Bool

    @objc public let limitMotionUpdateFrequency: Bool

    @objc public let disableBuiltinMouse: Bool

    @objc public let blockSleepSpamming: Bool

    @objc public let ignoreUnityKeyboardInitializationError: Bool
}

public struct PTFrameRateRangeValues: Equatable {
    public let minimum: Float
    public let maximum: Float
    public let preferred: Float

    public init(minimum: Float, maximum: Float, preferred: Float) {
        self.minimum = minimum
        self.maximum = maximum
        self.preferred = preferred
    }

    public func clamped(toMaxHz maxHz: Int) -> PTFrameRateRangeValues {
        guard maxHz > 0 else { return self }
        let cap = Float(maxHz)
        let clippedMax = (!maximum.isFinite || maximum <= 0) ? cap : min(maximum, cap)
        let clippedMin = (!minimum.isFinite || minimum <= 0) ? clippedMax : min(minimum, clippedMax)
        let clippedPref = (!preferred.isFinite || preferred <= 0)
            ? clippedMax
            : min(max(preferred, clippedMin), clippedMax)
        return PTFrameRateRangeValues(minimum: clippedMin, maximum: clippedMax, preferred: clippedPref)
    }

    public static func clampedLegacyFPS(_ requestedFPS: Int, maxHz: Int) -> Int {
        guard maxHz > 0 else { return requestedFPS }
        if requestedFPS <= 0 {
            return maxHz
        }
        return min(requestedFPS, maxHz)
    }
}

public enum PTPlayChainPersistentRef {
    public static let iosBinaryLength = 12
    public static let binaryLength = 12
    public static let legacyBinaryLength = 20
    private static let binaryHeader: [UInt8] = [0x8A, 0x9F, 0xC4]
    private static let legacyPrefix = "PCPR1:"

    private static let iosTagToTable: [String: String] = [
        kSecClassGenericPassword as String: kSecClassGenericPassword as String,
        kSecClassInternetPassword as String: kSecClassInternetPassword as String,
        kSecClassCertificate as String: kSecClassCertificate as String,
        kSecClassKey as String: kSecClassKey as String,
        kSecClassIdentity as String: kSecClassIdentity as String
    ]

    private static let tableToTag: [String: UInt8] = [
        kSecClassGenericPassword as String: 0x91,
        kSecClassInternetPassword as String: 0x92,
        kSecClassCertificate as String: 0x93,
        kSecClassKey as String: 0x94,
        kSecClassIdentity as String: 0x95
    ]

    private static let tagToTable: [UInt8: String] = [
        0x91: kSecClassGenericPassword as String,
        0x92: kSecClassInternetPassword as String,
        0x93: kSecClassCertificate as String,
        0x94: kSecClassKey as String,
        0x95: kSecClassIdentity as String
    ]

    private static let synthIdentityBit: Int64 = 1 << 62

    private static func decodeIOSRowID(from data: Data) -> Int64? {
        guard data.count == iosBinaryLength else { return nil }
        let base = data.startIndex
        var rawLE: Int64 = 0
        _ = withUnsafeMutableBytes(of: &rawLE) { dst in
            data[(base + 4)..<(base + iosBinaryLength)].copyBytes(to: dst)
        }
        let rowID = Int64(littleEndian: rawLE)
        return rowID > 0 ? rowID : nil
    }

    public static func encodeSynthesizedIdentity(certRowID: Int64, keyRowID: Int64) -> Data {
        let maskedCert = (certRowID > 0 ? certRowID : 1) & 0x7FFF_FFFF
        let maskedKey = (keyRowID > 0 ? keyRowID : 1) & 0x7FFF_FFFF
        let packed = synthIdentityBit | (maskedCert << 31) | maskedKey
        return encode(tableName: kSecClassIdentity as String, rowID: packed)
    }

    public static func decodeSynthesizedIdentityRowIDs(from data: Data) -> (certRowID: Int64, keyRowID: Int64)? {
        guard data.count == iosBinaryLength else { return nil }
        let base = data.startIndex
        guard let prefix = String(bytes: data[base..<(base + 4)], encoding: .ascii),
              prefix == (kSecClassIdentity as String),
              let rawRowID = decodeIOSRowID(from: data),
              (rawRowID & synthIdentityBit) != 0 else {
            return nil
        }
        let certRowID = (rawRowID >> 31) & 0x7FFF_FFFF
        let keyRowID = rawRowID & 0x7FFF_FFFF
        guard certRowID > 0, keyRowID > 0 else { return nil }
        return (certRowID, keyRowID)
    }

    public static func encode(tableName: String, rowID: Int64 = 1) -> Data {
        let effectiveRowID = rowID > 0 ? rowID : 1
        let tagUTF8 = Array(tableName.utf8)
        if iosTagToTable[tableName] != nil && tagUTF8.count == 4 {
            var bytes = [UInt8]()
            bytes.reserveCapacity(iosBinaryLength)
            bytes.append(contentsOf: tagUTF8)
            var leRowID = effectiveRowID.littleEndian
            withUnsafeBytes(of: &leRowID) { buf in
                bytes.append(contentsOf: buf)
            }
            return Data(bytes)
        }
        var bytes = [UInt8]()
        bytes.reserveCapacity(legacyBinaryLength)
        bytes.append(contentsOf: binaryHeader)
        bytes.append(tableToTag[tableName] ?? 0x90)
        var leRowID = effectiveRowID.littleEndian
        withUnsafeBytes(of: &leRowID) { buf in
            bytes.append(contentsOf: buf)
        }
        bytes.append(contentsOf: [UInt8](repeating: 0, count: 8))
        return Data(bytes)
    }

    public static func decodeTableName(from data: Data) -> String? {
        if data.count == iosBinaryLength {
            let base = data.startIndex
            if let prefix = String(bytes: data[base..<(base + 4)], encoding: .ascii),
               let table = iosTagToTable[prefix],
               decodeIOSRowID(from: data) != nil {
                return table
            }
        }
        if data.count == legacyBinaryLength {
            let base = data.startIndex
            if data[base] == binaryHeader[0],
               data[base + 1] == binaryHeader[1],
               data[base + 2] == binaryHeader[2] {
                return tagToTable[data[base + 3]]
            }
        }
        if let legacyStr = String(data: data, encoding: .utf8), legacyStr.hasPrefix(legacyPrefix) {
            let tail = legacyStr.dropFirst(legacyPrefix.count)
            if let colonIndex = tail.firstIndex(of: ":") {
                let parsed = String(tail[..<colonIndex])
                if tableToTag[parsed] != nil {
                    return parsed
                }
            }
        }
        return nil
    }

    public static func isPersistentRef(_ data: Data) -> Bool {
        if decodeTableName(from: data) != nil {
            return true
        }
        if data.count == legacyBinaryLength {
            let base = data.startIndex
            if data[base] == binaryHeader[0],
               data[base + 1] == binaryHeader[1],
               data[base + 2] == binaryHeader[2],
               (data[base + 3] & 0xF0) == 0x90 {
                return true
            }
        }
        if let legacyStr = String(data: data, encoding: .utf8), legacyStr.hasPrefix(legacyPrefix) {
            return true
        }
        return false
    }
}

public enum PTPlayChainAccessGroupPolicy {
    private static func extractStringValues(from raw: Any?) -> [String] {
        if let arr = raw as? [String] { return arr }
        if let arr = raw as? [Any] { return arr.compactMap { $0 as? String } }
        if let single = raw as? String { return [single] }
        return []
    }

    private static func isValidApplicationGroup(_ group: String) -> Bool {
        guard group.hasPrefix("group."), group.count > "group.".count,
              !group.contains("/"), !group.contains(".."), !group.contains("*"),
              !group.contains("\0"), !group.contains("\n"), !group.contains("\r") else {
            return false
        }
        return !group.contains(where: { $0.isWhitespace })
    }

    public static func expandAccessGroupPatterns(
        fromEntitlements entitlements: [String: Any]?,
        teamID: String,
        bundleID: String
    ) -> [String] {
        let cleanTeam = teamID.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanBundle = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        var ordered = [String]()
        var seen = Set<String>()

        func appendUnique(_ candidate: String) {
            if seen.insert(candidate).inserted {
                ordered.append(candidate)
            }
        }

        func appendExpanded(_ raw: String) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            var expanded = trimmed
            var preserveFakeTeamOriginal = false
            if !cleanTeam.isEmpty {
                expanded = expanded
                    .replacingOccurrences(of: "$(AppIdentifierPrefix)", with: "\(cleanTeam).")
                    .replacingOccurrences(of: "$(TeamIdentifierPrefix)", with: "\(cleanTeam).")
                if expanded.hasPrefix("FAKETEAMID.") {
                    let suffix = expanded.dropFirst("FAKETEAMID.".count)
                    guard !suffix.isEmpty else { return }
                    expanded = "\(cleanTeam).\(suffix)"
                    preserveFakeTeamOriginal = true
                }
            }
            appendUnique(expanded)
            if preserveFakeTeamOriginal {
                appendUnique(trimmed)
            }
        }

        for item in extractStringValues(from: entitlements?["keychain-access-groups"]) {
            appendExpanded(item)
        }
        for appID in extractStringValues(from: entitlements?["application-identifier"]) {
            appendExpanded(appID)
        }
        if !cleanTeam.isEmpty, !cleanBundle.isEmpty {
            appendExpanded("\(cleanTeam).\(cleanBundle)")
        }
        for rawGroup in extractStringValues(from: entitlements?["com.apple.security.application-groups"]) {
            let trimmed = rawGroup.trimmingCharacters(in: .whitespacesAndNewlines)
            if isValidApplicationGroup(trimmed) {
                appendUnique(trimmed)
            }
        }
        return ordered
    }

    public static func defaultAccessGroup(fromAllowedPatterns allowedPatterns: [String]) -> String? {
        for rawPattern in allowedPatterns {
            let trimmed = rawPattern.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.hasSuffix(".*"), !trimmed.contains("*") else {
                continue
            }
            return trimmed
        }
        return nil
    }

    public static func validate(
        requestedGroup: Any?,
        allowedPatterns: [String],
        isReadOnlyQuery: Bool
    ) -> OSStatus {
        guard let requestedGroup else { return errSecSuccess }
        guard let group = requestedGroup as? String else { return errSecParam }
        if group.isEmpty { return errSecMissingEntitlement }
        if isReadOnlyQuery && group == (kSecAttrAccessGroupToken as String) { return errSecSuccess }
        for rawPattern in allowedPatterns {
            let pattern = rawPattern.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !pattern.isEmpty else { continue }
            if pattern == group { return errSecSuccess }
            if pattern.hasSuffix(".*") {
                let prefix = String(pattern.dropLast(1))
                if group.hasPrefix(prefix), group.count > prefix.count { return errSecSuccess }
            }
        }
        return errSecMissingEntitlement
    }
}

public enum PTPlayChainKeyUpdatePolicy {
    public static func isUpdatableColumn(_ column: String, internalTokenIDColumn: String) -> Bool {
        column != internalTokenIDColumn
            && column != (kSecValuePersistentRef as String)
            && column != (kSecAttrCreationDate as String)
    }
}

public struct PTStrictViewportFocusKey: Equatable, Sendable {
    public let sceneID: ObjectIdentifier?
    public let deviceModel: String
    public let scaleMode: String
    public let targetSize: CGSize
    public let screenFrame: CGRect

    public init(
        sceneID: ObjectIdentifier?,
        deviceModel: String,
        scaleMode: String,
        targetSize: CGSize,
        screenFrame: CGRect
    ) {
        self.sceneID = sceneID
        self.deviceModel = deviceModel
        self.scaleMode = scaleMode
        self.targetSize = targetSize
        self.screenFrame = screenFrame
    }
}

public enum PTStrictViewportFocusPolicy {
    public static func shouldApplyContentSizeOnFocus(
        isStrictEmulationMode: Bool,
        lastAppliedFitScreenKey: PTStrictViewportFocusKey?,
        currentKey: PTStrictViewportFocusKey
    ) -> (shouldApply: Bool, nextAppliedFitScreenKey: PTStrictViewportFocusKey?) {
        guard isStrictEmulationMode,
              PTWindowGeometryMath.normalizedStrictScaleMode(currentKey.scaleMode) == "fitScreen" else {
            return (true, nil)
        }
        if lastAppliedFitScreenKey == currentKey {
            return (false, lastAppliedFitScreenKey)
        }
        return (true, currentKey)
    }
}

public enum PTPlayChainMutationFilterPolicy {
    public static func shouldRejectMutation(
        droppedNonMetaFilterKey: Bool,
        hasEffectiveFilter: Bool,
        hasExplicitSecClass: Bool
    ) -> Bool {
        droppedNonMetaFilterKey || (!hasEffectiveFilter && !hasExplicitSecClass)
    }
}

@objc public final class PTPlayChainPolicyBridge: NSObject {
    @objc public static func expandAccessGroupPatterns(
        fromEntitlements entitlements: NSDictionary?,
        teamID: String,
        bundleID: String
    ) -> [String] {
        PTPlayChainAccessGroupPolicy.expandAccessGroupPatterns(
            fromEntitlements: entitlements as? [String: Any],
            teamID: teamID,
            bundleID: bundleID
        )
    }

    @objc public static func defaultAccessGroup(fromAllowedPatterns allowedPatterns: [String]) -> String? {
        PTPlayChainAccessGroupPolicy.defaultAccessGroup(fromAllowedPatterns: allowedPatterns)
    }

    @objc public static func validateAccessGroup(
        _ requestedGroup: Any?,
        allowedPatterns: [String],
        isReadOnlyQuery: Bool
    ) -> OSStatus {
        PTPlayChainAccessGroupPolicy.validate(
            requestedGroup: requestedGroup,
            allowedPatterns: allowedPatterns,
            isReadOnlyQuery: isReadOnlyQuery
        )
    }
}

@objc public final class PTPlayChainSecureEnclaveRegistry: NSObject {
    nonisolated(unsafe) private static let seTagObject = NSObject()
    nonisolated(unsafe) private static let seAttrsTagObject = NSObject()

    private static var associationKey: UnsafeRawPointer {
        UnsafeRawPointer(Unmanaged.passUnretained(seTagObject).toOpaque())
    }

    private static var persistedAssociationKey: UnsafeRawPointer {
        UnsafeRawPointer(Unmanaged.passUnretained(seAttrsTagObject).toOpaque())
    }

    @objc public static func parametersRequestSecureEnclave(_ parameters: NSDictionary?) -> Bool {
        guard let parameters else { return false }
        let seToken = kSecAttrTokenIDSecureEnclave as String
        if let topToken = parameters[kSecAttrTokenID as String] as? String, topToken == seToken {
            return true
        }
        if let privAttrs = parameters[kSecPrivateKeyAttrs as String] as? NSDictionary,
           let privToken = privAttrs[kSecAttrTokenID as String] as? String,
           privToken == seToken {
            return true
        }
        return false
    }

    private static func isPublicKey(_ key: SecKey) -> Bool {
        guard let attrs = SecKeyCopyAttributes(key) as? [String: Any],
              let keyClass = attrs[kSecAttrKeyClass as String] as? String else {
            return false
        }
        return keyClass == (kSecAttrKeyClassPublic as String)
    }

    @objc public static func markSecureEnclaveKey(_ key: SecKey?) {
        guard let key, !isPublicKey(key) else { return }
        objc_setAssociatedObject(key, associationKey, NSNumber(value: true), .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    @objc public static func isSecureEnclaveKey(_ key: SecKey?) -> Bool {
        guard let key else { return false }
        guard let marked = objc_getAssociatedObject(key, associationKey) as? NSNumber, marked.boolValue else {
            return false
        }
        return !isPublicKey(key)
    }

    @objc(setPersistedAttributes:forKey:)
    public static func setPersistedAttributes(_ attributes: NSDictionary?, for key: SecKey?) {
        guard let key else { return }
        let copied = attributes?.copy() as? NSDictionary
        objc_setAssociatedObject(key, persistedAssociationKey, copied, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    @objc(persistedAttributesForKey:)
    public static func persistedAttributes(for key: SecKey?) -> NSDictionary? {
        guard let key else { return nil }
        return objc_getAssociatedObject(key, persistedAssociationKey) as? NSDictionary
    }
}
