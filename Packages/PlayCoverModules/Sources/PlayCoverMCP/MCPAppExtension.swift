import Darwin
import Foundation
import PlayCoverMachO

// MARK: - Per-App Extension Models (Engine-Agnostic)

public enum MCPExtensionParamType: String, Codable, Equatable, Sendable, CaseIterable {
    case string
    case number
    case boolean
}

public struct MCPExtensionParam: Codable, Equatable, Sendable, Identifiable {
    public var id: String { name }
    public var name: String
    public var type: MCPExtensionParamType
    public var description: String?
    public var required: Bool?
    public var defaultValue: MCPJSONValue?

    public init(
        name: String,
        type: MCPExtensionParamType = .string,
        description: String? = nil,
        required: Bool? = nil,
        defaultValue: MCPJSONValue? = nil
    ) {
        self.name = name
        self.type = type
        self.description = description
        self.required = required
        self.defaultValue = defaultValue
    }
}

public struct MCPExtensionNormRect: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var w: Double
    public var h: Double

    public init(x: Double, y: Double, w: Double, h: Double) {
        self.x = x
        self.y = y
        self.w = w
        self.h = h
    }

    public var isValid: Bool {
        x.isFinite && y.isFinite && w.isFinite && h.isFinite
            && x >= 0.0 && y >= 0.0
            && w > 0.0 && h > 0.0
            && (x + w) <= 1.001 && (y + h) <= 1.001
    }
}

public struct MCPExtensionNormPoint: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    public var isValid: Bool {
        x.isFinite && y.isFinite && x >= 0.0 && x <= 1.0 && y >= 0.0 && y <= 1.0
    }
}

public enum MCPExtensionArea: String, Codable, Equatable, Sendable, CaseIterable {
    case top
    case bottom
    case left
    case right
    case center
    case topLeft = "top_left"
    case topRight = "top_right"
    case bottomLeft = "bottom_left"
    case bottomRight = "bottom_right"

    public var normalizedRect: MCPExtensionNormRect {
        switch self {
        case .top:
            return MCPExtensionNormRect(x: 0.0, y: 0.0, w: 1.0, h: 0.4)
        case .bottom:
            return MCPExtensionNormRect(x: 0.0, y: 0.6, w: 1.0, h: 0.4)
        case .left:
            return MCPExtensionNormRect(x: 0.0, y: 0.0, w: 0.4, h: 1.0)
        case .right:
            return MCPExtensionNormRect(x: 0.6, y: 0.0, w: 0.4, h: 1.0)
        case .center:
            return MCPExtensionNormRect(x: 0.2, y: 0.2, w: 0.6, h: 0.6)
        case .topLeft:
            return MCPExtensionNormRect(x: 0.0, y: 0.0, w: 0.45, h: 0.4)
        case .topRight:
            return MCPExtensionNormRect(x: 0.55, y: 0.0, w: 0.45, h: 0.4)
        case .bottomLeft:
            return MCPExtensionNormRect(x: 0.0, y: 0.6, w: 0.45, h: 0.4)
        case .bottomRight:
            return MCPExtensionNormRect(x: 0.55, y: 0.6, w: 0.45, h: 0.4)
        }
    }
}

public enum MCPExtensionSide: String, Codable, Equatable, Sendable, CaseIterable {
    case left
    case right
    case above
    case below
}

public struct MCPExtensionTarget: Codable, Equatable, Sendable {
    public var text: String?
    public var exact: Bool?
    public var role: String?
    public var near: String?
    public var side: MCPExtensionSide?
    public var area: MCPExtensionArea?
    public var region: MCPExtensionNormRect?
    public var asset: String?
    public var point: MCPExtensionNormPoint?
    public var index: Int?

    public init(
        text: String? = nil,
        exact: Bool? = nil,
        role: String? = nil,
        near: String? = nil,
        side: MCPExtensionSide? = nil,
        area: MCPExtensionArea? = nil,
        region: MCPExtensionNormRect? = nil,
        asset: String? = nil,
        point: MCPExtensionNormPoint? = nil,
        index: Int? = nil
    ) {
        self.text = text
        self.exact = exact
        self.role = role
        self.near = near
        self.side = side
        self.area = area
        self.region = region
        self.asset = asset
        self.point = point
        self.index = index
    }

    public var hasAnySelector: Bool {
        let nonEmptyText = !(text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let nonEmptyRole = !(role?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let nonEmptyNear = !(near?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let nonEmptyAsset = !(asset?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        return nonEmptyText || nonEmptyRole || nonEmptyNear || nonEmptyAsset || point != nil
    }
}

public enum MCPExtensionAction: String, Codable, Equatable, Sendable, CaseIterable {
    case tap
    case longPress = "long_press"
    case input
    case swipe
    case wait
    case read
    case key
    case sleep
    case networkRead = "network_read"
    case networkReplay = "network_replay"
}

public struct MCPExtensionNetworkFilter: Codable, Equatable, Sendable {
    public var host: String?
    public var path: String?
    public var method: String?
    public var status: Int?
    public var jsonPath: String?
    public var grep: String?
    public var overrides: [String: MCPJSONValue]?

    public init(
        host: String? = nil,
        path: String? = nil,
        method: String? = nil,
        status: Int? = nil,
        jsonPath: String? = nil,
        grep: String? = nil,
        overrides: [String: MCPJSONValue]? = nil
    ) {
        self.host = host
        self.path = path
        self.method = method
        self.status = status
        self.jsonPath = jsonPath
        self.grep = grep
        self.overrides = overrides
    }
}

public struct MCPExtensionWaitCondition: Codable, Equatable, Sendable {
    public var text: String?
    public var gone: String?
    public var stableMs: Int?
    public var network: MCPExtensionNetworkFilter?

    public init(
        text: String? = nil,
        gone: String? = nil,
        stableMs: Int? = nil,
        network: MCPExtensionNetworkFilter? = nil
    ) {
        self.text = text
        self.gone = gone
        self.stableMs = stableMs
        self.network = network
    }
}

public struct MCPExtensionStep: Codable, Equatable, Sendable {
    public var action: MCPExtensionAction
    public var target: MCPExtensionTarget?
    public var text: String?
    public var clear: Bool?
    public var direction: String?
    public var from: MCPExtensionNormPoint?
    public var to: MCPExtensionNormPoint?
    public var key: String?
    public var modifiers: [String]?
    public var until: MCPExtensionWaitCondition?
    public var timeoutMs: Int?
    public var durationMs: Int?
    public var delayMs: Int?
    public var network: MCPExtensionNetworkFilter?
    public var saveAs: String?
    public var optional: Bool?

    enum CodingKeys: String, CodingKey {
        case action = "do"
        case target
        case text
        case clear
        case direction
        case from
        case to
        case key
        case modifiers
        case until
        case timeoutMs
        case durationMs
        case delayMs
        case network
        case saveAs
        case optional
    }

    public init(
        action: MCPExtensionAction,
        target: MCPExtensionTarget? = nil,
        text: String? = nil,
        clear: Bool? = nil,
        direction: String? = nil,
        from: MCPExtensionNormPoint? = nil,
        to: MCPExtensionNormPoint? = nil,
        key: String? = nil,
        modifiers: [String]? = nil,
        until: MCPExtensionWaitCondition? = nil,
        timeoutMs: Int? = nil,
        durationMs: Int? = nil,
        delayMs: Int? = nil,
        network: MCPExtensionNetworkFilter? = nil,
        saveAs: String? = nil,
        optional: Bool? = nil
    ) {
        self.action = action
        self.target = target
        self.text = text
        self.clear = clear
        self.direction = direction
        self.from = from
        self.to = to
        self.key = key
        self.modifiers = modifiers
        self.until = until
        self.timeoutMs = timeoutMs
        self.durationMs = durationMs
        self.delayMs = delayMs
        self.network = network
        self.saveAs = saveAs
        self.optional = optional
    }
}

public struct MCPExtensionOutputSpec: Codable, Equatable, Sendable {
    public var fields: [String]?
    public var summaryTemplate: String?

    public init(fields: [String]? = nil, summaryTemplate: String? = nil) {
        self.fields = fields
        self.summaryTemplate = summaryTemplate
    }
}

public struct MCPAppExtensionCommand: Codable, Equatable, Sendable, Identifiable {
    public var id: String { name }
    public var name: String
    public var title: String
    public var description: String
    public var enabled: Bool
    public var requiresConfirmation: Bool
    public var params: [MCPExtensionParam]?
    public var steps: [MCPExtensionStep]
    public var output: MCPExtensionOutputSpec?

    public init(
        name: String,
        title: String,
        description: String,
        enabled: Bool = true,
        requiresConfirmation: Bool = false,
        params: [MCPExtensionParam]? = nil,
        steps: [MCPExtensionStep],
        output: MCPExtensionOutputSpec? = nil
    ) {
        self.name = name
        self.title = title
        self.description = description
        self.enabled = enabled
        self.requiresConfirmation = requiresConfirmation
        self.params = params
        self.steps = steps
        self.output = output
    }
}

public struct MCPAppExtensionManifest: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var bundleID: String
    public var displayName: String?
    public var summary: String?
    public var updatedAt: String?
    public var commands: [MCPAppExtensionCommand]

    public init(
        schemaVersion: Int = 1,
        bundleID: String,
        displayName: String? = nil,
        summary: String? = nil,
        updatedAt: String? = nil,
        commands: [MCPAppExtensionCommand] = []
    ) {
        self.schemaVersion = schemaVersion
        self.bundleID = bundleID
        self.displayName = displayName
        self.summary = summary
        self.updatedAt = updatedAt
        self.commands = commands
    }
}

// MARK: - Validation & Interpolation

public enum MCPExtensionValidator {
    public static let maxCommandsPerManifest = 64
    public static let maxStepsPerCommand = 50
    private static let allowedDirections: Set<String> = ["up", "down", "left", "right"]

    public static func isValidBundleDirectoryName(_ bundleID: String) -> Bool {
        let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed == bundleID, bundleID.utf8.count <= 255 else {
            return false
        }
        if bundleID.hasPrefix(".") || bundleID.contains("..") || bundleID.contains("/") || bundleID.contains("\\")
            || bundleID.contains("@") {
            return false
        }
        for scalar in bundleID.unicodeScalars where scalar.value < 0x20 || scalar.value == 0x7F {
            return false
        }
        return true
    }

    public static func isValidCommandSlug(_ name: String) -> Bool {
        guard !name.isEmpty, name.count <= 64 else { return false }
        let scalars = Array(name.unicodeScalars)
        guard let first = scalars.first,
              first.value >= 0x61 && first.value <= 0x7A else { // a-z
            return false
        }
        for scalar in scalars.dropFirst() {
            let v = scalar.value
            let isLower = v >= 0x61 && v <= 0x7A
            let isDigit = v >= 0x30 && v <= 0x39
            let isSep = v == 0x5F || v == 0x2D // _ or -
            if !isLower && !isDigit && !isSep {
                return false
            }
        }
        return true
    }

    public static func isValidAssetName(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed == name, name.count <= 128 else {
            return false
        }
        if name.hasPrefix(".") || name.contains("..") || name.contains("/") || name.contains("\\") {
            return false
        }
        guard name.lowercased().hasSuffix(".png"), name.count > 4 else {
            return false
        }
        for scalar in name.unicodeScalars where scalar.value < 0x20 || scalar.value == 0x7F {
            return false
        }
        return true
    }

    public static func validate(_ manifest: MCPAppExtensionManifest) -> [String] {
        var issues: [String] = []
        if manifest.schemaVersion != 1 {
            issues.append("Unsupported schemaVersion \(manifest.schemaVersion); expected 1.")
        }
        if !isValidBundleDirectoryName(manifest.bundleID) {
            issues.append("Invalid bundleID '\(manifest.bundleID)'.")
        }
        if manifest.commands.count > maxCommandsPerManifest {
            issues.append("Too many commands (\(manifest.commands.count)); maximum is \(maxCommandsPerManifest).")
        }

        var seenNames: Set<String> = []
        for (cmdIdx, cmd) in manifest.commands.enumerated() {
            let prefix = "commands[\(cmdIdx)]"
            if !isValidCommandSlug(cmd.name) {
                issues.append("\(prefix): invalid command name '\(cmd.name)' (must match ^[a-z][a-z0-9_-]{0,63}$).")
            } else if !seenNames.insert(cmd.name).inserted {
                issues.append("\(prefix): duplicate command name '\(cmd.name)'.")
            }
            if cmd.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                issues.append("\(prefix) ('\(cmd.name)'): title must not be empty.")
            }
            if cmd.description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                issues.append("\(prefix) ('\(cmd.name)'): description must not be empty.")
            }
            if let params = cmd.params {
                var seenParams: Set<String> = []
                for param in params where param.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || !seenParams.insert(param.name).inserted {
                    issues.append("\(prefix) ('\(cmd.name)'): invalid or duplicate parameter '\(param.name)'.")
                }
            }
            if cmd.steps.isEmpty || cmd.steps.count > maxStepsPerCommand {
                issues.append(
                    "\(prefix) ('\(cmd.name)'): steps \(cmd.steps.count) outside 1...\(maxStepsPerCommand)."
                )
            }
            for (stepIdx, step) in cmd.steps.enumerated() {
                validateStep(step, commandName: cmd.name, stepIdx: stepIdx, issues: &issues)
            }
        }
        return issues
    }

    private static func validateStep(
        _ step: MCPExtensionStep,
        commandName: String,
        stepIdx: Int,
        issues: inout [String]
    ) {
        let loc = "command '\(commandName)' step[\(stepIdx)] (\(step.action.rawValue))"
        if let target = step.target {
            validateTarget(target, loc: loc, issues: &issues)
        }
        if let from = step.from, !from.isValid {
            issues.append("\(loc): 'from' point must have finite coordinates within 0...1.")
        }
        if let to = step.to, !to.isValid {
            issues.append("\(loc): 'to' point must have finite coordinates within 0...1.")
        }

        switch step.action {
        case .tap, .longPress, .read:
            if let target = step.target {
                if !target.hasAnySelector {
                    issues.append("\(loc): target requires at least one of text, role, near, asset, or point.")
                }
            } else {
                issues.append("\(loc): missing required target.")
            }
        case .input:
            if step.text == nil {
                issues.append("\(loc): missing required 'text'.")
            }
        case .swipe:
            let hasDir = step.direction.map { allowedDirections.contains($0.lowercased()) } ?? false
            let hasPoints = step.from != nil && step.to != nil
            if !hasDir && !hasPoints {
                issues.append("\(loc): swipe requires direction (up/down/left/right) or both 'from' and 'to'.")
            }
        case .wait:
            let hasUntil = step.until.map {
                let hasText = !($0.text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                let hasGone = !($0.gone?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                return hasText || hasGone || $0.stableMs != nil || $0.network != nil
            } ?? false
            if !hasUntil && !(step.target?.hasAnySelector ?? false) {
                issues.append("\(loc): wait requires 'until' condition or 'target'.")
            }
        case .key:
            if step.key?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true {
                issues.append("\(loc): missing required 'key'.")
            }
        case .sleep:
            break
        case .networkRead, .networkReplay:
            if step.network == nil {
                issues.append("\(loc): missing required 'network' filter.")
            }
        }
    }

    private static func validateTarget(_ target: MCPExtensionTarget, loc: String, issues: inout [String]) {
        if let region = target.region, !region.isValid {
            issues.append("\(loc): target.region must lie within 0...1.")
        }
        if let point = target.point, !point.isValid {
            issues.append("\(loc): target.point must lie within 0...1.")
        }
        if let asset = target.asset, !isValidAssetName(asset) {
            issues.append("\(loc): target.asset '\(asset)' must be a safe .png filename.")
        }
        if let idx = target.index, idx < 0 {
            issues.append("\(loc): target.index must be >= 0.")
        }
    }

    public static func interpolate(_ raw: String, args: [String: MCPJSONValue]) -> String {
        guard raw.contains("{{") else { return raw }
        var output = ""
        output.reserveCapacity(raw.count)
        var cursor = raw.startIndex
        while cursor < raw.endIndex {
            guard let openRange = raw.range(of: "{{", range: cursor..<raw.endIndex) else {
                output.append(contentsOf: raw[cursor..<raw.endIndex])
                break
            }
            output.append(contentsOf: raw[cursor..<openRange.lowerBound])
            let keyStart = openRange.upperBound
            guard let closeRange = raw.range(of: "}}", range: keyStart..<raw.endIndex) else {
                output.append(contentsOf: raw[openRange.lowerBound..<raw.endIndex])
                break
            }
            if let nestedOpen = raw.range(of: "{{", range: keyStart..<closeRange.lowerBound) {
                output.append(contentsOf: raw[openRange.lowerBound..<nestedOpen.lowerBound])
                cursor = nestedOpen.lowerBound
                continue
            }
            let key = String(raw[keyStart..<closeRange.lowerBound])
            if let value = args[key] {
                output.append(stringify(value))
            } else {
                output.append(contentsOf: raw[openRange.lowerBound..<closeRange.upperBound])
            }
            cursor = closeRange.upperBound
        }
        return output
    }

    public static func stringify(_ value: MCPJSONValue) -> String {
        switch value {
        case .null:
            return ""
        case .bool(let flag):
            return flag ? "true" : "false"
        case .int(let num):
            return String(num)
        case .double(let num):
            if num.rounded() == num && abs(num) < Double(Int.max) {
                return String(Int(num))
            }
            return String(num)
        case .string(let text):
            return text
        case .array, .object:
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return (try? encoder.encode(value)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        }
    }
}

// MARK: - Portable Bundle Storage & Export/Import

public enum MCPExtensionIOError: LocalizedError, Equatable, Sendable {
    case invalidBundleID(String)
    case invalidAssetName(String)
    case invalidManifest([String])
    case missingManifest(String)
    case assetTooLarge(String)
    case unsafePath(String)

    public var errorDescription: String? {
        switch self {
        case .invalidBundleID(let bundleID):
            return "Invalid app bundle identifier '\(bundleID)'."
        case .invalidAssetName(let asset):
            return "Invalid asset filename '\(asset)'."
        case .invalidManifest(let issues):
            return issues.joined(separator: "\n")
        case .missingManifest(let bundleID):
            return "No custom extension found for '\(bundleID)'."
        case .assetTooLarge(let asset):
            return "Extension asset '\(asset)' exceeds maximum allowed size."
        case .unsafePath(let detail):
            return "Unsafe extension path rejected: \(detail)"
        }
    }
}

public enum MCPExtensionBundleIO {
    public static let manifestFilename = "extension.json"
    public static let assetsDirectoryName = "assets"
    public static let resolverCacheFilename = ".resolver_cache.json"
    public static let maxAssetBytes = 512 * 1024
    public static let maxAssetsPerPackage = 32
    public static let maxImportFileBytes = 8 * 1024 * 1024

    public struct PortablePackage: Codable, Equatable, Sendable {
        public var schemaVersion: Int
        public var manifest: MCPAppExtensionManifest
        public var assets: [String: String]?

        public init(
            schemaVersion: Int = 1,
            manifest: MCPAppExtensionManifest,
            assets: [String: String]? = nil
        ) {
            self.schemaVersion = schemaVersion
            self.manifest = manifest
            self.assets = assets
        }
    }

    public static func defaultRootDirectory() -> URL {
        PlayTools.playCoverContainer.appendingPathComponent("MCPExtensions", isDirectory: true)
    }

    public static func bundleDirectory(bundleID: String, rootDir: URL) throws -> URL {
        guard MCPExtensionValidator.isValidBundleDirectoryName(bundleID) else {
            throw MCPExtensionIOError.invalidBundleID(bundleID)
        }
        let canonicalRoot = rootDir.resolvingSymlinksInPath().standardizedFileURL
        let candidate = canonicalRoot.appendingPathComponent(bundleID, isDirectory: true)
        guard candidate.deletingLastPathComponent() == canonicalRoot else {
            throw MCPExtensionIOError.unsafePath(bundleID)
        }
        var st = stat()
        if Darwin.lstat(candidate.path, &st) == 0 {
            guard (st.st_mode & S_IFMT) == S_IFDIR else {
                throw MCPExtensionIOError.unsafePath("Extension bundle directory cannot be a symlink or regular file.")
            }
        }
        return candidate
    }

    public static func assetURL(bundleID: String, assetName: String, rootDir: URL) -> URL? {
        guard MCPExtensionValidator.isValidBundleDirectoryName(bundleID),
              MCPExtensionValidator.isValidAssetName(assetName),
              let appDir = try? bundleDirectory(bundleID: bundleID, rootDir: rootDir) else {
            return nil
        }
        let assetsDir = appDir.appendingPathComponent(assetsDirectoryName, isDirectory: true)
        var st = stat()
        if Darwin.lstat(assetsDir.path, &st) == 0, (st.st_mode & S_IFMT) != S_IFDIR {
            return nil
        }
        let candidate = assetsDir.appendingPathComponent(assetName)
        guard candidate.deletingLastPathComponent().standardizedFileURL == assetsDir.standardizedFileURL else {
            return nil
        }
        return candidate
    }

    public static func listBundleIDs(rootDir: URL) -> [String] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: rootDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        var result: [String] = []
        for entry in entries {
            let name = entry.lastPathComponent
            guard MCPExtensionValidator.isValidBundleDirectoryName(name) else { continue }
            var st = stat()
            guard Darwin.lstat(entry.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { continue }
            let manifestURL = entry.appendingPathComponent(manifestFilename)
            if fm.fileExists(atPath: manifestURL.path) {
                result.append(name)
            }
        }
        return result.sorted()
    }

    public static func loadManifest(bundleID: String, rootDir: URL) throws -> MCPAppExtensionManifest? {
        let dir = try bundleDirectory(bundleID: bundleID, rootDir: rootDir)
        if FileManager.default.fileExists(atPath: dir.path) {
            try verifyDirectoryNoFollow(dir)
        }
        let manifestURL = dir.appendingPathComponent(manifestFilename)
        guard FileManager.default.fileExists(atPath: manifestURL.path) else {
            return nil
        }
        let data = try readContainedRegularFile(manifestURL, maxBytes: maxImportFileBytes)
        return try JSONDecoder().decode(MCPAppExtensionManifest.self, from: data)
    }

    public static func saveManifest(_ manifest: MCPAppExtensionManifest, rootDir: URL) throws {
        let issues = MCPExtensionValidator.validate(manifest)
        guard issues.isEmpty else {
            throw MCPExtensionIOError.invalidManifest(issues)
        }
        let fm = FileManager.default
        try fm.createDirectory(at: rootDir, withIntermediateDirectories: true)
        let dir = try bundleDirectory(bundleID: manifest.bundleID, rootDir: rootDir)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try verifyDirectoryNoFollow(dir)

        var stamped = manifest
        if stamped.updatedAt == nil {
            stamped.updatedAt = ISO8601DateFormatter().string(from: Date())
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(stamped)
        let manifestURL = dir.appendingPathComponent(manifestFilename)
        try data.write(to: manifestURL, options: [.atomic])
    }

    public static func deleteManifest(bundleID: String, rootDir: URL) throws {
        let dir = try bundleDirectory(bundleID: bundleID, rootDir: rootDir)
        if FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.removeItem(at: dir)
        }
    }

    public static func exportPortablePackage(
        bundleID: String,
        rootDir: URL,
        to destinationURL: URL
    ) throws {
        guard let manifest = try loadManifest(bundleID: bundleID, rootDir: rootDir) else {
            throw MCPExtensionIOError.missingManifest(bundleID)
        }
        let referencedAssets = Set(
            manifest.commands
                .flatMap(\.steps)
                .compactMap { $0.target?.asset }
                .filter { MCPExtensionValidator.isValidAssetName($0) }
        )
        var encodedAssets: [String: String] = [:]
        for assetName in referencedAssets.sorted().prefix(maxAssetsPerPackage) {
            if let url = assetURL(bundleID: bundleID, assetName: assetName, rootDir: rootDir),
               FileManager.default.fileExists(atPath: url.path) {
                let raw = try readContainedRegularFile(url, maxBytes: maxAssetBytes)
                encodedAssets[assetName] = raw.base64EncodedString()
            }
        }
        let pkg = PortablePackage(
            schemaVersion: 1,
            manifest: manifest,
            assets: encodedAssets.isEmpty ? nil : encodedAssets
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let outData = try encoder.encode(pkg)
        try outData.write(to: destinationURL, options: [.atomic])
    }

    @discardableResult
    public static func importPortablePackage(
        from sourceURL: URL,
        rootDir: URL,
        overrideBundleID: String? = nil
    ) throws -> MCPAppExtensionManifest {
        let raw = try readContainedRegularFile(sourceURL, maxBytes: maxImportFileBytes)
        let decoder = JSONDecoder()

        var manifest: MCPAppExtensionManifest
        var importedAssets: [String: Data] = [:]

        if let pkg = try? decoder.decode(PortablePackage.self, from: raw) {
            manifest = pkg.manifest
            if let assetsDict = pkg.assets {
                guard assetsDict.count <= maxAssetsPerPackage else {
                    throw MCPExtensionIOError.assetTooLarge("Exceeded \(maxAssetsPerPackage) assets in package.")
                }
                for (name, b64) in assetsDict {
                    guard MCPExtensionValidator.isValidAssetName(name) else {
                        throw MCPExtensionIOError.invalidAssetName(name)
                    }
                    guard let decoded = Data(base64Encoded: b64), decoded.count <= maxAssetBytes else {
                        throw MCPExtensionIOError.assetTooLarge(name)
                    }
                    importedAssets[name] = decoded
                }
            }
        } else {
            manifest = try decoder.decode(MCPAppExtensionManifest.self, from: raw)
        }

        if let overrideBundleID, !overrideBundleID.isEmpty {
            manifest.bundleID = overrideBundleID
        }
        let issues = MCPExtensionValidator.validate(manifest)
        guard issues.isEmpty else {
            throw MCPExtensionIOError.invalidManifest(issues)
        }

        try saveManifest(manifest, rootDir: rootDir)
        if !importedAssets.isEmpty {
            let appDir = try bundleDirectory(bundleID: manifest.bundleID, rootDir: rootDir)
            try verifyDirectoryNoFollow(appDir)
            let assetsDir = appDir.appendingPathComponent(assetsDirectoryName, isDirectory: true)
            try FileManager.default.createDirectory(at: assetsDir, withIntermediateDirectories: true)
            try verifyDirectoryNoFollow(assetsDir)
            for (name, data) in importedAssets {
                if let url = assetURL(bundleID: manifest.bundleID, assetName: name, rootDir: rootDir) {
                    var assetStat = stat()
                    if Darwin.lstat(url.path, &assetStat) == 0, (assetStat.st_mode & S_IFMT) == S_IFLNK {
                        throw MCPExtensionIOError.unsafePath(name)
                    }
                    try data.write(to: url, options: [.atomic])
                }
            }
        }
        return manifest
    }

    private static func verifyDirectoryNoFollow(_ url: URL) throws {
        let fd = Darwin.open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            throw MCPExtensionIOError.unsafePath(url.lastPathComponent)
        }
        Darwin.close(fd)
    }

    private static func readContainedRegularFile(_ url: URL, maxBytes: Int) throws -> Data {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { Darwin.close(fd) }
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size >= 0,
              st.st_size <= Int64(maxBytes) else {
            throw MCPExtensionIOError.unsafePath(url.lastPathComponent)
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        return try handle.readToEnd() ?? Data()
    }
}

// MARK: - AI Authoring Guide & Prompt Helpers

public enum MCPExtensionGuide {
    public static let resourceURI = "macover://guide/app-extensions"
    public static let promptName = "author_app_extension"

    public static let guideText = """
    # MacOver Per-App Extension Authoring Guide

    Custom per-app extensions distill repeatable multi-step UI or API flows into reusable
    `macover_ext` commands so future runs consume a tiny fraction of context tokens.

    ## Core Rules (Keep Recipes Engine-Agnostic)
    1. **Express intent, never engine internals**:
       - Specify targets with `{ "text": "...", "area": "bottom" }`, `{ "near": "Label", "side": "right" }`,
         `{ "asset": "icon.png", "area": "top_right" }`, or normalized `{ "point": { "x": 0.5, "y": 0.85 } }`.
       - NEVER store transient screen refs (`r2e5`), raw pixel coordinates, or underlying engine names.
    2. **Capture assets only for unlabelled icons**:
       - For unlabelled icon buttons, run `macover_ext(op: "capture_asset", bundleID: "...",
         assetName: "close.png", region: { x, y, w, h })` once and reference `{ "asset": "close.png" }`.
    3. **Use `optional: true` on transient popups**:
       - Dismiss daily banners or promotional modals cleanly without breaking the main flow.
    4. **Require user confirmation for sensitive actions**:
       - Set `"requiresConfirmation": true` for payments, account deletion, credentials, or submits.
    5. **Verify before saving**:
       - Explore first with `macover_ui_snapshot`, `macover_act`, or `macover_network`, then run
         `validate`, `put`, and `run` on `macover_ext`.

    ## Example Manifest
    ```json
    {
      "schemaVersion": 1,
      "bundleID": "com.example.app",
      "displayName": "Sample App",
      "commands": [
        {
          "name": "daily_checkin",
          "title": "Daily Check-in",
          "description": "Open rewards tab, claim check-in, and return updated status.",
          "enabled": true,
          "requiresConfirmation": false,
          "steps": [
            { "do": "tap", "target": { "area": "center", "asset": "popup.png" }, "optional": true },
            { "do": "tap", "target": { "text": "Rewards", "area": "bottom" } },
            { "do": "wait", "until": { "text": "Claim" }, "timeoutMs": 6000 },
            { "do": "tap", "target": { "text": "Claim" } },
            { "do": "read", "target": { "near": "Streak", "side": "right" }, "saveAs": "streak" }
          ]
        }
      ]
    }
    ```
    """

    public static func authoringPrompt(
        bundleID: String,
        appName: String?,
        goal: String?
    ) -> String {
        let display = (appName?.isEmpty == false) ? "\(appName ?? bundleID) (\(bundleID))" : bundleID
        let goalLine = (goal?.isEmpty == false)
            ? "Target workflow to automate: \(goal ?? "")\n\n"
            : "Inspect the current screen or ask me which repeatable flow to automate.\n\n"
        return """
        Help me create or update a custom MacOver MCP extension command for \(display).
        \(goalLine)Please follow these steps using the MacOver MCP tools:
        1. Call `macover_ext(op: "guide")` and `macover_ext(op: "get", bundleID: "\(bundleID)")`.
        2. Launch the app (`macover_apps`) and explore the flow once with `macover_ui_snapshot`,
           `macover_act`, `macover_wait`, or `macover_network`. Note that screen perception handles
           apps both with and without Accessibility support automatically.
        3. Distill the verified flow into abstract steps using `text`, `near`/`side`, `area`/`region`,
           or `capture_asset` (for unlabelled icons). Avoid transient refs or raw pixel coordinates.
        4. Mark sensitive actions with `"requiresConfirmation": true`.
        5. Run `macover_ext(op: "validate")`, save via `put`, and verify live with `run`.
        """
    }
}
