import Compression
import Darwin
import Foundation
import MachO
import MacOverVPhone
import PlayCoverCore
import PlayCoverMachO

public enum MCPCLIError: LocalizedError, Equatable, Sendable {
    case zipArchiveError(String)
    case invalidDestination(String)

    public var errorDescription: String? {
        switch self {
        case .zipArchiveError(let detail):
            return "ZIP archive error: \(detail)"
        case .invalidDestination(let detail):
            return "Invalid destination path: \(detail)"
        }
    }
}

public struct MCPCLIServerConfig: Sendable {
    public static let defaultRequestTimeoutSeconds: Double = 65.0

    public let sessionURL: URL
    public let applicationsDirectory: URL
    public let requestTimeoutSeconds: Double

    public init(
        sessionURL: URL = MCPDaemonSessionFile.defaultURL(),
        applicationsDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Containers/app.makedie.MacOver/Applications", isDirectory: true),
        requestTimeoutSeconds: Double = defaultRequestTimeoutSeconds
    ) {
        self.sessionURL = sessionURL
        self.applicationsDirectory = applicationsDirectory
        self.requestTimeoutSeconds = max(Self.defaultRequestTimeoutSeconds, requestTimeoutSeconds)
    }
}

public enum MCPSettingsPatchPolicy {
    public static let immutableKeys: Set<String> = [
        "bundleIdentifier",
        "mitmRuntimePort",
        "storedHasIntrospection",
        "storedHasIosFrameworks",
        "originalBundleName",
        "originalMinimumOSVersion",
        "version"
    ]

    public static let blockedSecurityKeys: Set<String> = [
        "externalProxyHost",
        "externalProxyPort",
        "externalProxyProtocol",
        "mitmAllowLoopbackMapRemote",
        "mitmAllowPinningBypass",
        "playChainDebugging",
        "bypass",
        "enableCustomCertificates",
        "hideProxyFromApp",
        "interceptInlineSyscalls",
        "enableAutomationBridge",
        "networkRewriteRules",
        "allowHostUserFolders",
        "allowDeviceMediaEntitlements",
        "allowPersonalInfoEntitlements",
        "allowNetworkServerEntitlement",
        "openWithLLDB",
        "openLLDBWithTerminal"
    ]

    public static let allowedProxyModes: Set<String> = [
        "direct",
        "builtInMITM"
    ]

    private enum ExpectedFieldKind {
        case bool
        case int
        case number
        case string
        case stringArray
        case object
        case objectArray
    }

    private static let schemaFieldKinds: [String: ExpectedFieldKind] = {
        var kinds: [String: ExpectedFieldKind] = [:]
        for child in Mirror(reflecting: AppSettingsData()).children {
            guard let label = child.label else { continue }
            switch child.value {
            case is Bool:
                kinds[label] = .bool
            case is Int:
                kinds[label] = .int
            case is Float, is Double:
                kinds[label] = .number
            case is String, is StrictViewportOrientation, is StrictViewportScaleMode:
                kinds[label] = .string
            case is [String]:
                kinds[label] = .stringArray
            case is DiscordActivity:
                kinds[label] = .object
            case is [VirtualLocationPreset], is [NetworkRewriteRule]:
                kinds[label] = .objectArray
            default:
                break
            }
        }
        return kinds
    }()

    public static func defaultSettingsDictionary() -> [String: MCPJSONValue] {
        guard let data = try? JSONEncoder().encode(AppSettingsData()),
              let val = try? JSONDecoder().decode(MCPJSONValue.self, from: data),
              let dict = val.objectValue else {
            return [:]
        }
        return dict
    }

    public static func validate(
        patch: [String: MCPJSONValue],
        knownKeys: Set<String>
    ) -> String? {
        validate(patch: patch, knownKeys: knownKeys, schemaDefaults: defaultSettingsDictionary())
    }

    public static func validate(
        patch: [String: MCPJSONValue],
        knownKeys: Set<String>,
        schemaDefaults: [String: MCPJSONValue]
    ) -> String? {
        for (key, value) in patch {
            if immutableKeys.contains(key) {
                return "Setting '\(key)' is immutable via MCP."
            }
            if blockedSecurityKeys.contains(key) {
                return "Setting '\(key)' is security-restricted and cannot be modified via MCP."
            }
            if !knownKeys.contains(key) {
                return "Unknown setting key '\(key)'."
            }
            if let typeError = validateValueType(key: key, value: value, schemaDefaults: schemaDefaults) {
                return typeError
            }
            if key == "networkProxyMode" {
                guard let mode = value.stringValue, allowedProxyModes.contains(mode) else {
                    return "Setting 'networkProxyMode' only permits 'direct' or 'builtInMITM' via MCP."
                }
            }
        }
        return nil
    }

    private static func validateValueType(
        key: String,
        value: MCPJSONValue,
        schemaDefaults: [String: MCPJSONValue]
    ) -> String? {
        if let expectedKind = schemaFieldKinds[key] {
            switch expectedKind {
            case .bool:
                guard value.boolValue != nil else {
                    return "Setting '\(key)' expects a boolean value."
                }
            case .int:
                guard value.intValue != nil else {
                    return "Setting '\(key)' expects an integer value."
                }
            case .number:
                guard let num = value.doubleValue, num.isFinite else {
                    return "Setting '\(key)' expects a finite numeric value."
                }
            case .string:
                guard value.stringValue != nil else {
                    return "Setting '\(key)' expects a string value."
                }
            case .stringArray:
                guard let arr = value.arrayValue, arr.allSatisfy({ $0.stringValue != nil }) else {
                    return "Setting '\(key)' expects an array of strings."
                }
            case .object:
                guard value.objectValue != nil else {
                    return "Setting '\(key)' expects a JSON object."
                }
                if key == "discordActivity",
                   let data = try? JSONEncoder().encode(value),
                   let rawObj = value.objectValue {
                    if let enableVal = rawObj["enable"], enableVal.boolValue == nil {
                        return "Setting 'discordActivity.enable' expects a boolean value."
                    }
                    for strKey in ["applicationID", "details", "state", "largeImageKey"] {
                        if let fieldVal = rawObj[strKey], fieldVal.stringValue == nil {
                            return "Setting 'discordActivity.\(strKey)' expects a string value."
                        }
                    }
                    if (try? JSONDecoder().decode(DiscordActivity.self, from: data)) == nil {
                        return "Setting 'discordActivity' does not match expected schema."
                    }
                }
            case .objectArray:
                guard let arr = value.arrayValue, arr.allSatisfy({ $0.objectValue != nil }) else {
                    return "Setting '\(key)' expects an array of objects."
                }
                if key == "virtualLocationFavorites",
                   let data = try? JSONEncoder().encode(value),
                   (try? JSONDecoder().decode([VirtualLocationPreset].self, from: data)) == nil {
                    return "Setting 'virtualLocationFavorites' does not match expected schema."
                }
            }
            return nil
        }

        guard let defaultVal = schemaDefaults[key] else { return nil }
        switch defaultVal {
        case .bool:
            guard value.boolValue != nil else { return "Setting '\(key)' expects a boolean value." }
        case .int:
            guard value.intValue != nil else { return "Setting '\(key)' expects an integer value." }
        case .double:
            guard let num = value.doubleValue, num.isFinite else {
                return "Setting '\(key)' expects a finite numeric value."
            }
        case .string:
            guard value.stringValue != nil else { return "Setting '\(key)' expects a string value." }
        case .array:
            guard value.arrayValue != nil else { return "Setting '\(key)' expects an array value." }
        case .object:
            guard value.objectValue != nil else { return "Setting '\(key)' expects an object value." }
        case .null:
            break
        }
        return nil
    }
}

public enum MCPKeymapNameValidator {
    public static func isValidName(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed == name, name.count <= 128 else {
            return false
        }
        if name.hasPrefix(".") || name.contains("..") {
            return false
        }
        if name.contains("/") || name.contains("\\") || name.contains(":") {
            return false
        }
        for scalar in name.unicodeScalars where scalar.value < 0x20 || scalar.value == 0x7F {
            return false
        }
        return true
    }

    public static func resolvedPlistURL(
        name: String,
        in baseDirectory: URL,
        keymappingRoot: URL? = nil
    ) -> URL? {
        guard isValidName(name) else { return nil }

        // Open baseDirectory with O_DIRECTORY | O_NOFOLLOW so baseDirectory itself cannot be a symlink.
        let baseFD = Darwin.open(baseDirectory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard baseFD >= 0 else {
            return nil
        }
        defer { Darwin.close(baseFD) }

        var baseStat = stat()
        guard Darwin.fstat(baseFD, &baseStat) == 0,
              (baseStat.st_mode & S_IFMT) == S_IFDIR,
              baseStat.st_uid == getuid() else {
            return nil
        }

        if let keymappingRoot {
            let rootFD = Darwin.open(keymappingRoot.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard rootFD >= 0 else {
                return nil
            }
            defer { Darwin.close(rootFD) }

            var rootStat = stat()
            guard Darwin.fstat(rootFD, &rootStat) == 0,
                  (rootStat.st_mode & S_IFMT) == S_IFDIR,
                  rootStat.st_uid == getuid() else {
                return nil
            }

            let canonicalRoot = keymappingRoot.resolvingSymlinksInPath().standardizedFileURL
            let canonicalBase = baseDirectory.resolvingSymlinksInPath().standardizedFileURL
            let rootPrefix = canonicalRoot.path.hasSuffix("/") ? canonicalRoot.path : canonicalRoot.path + "/"
            guard canonicalBase.path.hasPrefix(rootPrefix),
                  canonicalBase.path != canonicalRoot.path else {
                return nil
            }

            // Verify every component between canonicalRoot and baseDirectory has no symlinks.
            let relativePart = String(canonicalBase.path.dropFirst(rootPrefix.count))
            let components = relativePart.split(separator: "/").map(String.init)
            guard !components.isEmpty else { return nil }
            var cursorFD = rootFD
            var ownedFDs: [Int32] = []
            defer {
                for fd in ownedFDs {
                    Darwin.close(fd)
                }
            }
            for comp in components {
                guard !comp.isEmpty, comp != ".", comp != ".." else { return nil }
                let nextFD = Darwin.openat(cursorFD, comp, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard nextFD >= 0 else { return nil }
                ownedFDs.append(nextFD)
                var compStat = stat()
                guard Darwin.fstat(nextFD, &compStat) == 0,
                      (compStat.st_mode & S_IFMT) == S_IFDIR,
                      compStat.st_uid == getuid() else {
                    return nil
                }
                cursorFD = nextFD
            }
        }

        let filename = "\(name).plist"
        var fileStat = stat()
        if Darwin.fstatat(baseFD, filename, &fileStat, AT_SYMLINK_NOFOLLOW) == 0 {
            guard (fileStat.st_mode & S_IFMT) == S_IFREG,
                  fileStat.st_uid == getuid() else {
                return nil
            }
        }

        let canonicalBase = baseDirectory.resolvingSymlinksInPath().standardizedFileURL
        let candidate = canonicalBase.appendingPathComponent(filename)
        guard candidate.standardizedFileURL.deletingLastPathComponent() == canonicalBase else {
            return nil
        }
        return candidate
    }
}

public enum MCPDiagnosticsFilter {
    private static let redactedLogSubstrings: [String] = [
        "macover_automation_token",
        "vphone_api_token",
        "authorization:",
        "proxy-authorization:",
        "bearer ",
        "set-cookie:",
        "cookie:",
        "api_key",
        "apikey",
        "\"api_key\":",
        "\"apikey\":",
        "\"password\":",
        "\"secret\":",
        "\"token\":",
        "\"access_token\":",
        "\"refresh_token\":",
        "password:",
        "secret:",
        "token:",
        "x-api-key",
        "hf_token",
        "password=",
        "secret=",
        "token=",
        "sk-",
        "ghp_",
        "github_pat_",
        "akia",
        "eyj",
        "<key>com.apple.",
        "com.apple.security.",
        "entitlements"
    ]

    public static func isRedactedLogLine(_ line: String) -> Bool {
        let lower = line.lowercased()
        return redactedLogSubstrings.contains(where: { lower.contains($0) })
    }

    public static func redactLogText(_ rawText: String) -> String {
        guard !rawText.isEmpty else { return rawText }
        return rawText
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { segment in
                let line = String(segment)
                return isRedactedLogLine(line) ? "[redacted]" : line
            }
            .joined(separator: "\n")
    }

    public static func filterScopedLogLines(
        rawLog: String,
        bundleID: String,
        appName: String,
        appBundleFilename: String? = nil,
        userFilter: String? = nil,
        limit: Int = 80
    ) -> [String] {
        let budget = max(10, min(400, limit))
        let scopeNeedles = [bundleID, appName, appBundleFilename ?? ""]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { $0.count >= 3 }
        guard !scopeNeedles.isEmpty else { return [] }

        let customFilter = userFilter?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let lines = rawLog.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let matched = lines.filter { line in
            if isRedactedLogLine(line) {
                return false
            }
            let lower = line.lowercased()
            guard scopeNeedles.contains(where: { lower.contains($0) }) else {
                return false
            }
            if let customFilter, !customFilter.isEmpty {
                return lower.contains(customFilter)
            }
            return true
        }
        return Array(matched.suffix(budget))
    }

    public static func matchesCrashReport(
        fileURL: URL,
        executableName: String,
        bundleID: String
    ) -> Bool {
        guard !executableName.isEmpty else { return false }
        let ext = fileURL.pathExtension.lowercased()
        guard ext == "ips" || ext == "crash" || ext == "diag" else {
            return false
        }
        var st = Darwin.stat()
        guard Darwin.lstat(fileURL.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            return false
        }
        let filename = fileURL.lastPathComponent
        guard filename.hasPrefix("\(executableName)-") || filename.hasPrefix("\(executableName)_") else {
            return false
        }
        if ext == "ips", let headerBundleID = readIPSHeaderBundleID(at: fileURL) {
            return headerBundleID == bundleID
        }
        return true
    }

    private static func readIPSHeaderBundleID(at url: URL) -> String? {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var buf = [UInt8](repeating: 0, count: 16 * 1024)
        let n = buf.withUnsafeMutableBytes { rawBuf -> Int in
            guard let base = rawBuf.baseAddress else { return -1 }
            return Darwin.read(fd, base, rawBuf.count)
        }
        guard n > 0 else { return nil }
        let prefixData = Data(buf[0..<n])
        let firstLineData: Data
        if let nl = prefixData.firstIndex(of: 0x0A) {
            firstLineData = Data(prefixData[..<nl])
        } else {
            firstLineData = prefixData
        }
        guard let obj = try? JSONSerialization.jsonObject(with: firstLineData) as? [String: Any] else {
            return nil
        }
        if let bid = obj["bundleID"] as? String, !bid.isEmpty {
            return bid
        }
        if let appName = obj["app_name"] as? String, appName == obj["bundleID"] as? String {
            return appName
        }
        return nil
    }
}

public enum MCPAgentPluginExporter {
    public static func export(
        from sourceDir: URL,
        to destination: URL,
        executablePath: String,
        protectedBundleURL: URL? = Bundle.main.bundleURL
    ) throws {
        let fm = FileManager.default
        let canonicalSource = canonicalPathForContainment(sourceDir)
        let canonicalDest = canonicalPathForContainment(destination)

        if isSameOrInside(canonicalDest, parent: canonicalSource)
            || isSameOrInside(canonicalSource, parent: canonicalDest) {
            throw MCPCLIError.invalidDestination(
                "Export destination cannot overlap the built-in plugin source directory."
            )
        }

        if let protectedBundleURL {
            let canonicalBundle = canonicalPathForContainment(protectedBundleURL)
            if isSameOrInside(canonicalDest, parent: canonicalBundle)
                || isSameOrInside(canonicalBundle, parent: canonicalDest) {
                throw MCPCLIError.invalidDestination(
                    "Export destination cannot point inside or overwrite the MacOver application bundle."
                )
            }
        }

        let parentDir = destination.deletingLastPathComponent()
        try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)

        let stagingRoot = parentDir.appendingPathComponent(
            ".macover-plugin-stage-\(UUID().uuidString)",
            isDirectory: true
        )
        try fm.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stagingRoot) }

        let stagedPlugin = stagingRoot.appendingPathComponent(destination.lastPathComponent, isDirectory: true)
        try fm.copyItem(at: sourceDir, to: stagedPlugin)

        let configPayload: [String: Any] = [
            "mcpServers": [
                "macover": [
                    "command": executablePath,
                    "args": []
                ]
            ]
        ]
        let configData = try JSONSerialization.data(
            withJSONObject: configPayload,
            options: [.prettyPrinted, .sortedKeys]
        )
        let configURL = stagedPlugin.appendingPathComponent("mcp_config.json")
        try configData.write(to: configURL, options: [.atomic])

        if fm.fileExists(atPath: destination.path) {
            _ = try fm.replaceItemAt(destination, withItemAt: stagedPlugin)
        } else {
            try fm.moveItem(at: stagedPlugin, to: destination)
        }
    }

    static func canonicalPathForContainment(_ url: URL) -> String {
        var current = url.standardizedFileURL
        for _ in 0..<16 {
            let resolved = resolveSymlinkComponentIncludingDangling(in: current)
            if resolved.path == current.path {
                break
            }
            current = resolved
        }
        return resolveViaExistingAncestor(current).standardizedFileURL.path
    }

    private static func resolveSymlinkComponentIncludingDangling(in url: URL) -> URL {
        let parts = url.pathComponents
        guard !parts.isEmpty else { return url }
        var prefix = ""
        for idx in parts.indices {
            let component = parts[idx]
            if idx == 0 && component == "/" {
                prefix = "/"
                continue
            }
            prefix = prefix == "/" ? "/" + component : prefix + "/" + component
            var st = Darwin.stat()
            if Darwin.lstat(prefix, &st) == 0, (st.st_mode & S_IFMT) == S_IFLNK,
               let target = readSymlinkTarget(atPath: prefix) {
                let targetBase: URL = target.hasPrefix("/")
                    ? URL(fileURLWithPath: target)
                    : URL(fileURLWithPath: prefix).deletingLastPathComponent().appendingPathComponent(target)
                var rebuilt = targetBase
                for restIdx in parts.index(after: idx)..<parts.endIndex {
                    rebuilt.appendPathComponent(parts[restIdx])
                }
                return rebuilt.standardizedFileURL
            }
        }
        return url
    }

    private static func readSymlinkTarget(atPath path: String) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let count = Darwin.readlink(path, &buffer, buffer.count - 1)
        guard count > 0 else { return nil }
        buffer[count] = 0
        let bytes = buffer.prefix(count).map { UInt8(bitPattern: $0) }
        return String(data: Data(bytes), encoding: .utf8)
    }

    private static func resolveViaExistingAncestor(_ url: URL) -> URL {
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) {
            return url.resolvingSymlinksInPath().standardizedFileURL
        }
        var tailComponents: [String] = []
        var cursor = url.standardizedFileURL
        while !fm.fileExists(atPath: cursor.path) {
            let parent = cursor.deletingLastPathComponent()
            if parent.path == cursor.path {
                break
            }
            tailComponents.append(cursor.lastPathComponent)
            cursor = parent
        }
        var resolved = cursor.resolvingSymlinksInPath().standardizedFileURL
        for component in tailComponents.reversed() {
            resolved.appendPathComponent(component)
        }
        return resolved.standardizedFileURL
    }

    static func isSameOrInside(_ childPath: String, parent parentPath: String) -> Bool {
        let normChild = childPath.count > 1 && childPath.hasSuffix("/") ? String(childPath.dropLast()) : childPath
        let normParent = parentPath.count > 1 && parentPath.hasSuffix("/") ? String(parentPath.dropLast()) : parentPath
        return normChild == normParent || normChild.hasPrefix(normParent + "/")
    }
}

public enum MCPAgentSkillLinker {
    public static let defaultSkillName = "cover-use"

    public static func installPrompt(skillsDirectoryPath: String) -> String {
        let trimmed = skillsDirectoryPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = trimmed.isEmpty ? "/Applications/MacOver.app/Contents/Resources/Skills/" : trimmed
        let normalized = base.hasSuffix("/") ? base : base + "/"
        return "Install the skill from the \(normalized) directory using a symbolic link "
            + "to ensure the skill can be updated along with the application bundle."
    }

    public static func resolveSkillsDirectory(in bundleURL: URL) -> URL {
        let fm = FileManager.default
        let primary = bundleURL.appendingPathComponent("Contents/Resources/Skills", isDirectory: true)
        if fm.fileExists(atPath: primary.appendingPathComponent("\(defaultSkillName)/SKILL.md").path) {
            return primary
        }
        let fallback = bundleURL.appendingPathComponent(
            "Contents/Resources/AgentPlugin/macover-cover-use/skills",
            isDirectory: true
        )
        if fm.fileExists(atPath: fallback.appendingPathComponent("\(defaultSkillName)/SKILL.md").path) {
            return fallback
        }
        return URL(fileURLWithPath: "/Applications/MacOver.app/Contents/Resources/Skills", isDirectory: true)
    }

    public static func linkSkill(
        skillName: String = defaultSkillName,
        from skillsDirectory: URL,
        into targetDirectory: URL,
        protectedBundleURL: URL? = Bundle.main.bundleURL
    ) throws -> URL {
        guard MCPKeymapNameValidator.isValidName(skillName) else {
            throw MCPCLIError.invalidDestination("Invalid skill name '\(skillName)'.")
        }

        let fm = FileManager.default
        let sourceSkillDir = skillsDirectory
            .appendingPathComponent(skillName, isDirectory: true)
            .standardizedFileURL
        let sourceSkillFile = sourceSkillDir.appendingPathComponent("SKILL.md")
        guard fm.fileExists(atPath: sourceSkillFile.path) else {
            throw MCPCLIError.invalidDestination(
                "Built-in skill '\(skillName)' not found at \(sourceSkillDir.path)."
            )
        }

        let cleanTarget = targetDirectory.standardizedFileURL
        let rawLinkURL: URL = cleanTarget.lastPathComponent == skillName
            ? cleanTarget
            : cleanTarget.appendingPathComponent(skillName, isDirectory: false)
        let linkURL = URL(fileURLWithPath: rawLinkURL.path, isDirectory: false)

        // Canonicalize the parent directory rather than following an existing leaf symlink,
        // so re-linking an existing symlink pointing into MacOver.app remains idempotent.
        let canonicalParent = MCPAgentPluginExporter.canonicalPathForContainment(
            linkURL.deletingLastPathComponent()
        )
        let canonicalDest = URL(fileURLWithPath: canonicalParent, isDirectory: true)
            .appendingPathComponent(linkURL.lastPathComponent)
            .path
        let canonicalSkillsDir = MCPAgentPluginExporter.canonicalPathForContainment(skillsDirectory)
        let canonicalSourceSkill = MCPAgentPluginExporter.canonicalPathForContainment(sourceSkillDir)

        if MCPAgentPluginExporter.isSameOrInside(canonicalDest, parent: canonicalSkillsDir)
            || MCPAgentPluginExporter.isSameOrInside(canonicalSkillsDir, parent: canonicalDest)
            || MCPAgentPluginExporter.isSameOrInside(canonicalDest, parent: canonicalSourceSkill)
            || MCPAgentPluginExporter.isSameOrInside(canonicalSourceSkill, parent: canonicalDest) {
            throw MCPCLIError.invalidDestination(
                "Skill link destination cannot overlap the built-in Skills directory."
            )
        }

        if let protectedBundleURL {
            let canonicalBundle = MCPAgentPluginExporter.canonicalPathForContainment(protectedBundleURL)
            if MCPAgentPluginExporter.isSameOrInside(canonicalDest, parent: canonicalBundle)
                || MCPAgentPluginExporter.isSameOrInside(canonicalBundle, parent: canonicalDest) {
                throw MCPCLIError.invalidDestination(
                    "Skill link destination cannot point inside or overwrite the MacOver application bundle."
                )
            }
        }

        let parentDir = URL(fileURLWithPath: canonicalParent, isDirectory: true)
        try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)

        let dirFD = Darwin.open(canonicalParent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dirFD >= 0 else {
            throw MCPCLIError.invalidDestination(
                "Skill link parent directory '\(canonicalParent)' cannot be opened safely (errno \(errno))."
            )
        }
        defer { Darwin.close(dirFD) }

        let entryName = linkURL.lastPathComponent
        var st = Darwin.stat()
        if Darwin.fstatat(dirFD, entryName, &st, AT_SYMLINK_NOFOLLOW) == 0 {
            guard (st.st_mode & S_IFMT) == S_IFLNK else {
                throw MCPCLIError.invalidDestination(
                    "Destination '\(linkURL.path)' already exists and is not a symbolic link. "
                        + "Remove or rename it first."
                )
            }
            let tempName = ".\(entryName).tmp-\(UUID().uuidString)"
            guard Darwin.symlinkat(sourceSkillDir.path, dirFD, tempName) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            if Darwin.renameat(dirFD, tempName, dirFD, entryName) != 0 {
                let err = errno
                _ = Darwin.unlinkat(dirFD, tempName, 0)
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
            }
        } else {
            guard errno == ENOENT else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            guard Darwin.symlinkat(sourceSkillDir.path, dirFD, entryName) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        }
        return linkURL
    }
}

public final class MCPCLIRunner: Sendable {
    private static let inspectionQueue = DispatchQueue(
        label: "app.makedie.MacOver.MCPCLIRunner.inspect",
        qos: .utility,
        attributes: .concurrent
    )
    private static let ioQueue = DispatchQueue(
        label: "app.makedie.MacOver.MCPCLIRunner.io",
        qos: .userInitiated,
        attributes: .concurrent
    )

    private struct StdioFrameStep: Sendable {
        let frame: (payload: Data, mode: MCPFramingMode)?
        let rpcError: MCPRPCError?
        let updatedBuffer: Data
        let updatedMode: MCPFramingMode
    }

    private let config: MCPCLIServerConfig
    private let containerManager: MCContainerManager
    private let isMCPEnabledOffline: @Sendable () -> Bool
    private let persistentClient = MCPPersistentLoopbackClient()
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    deinit {
        persistentClient.close()
    }

    public init(
        config: MCPCLIServerConfig = MCPCLIServerConfig(),
        containerManager: MCContainerManager = MCContainerManager(),
        isMCPEnabledOffline: @escaping @Sendable () -> Bool = MCPCLIRunner.defaultMCPEnabledOfflineCheck
    ) {
        self.config = config
        self.containerManager = containerManager
        self.isMCPEnabledOffline = isMCPEnabledOffline
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        self.encoder = enc
        self.decoder = JSONDecoder()
    }

    public static func defaultMCPEnabledOfflineCheck() -> Bool {
        let defaults = UserDefaults(suiteName: "app.makedie.MacOver") ?? .standard
        return defaults.bool(forKey: "mcp.server.enabled")
    }

    public static func run() async {
        let runner = MCPCLIRunner()
        await runner.runStdioLoop(
            input: FileHandle.standardInput,
            output: FileHandle.standardOutput
        )
    }

    public func effectiveRequestTimeoutSeconds(
        for toolName: String,
        arguments: [String: MCPJSONValue]
    ) -> Double {
        var timeout = max(MCPCLIServerConfig.defaultRequestTimeoutSeconds, config.requestTimeoutSeconds)
        if toolName == "macover_wait", let waitMs = arguments.int("timeoutMs") {
            let boundedMs = max(100, min(60_000, waitMs))
            timeout = max(timeout, Double(boundedMs) / 1000.0 + 10.0)
        } else if toolName == "macover_apps",
                  let op = arguments.string("op"),
                  op == "launch" || op == "restart" {
            timeout = max(timeout, 180.0)
        } else if toolName == "macover_ext", arguments.string("op") == "run" {
            timeout = max(timeout, 120.0)
        } else if toolName == "macover_cli" {
            timeout = max(timeout, MCPCLICommandExecutor.recommendedTimeoutSeconds(forArguments: arguments) + 30.0)
        }
        return timeout
    }

    public func runStdioLoop(input: FileHandle, output: FileHandle) async {
        var buffer = Data()
        var activeMode: MCPFramingMode = .ndjson
        while true {
            do {
                let currentBuffer = buffer
                let currentMode = activeMode
                let step: StdioFrameStep = try await withCheckedThrowingContinuation { cont in
                    Self.ioQueue.async {
                        var workBuffer = currentBuffer
                        var workMode = currentMode
                        do {
                            let parsed = try MCPStdioFramer.readNextFrame(
                                from: input,
                                buffer: &workBuffer,
                                activeMode: &workMode
                            )
                            cont.resume(returning: StdioFrameStep(
                                frame: parsed,
                                rpcError: nil,
                                updatedBuffer: workBuffer,
                                updatedMode: workMode
                            ))
                        } catch let rpcError as MCPRPCError {
                            cont.resume(returning: StdioFrameStep(
                                frame: nil,
                                rpcError: rpcError,
                                updatedBuffer: workBuffer,
                                updatedMode: workMode
                            ))
                        } catch {
                            cont.resume(throwing: error)
                        }
                    }
                }
                buffer = step.updatedBuffer
                activeMode = step.updatedMode
                if let rpcError = step.rpcError {
                    let response = MCPRPCResponse(id: nil, error: rpcError)
                    if let data = try? encoder.encode(response) {
                        try? output.write(contentsOf: MCPStdioFramer.encodeFrame(data, mode: activeMode))
                    }
                    continue
                }
                guard let frame = step.frame else {
                    return
                }
                if let response = await handleFramePayload(frame.payload) {
                    let data = try encoder.encode(response)
                    let encodedFrame = MCPStdioFramer.encodeFrame(data, mode: frame.mode)
                    try output.write(contentsOf: encodedFrame)
                }
            } catch {
                fputs("macover-mcp I/O error: \(error.localizedDescription)\n", stderr)
                return
            }
        }
    }

    public func handleFramePayload(_ payload: Data) async -> MCPRPCResponse? {
        let request: MCPRPCRequest
        do {
            request = try decoder.decode(MCPRPCRequest.self, from: payload)
        } catch {
            return MCPRPCResponse(id: nil, error: .parseError(error.localizedDescription))
        }

        // JSON-RPC 2.0 §4.1: notifications (omitted id) MUST NOT receive a response.
        if request.id == nil {
            return nil
        }

        switch request.method {
        case "initialize":
            let requested = request.params?.objectValue?.string("protocolVersion")
            return MCPRPCResponse(id: request.id, result: MCPProtocol.makeInitializeResult(requestedVersion: requested))

        case "ping":
            return MCPRPCResponse(id: request.id, result: .object([:]))

        case "tools/list":
            return MCPRPCResponse(id: request.id, result: MCPToolRegistry.toolsListPayload())

        case "prompts/list":
            return MCPRPCResponse(
                id: request.id,
                result: .object([
                    "prompts": .array([
                        .object([
                            "name": .string(MCPExtensionGuide.promptName),
                            "description": .string(
                                "Explore an app and create a custom MacOver MCP extension command."
                            ),
                            "arguments": .array([
                                .object([
                                    "name": .string("bundleID"),
                                    "description": .string("Target iOS app bundle identifier"),
                                    "required": .bool(true)
                                ]),
                                .object([
                                    "name": .string("appName"),
                                    "description": .string("Optional app display name"),
                                    "required": .bool(false)
                                ]),
                                .object([
                                    "name": .string("goal"),
                                    "description": .string("Optional workflow goal to automate"),
                                    "required": .bool(false)
                                ])
                            ])
                        ])
                    ])
                ])
            )

        case "prompts/get":
            guard let params = request.params?.objectValue,
                  let promptName = params.string("name") else {
                return MCPRPCResponse(id: request.id, error: .invalidParams("Missing prompt name"))
            }
            guard promptName == MCPExtensionGuide.promptName else {
                return MCPRPCResponse(id: request.id, error: .invalidParams("Unknown prompt '\(promptName)'"))
            }
            let promptArgs = params["arguments"]?.objectValue ?? [:]
            guard let bundleID = promptArgs.string("bundleID"), !bundleID.isEmpty else {
                return MCPRPCResponse(id: request.id, error: .invalidParams("Missing required 'bundleID' argument"))
            }
            let promptText = MCPExtensionGuide.authoringPrompt(
                bundleID: bundleID,
                appName: promptArgs.string("appName"),
                goal: promptArgs.string("goal")
            )
            return MCPRPCResponse(
                id: request.id,
                result: .object([
                    "description": .string("Author a custom MacOver app extension for \(bundleID)"),
                    "messages": .array([
                        .object([
                            "role": .string("user"),
                            "content": .object([
                                "type": .string("text"),
                                "text": .string(promptText)
                            ])
                        ])
                    ])
                ])
            )

        case "resources/list":
            return MCPRPCResponse(
                id: request.id,
                result: .object([
                    "resources": .array([
                        .object([
                            "uri": .string(MCPExtensionGuide.resourceURI),
                            "name": .string("MacOver App Extension Authoring Guide"),
                            "description": .string(
                                "Specification and examples for authoring custom per-app MacOver MCP commands."
                            ),
                            "mimeType": .string("text/markdown")
                        ]),
                        .object([
                            "uri": .string(MCPCLIGuide.resourceURI),
                            "name": .string("MacOver Container CLI Reference"),
                            "description": .string(
                                "Commands, --format json behavior, and confirmation rules for macover / macover_cli."
                            ),
                            "mimeType": .string("text/markdown")
                        ])
                    ])
                ])
            )

        case "resources/read":
            guard let params = request.params?.objectValue,
                  let uri = params.string("uri") else {
                return MCPRPCResponse(id: request.id, error: .invalidParams("Missing resource uri"))
            }
            let resourceText: String
            switch uri {
            case MCPExtensionGuide.resourceURI:
                resourceText = MCPExtensionGuide.guideText
            case MCPCLIGuide.resourceURI:
                resourceText = MCPCLIGuide.guideText
            default:
                return MCPRPCResponse(id: request.id, error: .invalidParams("Unknown resource uri '\(uri)'"))
            }
            return MCPRPCResponse(
                id: request.id,
                result: .object([
                    "contents": .array([
                        .object([
                            "uri": .string(uri),
                            "mimeType": .string("text/markdown"),
                            "text": .string(resourceText)
                        ])
                    ])
                ])
            )

        case "tools/call":
            guard let params = request.params?.objectValue,
                  let name = params.string("name") else {
                return MCPRPCResponse(id: request.id, error: .invalidParams("Missing tool name"))
            }
            let args = params["arguments"]?.objectValue ?? [:]
            let toolResult = await dispatchToolCall(name: name, arguments: args)
            guard let resultData = try? encoder.encode(toolResult),
                  let resultValue = try? decoder.decode(MCPJSONValue.self, from: resultData) else {
                return MCPRPCResponse(id: request.id, error: .internalError("Failed to encode tool result"))
            }
            return MCPRPCResponse(id: request.id, result: resultValue)

        default:
            return MCPRPCResponse(id: request.id, error: .methodNotFound(request.method))
        }
    }

    public func dispatchToolCall(name: String, arguments: [String: MCPJSONValue]) async -> MCPToolCallResult {
        do {
            let session = try MCPDaemonSessionFile.read(from: config.sessionURL)
            do {
                let timeoutSeconds = effectiveRequestTimeoutSeconds(for: name, arguments: arguments)
                let client = persistentClient
                return try await withCheckedThrowingContinuation { cont in
                    Self.ioQueue.async {
                        do {
                            let res = try client.call(
                                session: session,
                                toolName: name,
                                arguments: arguments,
                                timeoutSeconds: timeoutSeconds
                            )
                            cont.resume(returning: res)
                        } catch {
                            cont.resume(throwing: error)
                        }
                    }
                }
            } catch {
                return await handleOfflineOrFallback(
                    name: name,
                    arguments: arguments,
                    hostFailureReason: error.localizedDescription
                )
            }
        } catch let sessionErr as MCPDaemonSessionFileError {
            if case .insecurePermissions = sessionErr {
                return await handleOfflineOrFallback(
                    name: name,
                    arguments: arguments,
                    hostFailureReason: sessionErr.localizedDescription
                )
            }
        } catch {
            // Treat missing/unreadable session file as host offline.
        }
        return await handleOfflineOrFallback(name: name, arguments: arguments, hostFailureReason: nil)
    }

    private func handleOfflineOrFallback(
        name: String,
        arguments: [String: MCPJSONValue],
        hostFailureReason: String?
    ) async -> MCPToolCallResult {
        if name == "macover_ext" {
            let op = arguments.string("op") ?? ""
            if op == "guide" {
                if let bundleID = arguments.string("bundleID"), !bundleID.isEmpty {
                    return .text(MCPExtensionGuide.authoringPrompt(bundleID: bundleID, appName: nil, goal: nil))
                }
                return .text(MCPExtensionGuide.guideText)
            }
            if op == "validate" {
                guard let manifestValue = arguments["manifest"] else {
                    return .text("Missing 'manifest' object", isError: true)
                }
                do {
                    let data = try encoder.encode(manifestValue)
                    let manifest = try decoder.decode(MCPAppExtensionManifest.self, from: data)
                    let issues = MCPExtensionValidator.validate(manifest)
                    return .json(.object([
                        "valid": .bool(issues.isEmpty),
                        "issues": .array(issues.map { .string($0) })
                    ]), isError: !issues.isEmpty)
                } catch {
                    return .json(.object([
                        "valid": .bool(false),
                        "issues": .array([.string("Invalid manifest JSON: \(error.localizedDescription)")])
                    ]), isError: true)
                }
            }
        }
        if name == "macover_apps", isMCPEnabledOffline() {
            let op = arguments.string("op") ?? ""
            if op == "inspect_ipa", hostFailureReason == nil, let rawPath = arguments.string("path") {
                return await Self.inspectBinaryOrIPAAsync(atPath: rawPath)
            }
            if op == "list" {
                if let hostFailureReason {
                    let sanitized = hostFailureReason
                        .replacingOccurrences(of: "\n", with: " ")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    return .text(
                        "# hostRunning=error hostFailureReason=\"\(sanitized)\" apps=0\n"
                            + "Live MacOver host daemon call failed; no offline apps enumerated.",
                        isError: true
                    )
                }
                return listOfflineInstalledApps(hostFailureReason: nil)
            }
        }
        if name == "macover_cli", hostFailureReason == nil {
            guard isMCPEnabledOffline() else {
                return .text(
                    "MacOver MCP host daemon is disabled. "
                        + "Open MacOver.app and enable Settings -> MCP to use 'macover_cli'.",
                    isError: true
                )
            }
            return await MCPCLICommandExecutor.execute(arguments: arguments, manager: containerManager)
        }

        let detail: String
        if let hostFailureReason {
            detail = "Failed to communicate with MacOver host daemon (\(hostFailureReason)). "
                + "Verify MacOver.app is running and Settings -> MCP is enabled."
        } else {
            detail = "MacOver MCP host daemon is not running or disabled. "
                + "Open MacOver.app and enable Settings -> MCP to use '\(name)'."
        }
        return .text(detail, isError: true)
    }

    private func listOfflineInstalledApps(hostFailureReason: String?) -> MCPToolCallResult {
        let fm = FileManager.default
        let sanitizedFailure = hostFailureReason?
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let entries = try? fm.contentsOfDirectory(
            at: config.applicationsDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            if let sanitizedFailure {
                return .text(
                    "# hostRunning=error hostFailureReason=\"\(sanitizedFailure)\" apps=0\n"
                        + "Live MacOver host daemon call failed; no offline apps found.",
                    isError: true
                )
            }
            return .text("# hostRunning=false apps=0\nNo installed MacOver apps found.")
        }

        let displayAppsDir = Self.abbreviatePath(config.applicationsDirectory.path)
        var lines: [String]
        if let sanitizedFailure {
            lines = [
                "# hostRunning=error hostFailureReason=\"\(sanitizedFailure)\" "
                    + "appsDir=\(displayAppsDir)"
            ]
        } else {
            lines = ["# hostRunning=false appsDir=\(displayAppsDir)"]
        }
        for entry in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
        where entry.pathExtension == "app" {
            let plistURL = entry.appendingPathComponent("Info.plist")
            guard fm.fileExists(atPath: plistURL.path),
                  (try? Self.verifyContainedRegularFile(
                      plistURL,
                      insidePrefix: MCPAgentPluginExporter.canonicalPathForContainment(entry),
                      label: "Info.plist",
                      maxBytes: 2 * 1024 * 1024
                  )) != nil else { continue }
            let info = AppInfo(contentsOf: plistURL)
            lines.append("\(info.bundleIdentifier)\t\(info.displayName)\tv\(info.bundleVersion)\tstopped")
        }
        return .text(lines.joined(separator: "\n"), isError: sanitizedFailure != nil)
    }

    private static func abbreviatePath(_ path: String) -> String {
        (path as NSString).abbreviatingWithTildeInPath
    }

    public static func inspectBinaryOrIPAAsync(atPath rawPath: String) async -> MCPToolCallResult {
        await withCheckedContinuation { continuation in
            inspectionQueue.async {
                continuation.resume(returning: inspectBinaryOrIPA(atPath: rawPath))
            }
        }
    }

    public static func inspectBinaryOrIPA(atPath rawPath: String) -> MCPToolCallResult {
        guard let url = validateInspectionPath(rawPath) else {
            let label = URL(fileURLWithPath: rawPath).lastPathComponent
            return .text(
                "Rejected inspection target '\(label)': must be a non-symlink .ipa or .app inside home or temp",
                isError: true
            )
        }
        let ext = url.pathExtension.lowercased()
        guard FileManager.default.fileExists(atPath: url.path) else {
            return .text("File not found: \(abbreviatePath(url.path))", isError: true)
        }

        do {
            if ext == "ipa" {
                return try inspectIPAArchive(at: url)
            }
            return try inspectAppBundle(at: url)
        } catch {
            return .text(
                "Failed to inspect '\(abbreviatePath(url.path))': \(error.localizedDescription)",
                isError: true
            )
        }
    }

    private static func validateInspectionPath(_ rawPath: String) -> URL? {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\0") else { return nil }
        let expanded = (trimmed as NSString).expandingTildeInPath
        let rawURL = URL(fileURLWithPath: expanded)
        if expanded.split(separator: "/").contains("..") || rawURL.pathComponents.contains("..") {
            return nil
        }
        let ext = rawURL.pathExtension.lowercased()
        guard ext == "ipa" || ext == "app" else { return nil }

        var st = stat()
        guard lstat(rawURL.path, &st) == 0 else {
            // Preserve "File not found" behavior when target does not exist inside allowed roots.
            let canonical = MCPAgentPluginExporter.canonicalPathForContainment(rawURL)
            return isInsideAllowedInspectionRoots(canonical) ? rawURL : nil
        }
        let fileType = st.st_mode & S_IFMT
        if ext == "ipa" && fileType != S_IFREG {
            return nil
        }
        if ext == "app" && fileType != S_IFDIR {
            return nil
        }
        let canonical = MCPAgentPluginExporter.canonicalPathForContainment(rawURL)
        guard isInsideAllowedInspectionRoots(canonical) else {
            return nil
        }
        return URL(fileURLWithPath: canonical)
    }

    private static func isInsideAllowedInspectionRoots(_ canonicalPath: String) -> Bool {
        let allowedRoots = [
            MCPAgentPluginExporter.canonicalPathForContainment(FileManager.default.homeDirectoryForCurrentUser),
            MCPAgentPluginExporter.canonicalPathForContainment(FileManager.default.temporaryDirectory)
        ]
        return allowedRoots.contains { root in
            MCPAgentPluginExporter.isSameOrInside(canonicalPath, parent: root)
        }
    }

    private static func inspectAppBundle(at url: URL) throws -> MCPToolCallResult {
        let canonicalApp = MCPAgentPluginExporter.canonicalPathForContainment(url)
        let appURL = URL(fileURLWithPath: canonicalApp, isDirectory: true)

        let plistURL = appURL.appendingPathComponent("Info.plist")
        try verifyContainedRegularFile(
            plistURL,
            insidePrefix: canonicalApp,
            label: "Info.plist",
            maxBytes: 2 * 1024 * 1024
        )
        let info = AppInfo(contentsOf: plistURL)
        let execName = info.executableName
        guard !execName.isEmpty, !execName.contains("/"), !execName.contains("\\"), !execName.contains("..") else {
            return .text("Invalid CFBundleExecutable in Info.plist", isError: true)
        }
        let execURL = appURL.appendingPathComponent(execName)
        try verifyContainedRegularFile(execURL, insidePrefix: canonicalApp, label: "executable")

        let inspection = try Macho.inspectBinary(atURL: execURL, playToolsPath: PlayTools.playToolsPath.path)
        let encrypted = (try? Macho.isMachoEncrypted(atURL: execURL)) ?? false
        return .json(.object([
            "path": .string(abbreviatePath(url.path)),
            "bundleID": .string(info.bundleIdentifier),
            "displayName": .string(info.displayName),
            "bundleVersion": .string(info.bundleVersion),
            "minimumOSVersion": .string(info.minimumOSVersion),
            "executable": .string(info.executableName),
            "hasPlayTools": .bool(inspection.hasPlayTools),
            "isCatalyst": .bool(inspection.isCatalyst),
            "isEncrypted": .bool(encrypted)
        ]))
    }

    private static func verifyContainedRegularFile(
        _ fileURL: URL,
        insidePrefix: String,
        label: String,
        maxBytes: UInt64? = nil
    ) throws {
        var st = stat()
        guard lstat(fileURL.path, &st) == 0 else {
            throw MCPCLIError.zipArchiveError("Missing \(label) at \(fileURL.lastPathComponent)")
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw MCPCLIError.zipArchiveError("Unsafe \(label): symlinks and non-regular files are rejected")
        }
        if let maxBytes, UInt64(max(0, st.st_size)) > maxBytes {
            throw MCPCLIError.zipArchiveError("\(label) exceeds \(maxBytes) byte safety limit")
        }
        let resolved = MCPAgentPluginExporter.canonicalPathForContainment(fileURL)
        guard MCPAgentPluginExporter.isSameOrInside(resolved, parent: insidePrefix) else {
            throw MCPCLIError.zipArchiveError("Unsafe \(label): resolved path escapes bundle root")
        }
    }

    private static func inspectIPAArchive(at url: URL) throws -> MCPToolCallResult {
        let entries: [ZipEntry]
        let reader: ZipArchiveReader
        do {
            reader = try ZipArchiveReader(url: url)
            entries = try reader.readCentralDirectory(options: ZipReadOptions(
                maxEntryCount: 50_000,
                maxCentralDirectoryBytes: 64 * 1024 * 1024,
                maxTotalUncompressedBytes: 4 * 1024 * 1024 * 1024,
                rejectSymlinkEntries: true,
                allowISOLatin1Names: false,
                validatePaths: true
            ))
        } catch let err as ZipArchiveError {
            throw MCPCLIError.zipArchiveError(err.localizedDescription)
        }

        guard let plistEntry = entries.first(where: { entry in
            let parts = entry.path.split(separator: "/", omittingEmptySubsequences: false)
            return parts.count == 3
                && parts[0] == "Payload"
                && parts[1].hasSuffix(".app")
                && parts[2] == "Info.plist"
        }) else {
            return .text("Invalid IPA: missing Payload/*.app/Info.plist", isError: true)
        }

        let appPrefix = String(plistEntry.path.dropLast("Info.plist".count))
        let maxInfoPlistBytes = 2 * 1024 * 1024
        guard plistEntry.compressedSize <= UInt64(maxInfoPlistBytes) * 2 + 65_536 else {
            throw MCPCLIError.zipArchiveError("Entry '\(plistEntry.path)' exceeds maximum allowed compressed size")
        }
        let plistData: Data
        do {
            plistData = try reader.extractData(for: plistEntry, maxBytes: maxInfoPlistBytes)
        } catch let err as ZipArchiveError {
            throw MCPCLIError.zipArchiveError(err.localizedDescription)
        }

        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("macover-mcp-ipa-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: scratch,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: scratch) }

        let tempPlist = scratch.appendingPathComponent("Info.plist")
        try plistData.write(to: tempPlist, options: [.atomic])
        let info = AppInfo(contentsOf: tempPlist)
        let execName = info.executableName
        guard !execName.isEmpty, !execName.contains("/"), !execName.contains("\\"), !execName.contains("..") else {
            return .text("Invalid IPA: unsafe CFBundleExecutable", isError: true)
        }

        let expectedExecEntryName = appPrefix + execName
        guard let execEntry = entries.first(where: { $0.path == expectedExecEntryName }) else {
            return .text("Invalid IPA: missing executable '\(expectedExecEntryName)'", isError: true)
        }
        let maxExecutableBytes = 512 * 1024 * 1024
        guard execEntry.uncompressedSize <= UInt64(maxExecutableBytes),
              execEntry.compressedSize <= UInt64(maxExecutableBytes) * 2 + 65_536 else {
            throw MCPCLIError.zipArchiveError("Executable '\(execEntry.path)' exceeds maximum allowed size")
        }
        var extractor = MachOStreamSliceExtractor(
            totalUncompressedSize: execEntry.uncompressedSize,
            maxSliceHeaderBytes: 2 * 1024 * 1024
        )
        var sliceHeaderData: Data?
        do {
            try reader.streamExtract(entry: execEntry, maxOutputBytes: UInt64(maxExecutableBytes)) { ptr, count in
                let chunk = Array(UnsafeBufferPointer(start: ptr, count: count))
                if let slice = try extractor.feed(chunk[...]) {
                    sliceHeaderData = slice
                    return false
                }
                return true
            }
        } catch let err as ZipArchiveError {
            throw MCPCLIError.zipArchiveError(err.localizedDescription)
        }
        guard let sliceHeaderData else {
            throw MCPCLIError.zipArchiveError("Truncated Mach-O header in executable '\(execEntry.path)'")
        }
        let inspection = try Self.inspectMachOHeaderData(sliceHeaderData, playToolsPath: PlayTools.playToolsPath.path)
        let encrypted = (try? Self.isMachOHeaderDataEncrypted(sliceHeaderData)) ?? false
        return .json(.object([
            "path": .string(abbreviatePath(url.path)),
            "bundleID": .string(info.bundleIdentifier),
            "displayName": .string(info.displayName),
            "bundleVersion": .string(info.bundleVersion),
            "minimumOSVersion": .string(info.minimumOSVersion),
            "executable": .string(info.executableName),
            "hasPlayTools": .bool(inspection.hasPlayTools),
            "isCatalyst": .bool(inspection.isCatalyst),
            "isEncrypted": .bool(encrypted)
        ]))
    }

    private static func inspectMachOHeaderData(
        _ sliceData: Data,
        playToolsPath: String
    ) throws -> (hasPlayTools: Bool, isCatalyst: Bool) {
        var hasPlayTools = false
        var isCatalyst = false
        _ = try Macho.iterateLoadCommands(binary: sliceData) { offset, shouldSwap in
            let cmd = try extractAligned(load_command.self, from: sliceData, offset: offset)
            let cmdID = shouldSwap ? cmd.cmd.byteSwapped : cmd.cmd
            let cmdSize = Int(shouldSwap ? cmd.cmdsize.byteSwapped : cmd.cmdsize)
            if cmdID == UInt32(LC_LOAD_DYLIB) {
                guard cmdSize >= MemoryLayout<dylib_command>.size,
                      offset + cmdSize <= sliceData.count else {
                    throw MCPCLIError.zipArchiveError("Corrupt LC_LOAD_DYLIB command")
                }
                let dylib = try extractAligned(dylib_command.self, from: sliceData, offset: offset)
                let nameOffset = Int(shouldSwap ? dylib.dylib.name.offset.byteSwapped : dylib.dylib.name.offset)
                if nameOffset >= MemoryLayout<dylib_command>.size, nameOffset < cmdSize {
                    let nameSlice = sliceData[(offset + nameOffset)..<(offset + cmdSize)]
                    let trimmed = nameSlice.prefix { $0 != 0 }
                    if let dylibName = String(bytes: trimmed, encoding: .utf8),
                       dylibName == playToolsPath {
                        hasPlayTools = true
                    }
                }
            } else if cmdID == UInt32(LC_BUILD_VERSION) {
                guard cmdSize >= MemoryLayout<build_version_command>.size,
                      offset + cmdSize <= sliceData.count else {
                    throw MCPCLIError.zipArchiveError("Corrupt LC_BUILD_VERSION command")
                }
                let ver = try extractAligned(build_version_command.self, from: sliceData, offset: offset)
                let platform = shouldSwap ? ver.platform.byteSwapped : ver.platform
                isCatalyst = platform == UInt32(PLATFORM_MACCATALYST)
            }
            return false
        }
        return (hasPlayTools, isCatalyst)
    }

    private static func isMachOHeaderDataEncrypted(_ sliceData: Data) throws -> Bool {
        var encrypted = false
        _ = try Macho.iterateLoadCommands(binary: sliceData) { offset, shouldSwap in
            let cmd = try extractAligned(load_command.self, from: sliceData, offset: offset)
            let cmdID = shouldSwap ? cmd.cmd.byteSwapped : cmd.cmd
            let cmdSize = Int(shouldSwap ? cmd.cmdsize.byteSwapped : cmd.cmdsize)
            if cmdID == UInt32(LC_ENCRYPTION_INFO_64) {
                guard cmdSize >= MemoryLayout<encryption_info_command_64>.size,
                      offset + cmdSize <= sliceData.count else {
                    throw MCPCLIError.zipArchiveError("Corrupt LC_ENCRYPTION_INFO_64 command")
                }
                let enc = try extractAligned(encryption_info_command_64.self, from: sliceData, offset: offset)
                let cryptid = shouldSwap ? enc.cryptid.byteSwapped : enc.cryptid
                encrypted = cryptid != 0
                return true
            }
            return false
        }
        return encrypted
    }

    private static func extractAligned<T>(_ type: T.Type, from data: Data, offset: Int) throws -> T {
        let size = MemoryLayout<T>.size
        guard offset >= 0, offset + size <= data.count else {
            throw MCPCLIError.zipArchiveError("Mach-O header out of bounds")
        }
        let value = UnsafeMutablePointer<T>.allocate(capacity: 1)
        defer { value.deallocate() }
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            memcpy(value, base.advanced(by: offset), size)
        }
        return value.pointee
    }
}

private struct MachOStreamSliceExtractor {
    let totalUncompressedSize: UInt64
    let maxSliceHeaderBytes: Int

    private var streamOffset: UInt64 = 0
    private var buffer = Data()
    private var targetSliceOffset: UInt64?
    private var targetSliceSize: UInt64?
    private var neededTotalBytes: Int?

    init(totalUncompressedSize: UInt64, maxSliceHeaderBytes: Int) {
        self.totalUncompressedSize = totalUncompressedSize
        self.maxSliceHeaderBytes = max(4096, maxSliceHeaderBytes)
    }

    mutating func feed<C: Collection>(_ chunk: C) throws -> Data? where C.Element == UInt8 {
        guard !chunk.isEmpty else { return nil }
        let chunkCount = UInt64(chunk.count)
        let chunkStart = streamOffset
        let chunkEnd = chunkStart + chunkCount
        defer { streamOffset = chunkEnd }

        if targetSliceOffset == nil {
            buffer.append(contentsOf: chunk)
            try parseHeaderPrefixIfReady()
        } else if let sliceOff = targetSliceOffset, chunkEnd > sliceOff {
            if chunkStart >= sliceOff {
                buffer.append(contentsOf: chunk)
            } else {
                let skip = Int(sliceOff - chunkStart)
                let startIdx = chunk.index(chunk.startIndex, offsetBy: skip)
                buffer.append(contentsOf: chunk[startIdx...])
            }
        }

        guard targetSliceOffset != nil else {
            return nil
        }

        if neededTotalBytes == nil, buffer.count >= MemoryLayout<mach_header_64>.size {
            let magicLE = readLE32(buffer, at: 0)
            let isSwapped = magicLE == MH_CIGAM_64
            guard magicLE == MH_MAGIC_64 || isSwapped else {
                throw MCPCLIError.zipArchiveError("Unsupported Mach-O executable magic")
            }
            let rawSizeOfCmds = readLE32(buffer, at: 20)
            let sizeOfCmds = isSwapped ? rawSizeOfCmds.byteSwapped : rawSizeOfCmds
            let totalNeeded = MemoryLayout<mach_header_64>.size + Int(sizeOfCmds)
            guard sizeOfCmds > 0,
                  totalNeeded <= maxSliceHeaderBytes,
                  UInt64(totalNeeded) <= (targetSliceSize ?? totalUncompressedSize) else {
                throw MCPCLIError.zipArchiveError("Mach-O load commands exceed safe header bounds")
            }
            neededTotalBytes = totalNeeded
        }

        if let neededTotalBytes, buffer.count >= neededTotalBytes {
            return Data(buffer.prefix(neededTotalBytes))
        }
        return nil
    }

    private mutating func parseHeaderPrefixIfReady() throws {
        guard buffer.count >= 8 else { return }
        let magicBE = readBE32(buffer, at: 0)
        if magicBE == 0xCAFE_BABE || magicBE == 0xCAFE_BABF {
            let isFat64 = magicBE == 0xCAFE_BABF
            let nfat = readBE32(buffer, at: 4)
            guard nfat > 0, nfat <= 256 else {
                throw MCPCLIError.zipArchiveError("Invalid Fat Mach-O architecture count")
            }
            let archSize = isFat64 ? 32 : 20
            let neededFat = 8 + Int(nfat) * archSize
            guard UInt64(neededFat) <= totalUncompressedSize else {
                throw MCPCLIError.zipArchiveError("Fat Mach-O table exceeds binary size")
            }
            guard buffer.count >= neededFat else {
                return
            }
            var candidates: [(offset: UInt64, size: UInt64, subtype: cpu_subtype_t)] = []
            var cursor = 8
            for _ in 0..<nfat {
                let cputype = Int32(bitPattern: readBE32(buffer, at: cursor))
                let cpusubtype = Int32(bitPattern: readBE32(buffer, at: cursor + 4))
                let off: UInt64
                let sz: UInt64
                if isFat64 {
                    off = readBE64(buffer, at: cursor + 8)
                    sz = readBE64(buffer, at: cursor + 16)
                } else {
                    off = UInt64(readBE32(buffer, at: cursor + 8))
                    sz = UInt64(readBE32(buffer, at: cursor + 12))
                }
                if cputype == CPU_TYPE_ARM64 {
                    candidates.append((off, sz, cpusubtype))
                }
                cursor += archSize
            }
            let selected = candidates.first(where: { ($0.subtype & 0x00FF_FFFF) == CPU_SUBTYPE_ARM64_ALL })
                ?? candidates.first(where: { ($0.subtype & 0x00FF_FFFF) != CPU_SUBTYPE_ARM64E })
                ?? candidates.first
            guard let slice = selected,
                  slice.offset >= UInt64(neededFat),
                  slice.size >= UInt64(MemoryLayout<mach_header_64>.size),
                  slice.offset <= totalUncompressedSize,
                  slice.size <= totalUncompressedSize - slice.offset else {
                throw MCPCLIError.zipArchiveError("Missing valid arm64 Mach-O slice in IPA")
            }
            targetSliceOffset = slice.offset
            targetSliceSize = slice.size
            if UInt64(buffer.count) > slice.offset {
                buffer = Data(buffer.dropFirst(Int(slice.offset)))
            } else {
                buffer.removeAll(keepingCapacity: true)
            }
            return
        }

        let magicLE = readLE32(buffer, at: 0)
        guard magicLE == MH_MAGIC_64 || magicLE == MH_CIGAM_64 else {
            throw MCPCLIError.zipArchiveError("Unsupported Mach-O header magic in IPA executable")
        }
        targetSliceOffset = 0
        targetSliceSize = totalUncompressedSize
    }

    private func readLE32(_ data: Data, at offset: Int) -> UInt32 {
        let base = data.startIndex + offset
        return UInt32(data[base])
            | (UInt32(data[base + 1]) << 8)
            | (UInt32(data[base + 2]) << 16)
            | (UInt32(data[base + 3]) << 24)
    }

    private func readBE32(_ data: Data, at offset: Int) -> UInt32 {
        let base = data.startIndex + offset
        return (UInt32(data[base]) << 24)
            | (UInt32(data[base + 1]) << 16)
            | (UInt32(data[base + 2]) << 8)
            | UInt32(data[base + 3])
    }

    private func readBE64(_ data: Data, at offset: Int) -> UInt64 {
        (UInt64(readBE32(data, at: offset)) << 32) | UInt64(readBE32(data, at: offset + 4))
    }
}
