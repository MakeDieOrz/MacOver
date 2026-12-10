//
//  MCContainerModels.swift
//  MacOverVPhone
//

import Compression
import Darwin
import Foundation

/// Strict Sendable JSON value used for vphoned HTTP/WS/VSOCK RPC payloads.
public enum MCJSONValue: Codable, Equatable, Hashable, Sendable {
    case string(String)
    case integer(Int64)
    case number(Double)
    case bool(Bool)
    case array([MCJSONValue])
    case object([String: MCJSONValue])
    case null

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let boolValue = try? container.decode(Bool.self) {
            self = .bool(boolValue)
        } else if let intValue = try? container.decode(Int64.self) {
            self = .integer(intValue)
        } else if let doubleValue = try? container.decode(Double.self) {
            self = .number(doubleValue)
        } else if let stringValue = try? container.decode(String.self) {
            self = .string(stringValue)
        } else if let arrayValue = try? container.decode([MCJSONValue].self) {
            self = .array(arrayValue)
        } else if let objectValue = try? container.decode([String: MCJSONValue].self) {
            self = .object(objectValue)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case let .string(value):
            try container.encode(value)
        case let .integer(value):
            try container.encode(value)
        case let .number(value):
            try container.encode(value)
        case let .bool(value):
            try container.encode(value)
        case let .array(value):
            try container.encode(value)
        case let .object(value):
            try container.encode(value)
        case .null:
            try container.encodeNil()
        }
    }

    public var stringValue: String? {
        if case let .string(value) = self { return value }
        return nil
    }

    public var intValue: Int? {
        switch self {
        case let .integer(value): return Int(value)
        case let .number(value): return Int(value)
        default: return nil
        }
    }

    public var boolValue: Bool? {
        if case let .bool(value) = self { return value }
        return nil
    }

    public var objectValue: [String: MCJSONValue]? {
        if case let .object(value) = self { return value }
        return nil
    }

    public var arrayValue: [MCJSONValue]? {
        if case let .array(value) = self { return value }
        return nil
    }
}

public enum MCContainerExecutionMode: String, Codable, Equatable, Sendable {
    case headless
    case gui
}

public enum MCContainerState: String, Codable, Equatable, Sendable {
    case created
    case booting
    case running
    case paused
    case stopping
    case stopped
    case failed
}

public enum MCHostAMFIPolicy: String, Codable, Equatable, Sendable {
    case escalatorReady
    case fullBypass
    case blocked
    case unknown
}

public enum MCVPhoneBundleSource: String, Codable, Equatable, Sendable {
    case environmentOverride
    case explicitSelection
    case macoverManaged
    case vphoneLaunchpad
    case systemPath
}

public struct MCVPhoneBundleInfo: Codable, Equatable, Sendable {
    public let bundlePath: String
    public let cliPath: String
    public let vmPath: String?
    public let version: String?
    public let cliSHA256: String
    public let source: MCVPhoneBundleSource

    public init(
        bundlePath: String,
        cliPath: String,
        vmPath: String?,
        version: String?,
        cliSHA256: String,
        source: MCVPhoneBundleSource
    ) {
        self.bundlePath = bundlePath
        self.cliPath = cliPath
        self.vmPath = vmPath
        self.version = version
        self.cliSHA256 = cliSHA256
        self.source = source
    }
}

public struct MCHostPreflightReport: Codable, Equatable, Sendable {
    public let isPhysicalAppleSilicon: Bool
    public let isNestedVM: Bool
    public let csrActiveConfig: UInt32?
    public let researchGuestsAllowed: Bool
    public let debuggingRestrictionsDisabled: Bool
    public let amfiPolicy: MCHostAMFIPolicy
    public let bundle: MCVPhoneBundleInfo?
    public let vphoneRootPath: String
    public let vphoneRootSameAPFSVolume: Bool
    public let cliPreflightPassed: Bool?
    public let cliPreflightSummary: String?
    public let issues: [String]

    public var isReady: Bool {
        isPhysicalAppleSilicon
            && !isNestedVM
            && researchGuestsAllowed
            && (amfiPolicy == .escalatorReady || amfiPolicy == .fullBypass)
            && bundle != nil
            && (cliPreflightPassed ?? true)
    }

    private enum CodingKeys: String, CodingKey {
        case isPhysicalAppleSilicon
        case isNestedVM
        case csrActiveConfig
        case researchGuestsAllowed
        case debuggingRestrictionsDisabled
        case amfiPolicy
        case bundle
        case vphoneRootPath
        case vphoneRootSameAPFSVolume
        case cliPreflightPassed
        case cliPreflightSummary
        case issues
        case isReady
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.isPhysicalAppleSilicon = try container.decode(Bool.self, forKey: .isPhysicalAppleSilicon)
        self.isNestedVM = try container.decode(Bool.self, forKey: .isNestedVM)
        self.csrActiveConfig = try container.decodeIfPresent(UInt32.self, forKey: .csrActiveConfig)
        self.researchGuestsAllowed = try container.decode(Bool.self, forKey: .researchGuestsAllowed)
        self.debuggingRestrictionsDisabled = try container.decode(Bool.self, forKey: .debuggingRestrictionsDisabled)
        self.amfiPolicy = try container.decode(MCHostAMFIPolicy.self, forKey: .amfiPolicy)
        self.bundle = try container.decodeIfPresent(MCVPhoneBundleInfo.self, forKey: .bundle)
        self.vphoneRootPath = try container.decode(String.self, forKey: .vphoneRootPath)
        self.vphoneRootSameAPFSVolume = try container.decode(Bool.self, forKey: .vphoneRootSameAPFSVolume)
        self.cliPreflightPassed = try container.decodeIfPresent(Bool.self, forKey: .cliPreflightPassed)
        self.cliPreflightSummary = try container.decodeIfPresent(String.self, forKey: .cliPreflightSummary)
        self.issues = try container.decode([String].self, forKey: .issues)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(isPhysicalAppleSilicon, forKey: .isPhysicalAppleSilicon)
        try container.encode(isNestedVM, forKey: .isNestedVM)
        try container.encodeIfPresent(csrActiveConfig, forKey: .csrActiveConfig)
        try container.encode(researchGuestsAllowed, forKey: .researchGuestsAllowed)
        try container.encode(debuggingRestrictionsDisabled, forKey: .debuggingRestrictionsDisabled)
        try container.encode(amfiPolicy, forKey: .amfiPolicy)
        try container.encodeIfPresent(bundle, forKey: .bundle)
        try container.encode(vphoneRootPath, forKey: .vphoneRootPath)
        try container.encode(vphoneRootSameAPFSVolume, forKey: .vphoneRootSameAPFSVolume)
        try container.encodeIfPresent(cliPreflightPassed, forKey: .cliPreflightPassed)
        try container.encodeIfPresent(cliPreflightSummary, forKey: .cliPreflightSummary)
        try container.encode(issues, forKey: .issues)
        try container.encode(isReady, forKey: .isReady)
    }

    public init(
        isPhysicalAppleSilicon: Bool,
        isNestedVM: Bool,
        csrActiveConfig: UInt32?,
        researchGuestsAllowed: Bool,
        debuggingRestrictionsDisabled: Bool,
        amfiPolicy: MCHostAMFIPolicy,
        bundle: MCVPhoneBundleInfo?,
        vphoneRootPath: String,
        vphoneRootSameAPFSVolume: Bool,
        cliPreflightPassed: Bool?,
        cliPreflightSummary: String?,
        issues: [String]
    ) {
        self.isPhysicalAppleSilicon = isPhysicalAppleSilicon
        self.isNestedVM = isNestedVM
        self.csrActiveConfig = csrActiveConfig
        self.researchGuestsAllowed = researchGuestsAllowed
        self.debuggingRestrictionsDisabled = debuggingRestrictionsDisabled
        self.amfiPolicy = amfiPolicy
        self.bundle = bundle
        self.vphoneRootPath = vphoneRootPath
        self.vphoneRootSameAPFSVolume = vphoneRootSameAPFSVolume
        self.cliPreflightPassed = cliPreflightPassed
        self.cliPreflightSummary = cliPreflightSummary
        self.issues = issues
    }
}

public struct MCImageRecord: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public var references: [String]
    public let baseSpec: String
    public let deviceModel: String
    public let vmDirName: String
    public let parentImageID: String?
    public let layerDigest: String
    public var labels: [String: String]
    public var entrypointApp: String?
    public let defaultCPU: Int
    public let defaultMemoryMB: Int
    public let defaultDiskGB: Int
    public let createdAt: Date

    public var shortID: String {
        String(id.prefix(12))
    }

    public init(
        id: String,
        references: [String],
        baseSpec: String,
        deviceModel: String,
        vmDirName: String,
        parentImageID: String? = nil,
        layerDigest: String,
        labels: [String: String] = [:],
        entrypointApp: String? = nil,
        defaultCPU: Int = 6,
        defaultMemoryMB: Int = 6144,
        defaultDiskGB: Int = 64,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.references = references
        self.baseSpec = baseSpec
        self.deviceModel = deviceModel
        self.vmDirName = vmDirName
        self.parentImageID = parentImageID
        self.layerDigest = layerDigest
        self.labels = labels
        self.entrypointApp = entrypointApp
        self.defaultCPU = defaultCPU
        self.defaultMemoryMB = defaultMemoryMB
        self.defaultDiskGB = defaultDiskGB
        self.createdAt = createdAt
    }
}

public struct MCContainerRecord: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public var name: String
    public let imageID: String
    public let imageReference: String
    public let vmName: String
    public var state: MCContainerState
    public var mode: MCContainerExecutionMode
    public var cpu: Int
    public var memoryMB: Int
    public var diskGB: Int
    public let isolatedKeys: Bool
    public let autoRemove: Bool
    public var apiPort: UInt16?
    public let socketPath: String
    public var labels: [String: String]
    public var entrypointApp: String?
    public let createdAt: Date
    public var startedAt: Date?
    public var stoppedAt: Date?

    public var shortID: String {
        String(id.prefix(12))
    }

    public init(
        id: String,
        name: String,
        imageID: String,
        imageReference: String,
        vmName: String,
        state: MCContainerState = .created,
        mode: MCContainerExecutionMode = .headless,
        cpu: Int = 6,
        memoryMB: Int = 6144,
        diskGB: Int = 64,
        isolatedKeys: Bool = false,
        autoRemove: Bool = false,
        apiPort: UInt16? = nil,
        socketPath: String,
        labels: [String: String] = [:],
        entrypointApp: String? = nil,
        createdAt: Date = Date(),
        startedAt: Date? = nil,
        stoppedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.imageID = imageID
        self.imageReference = imageReference
        self.vmName = vmName
        self.state = state
        self.mode = mode
        self.cpu = cpu
        self.memoryMB = memoryMB
        self.diskGB = diskGB
        self.isolatedKeys = isolatedKeys
        self.autoRemove = autoRemove
        self.apiPort = apiPort
        self.socketPath = socketPath
        self.labels = labels
        self.entrypointApp = entrypointApp
        self.createdAt = createdAt
        self.startedAt = startedAt
        self.stoppedAt = stoppedAt
    }
}

public struct MCContainerSnapshotRecord: Codable, Equatable, Sendable {
    public let name: String
    public let createdAt: Date?
    public let rawSummary: String

    public init(name: String, createdAt: Date? = nil, rawSummary: String = "") {
        self.name = name
        self.createdAt = createdAt
        self.rawSummary = rawSummary
    }
}

public struct MCGuestAppInfo: Codable, Equatable, Sendable {
    public let bundleIdentifier: String
    public let name: String
    public let version: String?
    public let appType: String?

    public init(
        bundleIdentifier: String,
        name: String,
        version: String? = nil,
        appType: String? = nil
    ) {
        self.bundleIdentifier = bundleIdentifier
        self.name = name
        self.version = version
        self.appType = appType
    }
}

public struct MCContainerCreateOptions: Equatable, Sendable {
    public let imageReference: String
    public let name: String?
    public let mode: MCContainerExecutionMode
    public let cpu: Int?
    public let memoryMB: Int?
    public let diskGB: Int?
    public let isolatedKeys: Bool
    public let autoRemove: Bool
    public let labels: [String: String]

    public init(
        imageReference: String,
        name: String? = nil,
        mode: MCContainerExecutionMode = .headless,
        cpu: Int? = nil,
        memoryMB: Int? = nil,
        diskGB: Int? = nil,
        isolatedKeys: Bool = false,
        autoRemove: Bool = false,
        labels: [String: String] = [:]
    ) {
        self.imageReference = imageReference
        self.name = name
        self.mode = mode
        self.cpu = cpu
        self.memoryMB = memoryMB
        self.diskGB = diskGB
        self.isolatedKeys = isolatedKeys
        self.autoRemove = autoRemove
        self.labels = labels
    }
}

public enum MCContainerInstallStage: String, Sendable {
    case validatingIPA
    case optimizingIPA
    case preparingContainer
    case startingContainer
    case installingApp
    case stoppingContainer
}

public struct MCContainerRunOptions: Equatable, Sendable {
    public let createOptions: MCContainerCreateOptions
    public let ipaPath: String?
    public let launchEntrypoint: Bool

    public init(
        createOptions: MCContainerCreateOptions,
        ipaPath: String? = nil,
        launchEntrypoint: Bool = true
    ) {
        self.createOptions = createOptions
        self.ipaPath = ipaPath
        self.launchEntrypoint = launchEntrypoint
    }
}

public struct MCCommandOutput: Equatable, Sendable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String

    public init(exitCode: Int32, stdout: String, stderr: String) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

public struct MCVPhoneHealthStatus: Codable, Equatable, Sendable {
    public let name: String?
    public let apiVersion: Int?
    public let status: String
    public let os: String?
    public let ios: String?
    public let ip: String?
    public let binaryHash: String?
    public let instance: String?
    public let setupPending: Bool?
    public let capabilities: [String]

    enum CodingKeys: String, CodingKey {
        case name
        case apiVersion = "api_version"
        case status
        case os
        case ios
        case ip
        case binaryHash = "binary_hash"
        case instance
        case setupPending = "setup_pending"
        case capabilities
    }

    public init(
        name: String? = nil,
        apiVersion: Int? = nil,
        status: String,
        os: String? = nil,
        ios: String? = nil,
        ip: String? = nil,
        binaryHash: String? = nil,
        instance: String? = nil,
        setupPending: Bool? = nil,
        capabilities: [String] = []
    ) {
        self.name = name
        self.apiVersion = apiVersion
        self.status = status
        self.os = os
        self.ios = ios
        self.ip = ip
        self.binaryHash = binaryHash
        self.instance = instance
        self.setupPending = setupPending
        self.capabilities = capabilities
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.name = try container.decodeIfPresent(String.self, forKey: .name)
        self.apiVersion = try container.decodeIfPresent(Int.self, forKey: .apiVersion)
        self.status = try container.decodeIfPresent(String.self, forKey: .status) ?? "ok"
        self.os = try container.decodeIfPresent(String.self, forKey: .os)
        self.ios = try container.decodeIfPresent(String.self, forKey: .ios)
        self.ip = try container.decodeIfPresent(String.self, forKey: .ip)
        self.binaryHash = try container.decodeIfPresent(String.self, forKey: .binaryHash)
        self.instance = try container.decodeIfPresent(String.self, forKey: .instance)
        self.setupPending = try container.decodeIfPresent(Bool.self, forKey: .setupPending)
        self.capabilities = try container.decodeIfPresent([String].self, forKey: .capabilities) ?? []
    }
}

public struct MCVPhoneRPCErrorDetail: Codable, Equatable, Sendable {
    public let code: String
    public let message: String
    public let hint: String?

    public init(code: String, message: String, hint: String? = nil) {
        self.code = code
        self.message = message
        self.hint = hint
    }
}

public struct MCVPhoneShellResult: Codable, Equatable, Sendable {
    public let output: String
    public let exitCode: Int32
    public let signal: Int32?

    public init(output: String, exitCode: Int32, signal: Int32? = nil) {
        self.output = output
        self.exitCode = exitCode
        self.signal = signal
    }
}

public struct MCVPhoneVMInfo: Codable, Equatable, Sendable {
    public let name: String
    public let path: String?
    public let state: String?
    public let running: Bool
    public let cpu: Int?
    public let memoryMB: Int?
    public let diskGB: Int?
    public let deviceModel: String?

    public init(
        name: String,
        path: String? = nil,
        state: String? = nil,
        running: Bool = false,
        cpu: Int? = nil,
        memoryMB: Int? = nil,
        diskGB: Int? = nil,
        deviceModel: String? = nil
    ) {
        self.name = name
        self.path = path
        self.state = state
        self.running = running
        self.cpu = cpu
        self.memoryMB = memoryMB
        self.diskGB = diskGB
        self.deviceModel = deviceModel
    }
}

public enum MCRuntimeError: Error, LocalizedError, Equatable, Sendable {
    case vphoneBundleNotFound
    case invalidBundlePath(String)
    case commandFailed(binary: String, exitCode: Int32, stderr: String)
    case commandTimedOut(binary: String, seconds: TimeInterval)
    case imageNotFound(String)
    case imageInUse(String)
    case containerNotFound(String)
    case ambiguousReference(String)
    case duplicateName(String)
    case invalidStateTransition(current: MCContainerState, expected: String)
    case invalidCoverfile(line: Int, message: String)
    case unsafeContextPath(String)
    case daemonUnavailable(String)
    case socketError(String)
    case nonLoopbackEndpointRejected(String)
    case invalidArguments(String)

    public var errorDescription: String? {
        switch self {
        case .vphoneBundleNotFound:
            return "No VPhone.bundle or vphone-cli installation was found."
        case let .invalidBundlePath(path):
            return "Invalid VPhone bundle or CLI path: \(path)"
        case let .commandFailed(binary, exitCode, stderr):
            let detail = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return detail.isEmpty
                ? "\(binary) exited with status \(exitCode)."
                : "\(binary) exited with status \(exitCode): \(detail)"
        case let .commandTimedOut(binary, seconds):
            return "\(binary) timed out after \(Int(seconds))s."
        case let .imageNotFound(ref):
            return "Image not found: \(ref)"
        case let .imageInUse(ref):
            return "Image is referenced by existing containers: \(ref)"
        case let .containerNotFound(ref):
            return "Container not found: \(ref)"
        case let .ambiguousReference(ref):
            return "Ambiguous reference: \(ref)"
        case let .duplicateName(name):
            return "Name already in use: \(name)"
        case let .invalidStateTransition(current, expected):
            return "Invalid container state '\(current.rawValue)'; expected \(expected)."
        case let .invalidCoverfile(line, message):
            return "Coverfile error at line \(line): \(message)"
        case let .unsafeContextPath(path):
            return "Path escapes build context or is invalid: \(path)"
        case let .daemonUnavailable(reason):
            return "vphoned daemon unavailable: \(reason)"
        case let .socketError(reason):
            return "vphone socket error: \(reason)"
        case let .nonLoopbackEndpointRejected(host):
            return "Refused non-loopback vphoned endpoint: \(host)"
        case let .invalidArguments(message):
            return message
        }
    }
}

public struct MCInstalledContainerAppRecord: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let bundleIdentifier: String
    public var name: String
    public var version: String?
    public let containerID: String
    public var containerName: String
    public var isDedicatedContainer: Bool
    public var iconFileName: String?
    public let installedAt: Date

    public init(
        bundleIdentifier: String,
        name: String,
        version: String? = nil,
        containerID: String,
        containerName: String,
        isDedicatedContainer: Bool = false,
        iconFileName: String? = nil,
        installedAt: Date = Date()
    ) {
        self.id = "\(containerID)::\(bundleIdentifier)"
        self.bundleIdentifier = bundleIdentifier
        self.name = name
        self.version = version
        self.containerID = containerID
        self.containerName = containerName
        self.isDedicatedContainer = isDedicatedContainer
        self.iconFileName = iconFileName
        self.installedAt = installedAt
    }
}

public struct MCIPAMetadata: Equatable, Sendable {
    public let bundleIdentifier: String
    public let displayName: String
    public let version: String?
    public let iconPNGData: Data?

    public init(
        bundleIdentifier: String,
        displayName: String,
        version: String? = nil,
        iconPNGData: Data? = nil
    ) {
        self.bundleIdentifier = bundleIdentifier
        self.displayName = displayName
        self.version = version
        self.iconPNGData = iconPNGData
    }
}

public enum MCIPAInspector {
    private struct ZipMiniEntry {
        let path: String
        let method: UInt16
        let compSize: UInt64
        let uncompSize: UInt64
        let localOffset: UInt64
    }

    public static func inspect(ipaURL: URL) -> MCIPAMetadata? {
        let fd = Darwin.open(ipaURL.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { _ = Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size >= 22 else {
            return nil
        }
        let fileSize = UInt64(st.st_size)
        guard let entries = parseCD(fd: fd, fileSize: fileSize), !entries.isEmpty else {
            return nil
        }

        guard let plistEntry = entries.first(where: { entry in
            let parts = entry.path.split(separator: "/", omittingEmptySubsequences: false)
            return parts.count == 3
                && parts[0] == "Payload"
                && parts[1].hasSuffix(".app")
                && parts[2] == "Info.plist"
        }) else {
            return nil
        }

        guard let plistData = readZipEntryPayload(fd: fd, fileSize: fileSize, entry: plistEntry),
              let rawPlist = try? PropertyListSerialization.propertyList(from: plistData, format: nil),
              let plist = rawPlist as? [String: Any],
              let bundleID = (plist["CFBundleIdentifier"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !bundleID.isEmpty else {
            return nil
        }

        let appPrefix = String(plistEntry.path.dropLast("Info.plist".count))
        let appBaseName = URL(fileURLWithPath: appPrefix).deletingPathExtension().lastPathComponent
        let displayName = [
            plist["CFBundleDisplayName"] as? String,
            plist["CFBundleName"] as? String,
            appBaseName
        ]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? bundleID

        let version = [
            plist["CFBundleShortVersionString"] as? String,
            plist["CFBundleVersion"] as? String
        ]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }

        let iconData = extractBestIconPNG(
            fd: fd,
            fileSize: fileSize,
            appPrefix: appPrefix,
            entries: entries,
            plist: plist
        )
        return MCIPAMetadata(
            bundleIdentifier: bundleID,
            displayName: displayName,
            version: version,
            iconPNGData: iconData
        )
    }

    private static func extractBestIconPNG(
        fd: Int32,
        fileSize: UInt64,
        appPrefix: String,
        entries: [ZipMiniEntry],
        plist: [String: Any]
    ) -> Data? {
        var preferredNames: [String] = []
        if let iconsDict = plist["CFBundleIcons"] as? [String: Any],
           let primary = iconsDict["CFBundlePrimaryIcon"] as? [String: Any],
           let files = primary["CFBundleIconFiles"] as? [String] {
            preferredNames.append(contentsOf: files)
        }
        if let ipadIcons = plist["CFBundleIcons~ipad"] as? [String: Any],
           let primary = ipadIcons["CFBundlePrimaryIcon"] as? [String: Any],
           let files = primary["CFBundleIconFiles"] as? [String] {
            preferredNames.append(contentsOf: files)
        }

        let pngEntries = entries.filter { entry in
            guard entry.path.hasPrefix(appPrefix), entry.path.lowercased().hasSuffix(".png") else {
                return false
            }
            let relative = String(entry.path.dropFirst(appPrefix.count))
            return !relative.contains("/")
        }

        let matched = pngEntries.filter { entry in
            let lower = URL(fileURLWithPath: entry.path).lastPathComponent.lowercased()
            if preferredNames.contains(where: { lower.hasPrefix($0.lowercased()) }) {
                return true
            }
            return lower.contains("appicon") || lower.hasPrefix("icon")
        }

        let sorted = matched.sorted { lhs, rhs in
            iconPriority(lhs.path) > iconPriority(rhs.path)
        }
        for candidate in sorted {
            if let data = readZipEntryPayload(fd: fd, fileSize: fileSize, entry: candidate), !data.isEmpty {
                return data
            }
        }
        return nil
    }

    private static func iconPriority(_ entry: String) -> Int {
        let lower = entry.lowercased()
        var score = 0
        if lower.contains("@3x") { score += 30 }
        if lower.contains("@2x") { score += 20 }
        if lower.contains("60x60") || lower.contains("76x76") || lower.contains("1024") { score += 15 }
        if lower.contains("appicon") { score += 10 }
        return score
    }

    private static func preadData(fd: Int32, offset: UInt64, count: Int) -> Data? {
        guard count > 0 else { return nil }
        guard let baseOff = Int64(exactly: offset),
              let endOff = Int64(exactly: offset + UInt64(count)),
              endOff >= baseOff else {
            return nil
        }
        var data = Data(count: count)
        var done = 0
        let ok = data.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            while done < count {
                let n = Darwin.pread(fd, base.advanced(by: done), count - done, off_t(baseOff + Int64(done)))
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                done += n
            }
            return true
        }
        return ok ? data : nil
    }

    private static func u16(_ d: Data, _ o: Int) -> UInt16 {
        UInt16(d[o]) | (UInt16(d[o + 1]) << 8)
    }

    private static func u32(_ d: Data, _ o: Int) -> UInt32 {
        UInt32(d[o]) | (UInt32(d[o + 1]) << 8) | (UInt32(d[o + 2]) << 16) | (UInt32(d[o + 3]) << 24)
    }

    private static func u64(_ d: Data, _ o: Int) -> UInt64 {
        UInt64(u32(d, o)) | (UInt64(u32(d, o + 4)) << 32)
    }

    private static func parseCD(fd: Int32, fileSize: UInt64) -> [ZipMiniEntry]? {
        let tailLen = Int(min(fileSize, 65_557))
        let tailStart = fileSize - UInt64(tailLen)
        guard tailLen >= 22, let tail = preadData(fd: fd, offset: tailStart, count: tailLen) else {
            return nil
        }
        var eocdOff = -1
        var cur = tailLen - 22
        while cur >= 0 {
            if u32(tail, cur) == 0x0605_4B50, cur + 22 + Int(u16(tail, cur + 20)) == tailLen {
                eocdOff = cur
                break
            }
            if cur == 0 { break }
            cur -= 1
        }
        guard eocdOff >= 0 else { return nil }
        var count = UInt64(u16(tail, eocdOff + 10))
        var cdSize = UInt64(u32(tail, eocdOff + 12))
        var cdOff = UInt64(u32(tail, eocdOff + 16))
        let needsZip64 = count == 0xFFFF || cdSize == 0xFFFF_FFFF || cdOff == 0xFFFF_FFFF
        let eocdAbsOff = tailStart + UInt64(eocdOff)
        if needsZip64, eocdAbsOff >= 20 {
            let locData: Data?
            if eocdOff >= 20 {
                locData = tail.subdata(in: (eocdOff - 20)..<eocdOff)
            } else {
                locData = preadData(fd: fd, offset: eocdAbsOff - 20, count: 20)
            }
            if let loc = locData, u32(loc, 0) == 0x0706_4B50 {
                let z64Off = u64(loc, 8)
                if let z64 = preadData(fd: fd, offset: z64Off, count: 56), u32(z64, 0) == 0x0606_4B50 {
                    count = u64(z64, 32)
                    cdSize = u64(z64, 40)
                    cdOff = u64(z64, 48)
                }
            }
        }
        let (cdEnd, cdOverflow) = cdOff.addingReportingOverflow(cdSize)
        guard !cdOverflow, cdEnd <= fileSize, cdSize <= 128 * 1024 * 1024,
              let cd = preadData(fd: fd, offset: cdOff, count: Int(cdSize)) else {
            return nil
        }
        var out: [ZipMiniEntry] = []
        out.reserveCapacity(Int(min(count, 8192)))
        var p = 0
        while p + 46 <= cd.count {
            guard u32(cd, p) == 0x0201_4B50 else { break }
            let method = u16(cd, p + 10)
            var comp = UInt64(u32(cd, p + 20))
            var uncomp = UInt64(u32(cd, p + 24))
            let nLen = Int(u16(cd, p + 28))
            let xLen = Int(u16(cd, p + 30))
            let cLen = Int(u16(cd, p + 32))
            var lOff = UInt64(u32(cd, p + 42))
            let nameStart = p + 46
            let extraStart = nameStart + nLen
            let next = extraStart + xLen + cLen
            guard next <= cd.count else { break }
            if comp == 0xFFFF_FFFF || uncomp == 0xFFFF_FFFF || lOff == 0xFFFF_FFFF {
                var ep = extraStart
                while ep + 4 <= extraStart + xLen {
                    let tag = u16(cd, ep)
                    let fsz = Int(u16(cd, ep + 2))
                    if ep + 4 + fsz > extraStart + xLen { break }
                    if tag == 0x0001 {
                        var fp = ep + 4
                        if uncomp == 0xFFFF_FFFF, fp + 8 <= ep + 4 + fsz { uncomp = u64(cd, fp); fp += 8 }
                        if comp == 0xFFFF_FFFF, fp + 8 <= ep + 4 + fsz { comp = u64(cd, fp); fp += 8 }
                        if lOff == 0xFFFF_FFFF, fp + 8 <= ep + 4 + fsz { lOff = u64(cd, fp) }
                        break
                    }
                    ep += 4 + fsz
                }
            }
            if let path = String(data: cd[nameStart..<extraStart], encoding: .utf8) {
                out.append(ZipMiniEntry(
                    path: path, method: method, compSize: comp, uncompSize: uncomp, localOffset: lOff
                ))
            }
            p = next
        }
        return out
    }

    private static func readZipEntryPayload(fd: Int32, fileSize: UInt64, entry: ZipMiniEntry) -> Data? {
        let maxBytes: UInt64 = 64 * 1024 * 1024
        guard entry.uncompSize > 0, entry.uncompSize <= maxBytes, entry.compSize <= maxBytes,
              let lfh = preadData(fd: fd, offset: entry.localOffset, count: 30),
              u32(lfh, 0) == 0x0403_4B50 else {
            return nil
        }
        let extraBytes = UInt64(30) + UInt64(u16(lfh, 26)) + UInt64(u16(lfh, 28))
        let (dataStart, startOverflow) = entry.localOffset.addingReportingOverflow(extraBytes)
        let (dataEnd, endOverflow) = dataStart.addingReportingOverflow(entry.compSize)
        guard !startOverflow, !endOverflow, dataEnd <= fileSize,
              let compData = preadData(fd: fd, offset: dataStart, count: Int(entry.compSize)) else {
            return nil
        }
        if entry.method == 0 {
            return compData
        }
        guard entry.method == 8 else { return nil }
        let outLen = Int(entry.uncompSize)
        var out = Data(count: outLen + 1)
        let decoded = out.withUnsafeMutableBytes { dRaw -> Int in
            compData.withUnsafeBytes { sRaw -> Int in
                guard let dBase = dRaw.bindMemory(to: UInt8.self).baseAddress,
                      let sBase = sRaw.bindMemory(to: UInt8.self).baseAddress else {
                    return 0
                }
                return compression_decode_buffer(
                    dBase, outLen + 1, sBase, compData.count, nil, COMPRESSION_ZLIB
                )
            }
        }
        guard decoded == outLen else { return nil }
        out.count = outLen
        return out
    }
}
