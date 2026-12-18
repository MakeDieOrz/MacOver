import Foundation
import MacOverVPhone
import Synchronization

public enum MCPCLIGuide {
    public static let resourceURI = "macover://guide/cli"

    public static let guideText = """
    # MacOver Container CLI (`macover` / `macover_cli`)

    Use the `macover_cli` MCP tool or invoke `macover` in a shell (or
    `/Applications/MacOver.app/Contents/MacOS/macover-cli` if not linked onto `PATH`)
    to manage `vphone` iOS containers, images, checkpoints, and guest apps.

    ## Core Commands

    - **Host & Bundle Toolchain**:
      - `host preflight` — Check Apple Silicon, Research Guests, AMFI policy, and `VPhone.bundle`
      - `bundle ls` / `bundle use <path-or-ver>` *(confirm)* / `bundle verify [path]`
    - **Images & Coverfiles**:
      - `image ls` (`images`), `image pull <spec> [--tag <name:tag>] [--device <model>]`, `image tag <src> <dst>`
      - `image save <image> -o <file.tzst> [--max]` *(confirm)*,
        `image load -i <archive.tzst> [-t <name:tag>]` *(confirm)*
      - `build -t <name:tag> [-f Coverfile] [--no-cache] <context-dir>` *(confirm)*
      - `image rm [-f] <image...>` *(confirm)*, `image prune` *(confirm)*
    - **Container Lifecycle**:
      - `ps [-a]`, `inspect <container>`
      - `run [-d|--gui] [--rm] [--name <n>] [--cpu N] [--memory MB] [--disk GB] [--isolated-keys]`
        `[--ipa <path>] <image>`
      - `create ... <image>`, `start [--headless|--gui] <container>`, `stop <container>`,
        `pause <container>`, `unpause <container>`
      - `commit <container> <new-image:tag>`, `rm [-f] <container...>` *(confirm)*
    - **Snapshots, Apps & Diagnostics**:
      - `checkpoint ls <container>`, `checkpoint create <container> <snapshot>`
      - `checkpoint restore <container> <snapshot>` *(confirm)*,
        `checkpoint rm <container> <snapshot>` *(confirm)*
      - `app ls <container>`, `app refresh <container>`, `app install <container> <local.ipa>` *(confirm)*
      - `app launch <container> <bundleID>`, `app stop <container> <bundleID>`,
        `app uninstall <container> <bundleID>` *(confirm)*
      - `logs [--crashes] [--seconds N] <container>`,
        `cp <local> <container>:<path> | <container>:<path> <local>` *(confirm)*
      - `exec <container> -- <cmd...>` *(confirm)*

    ## Output Format & Safety Rules

    - `macover_cli` defaults to `format: "json"` (prepending `--format json` when
      `--format` is omitted) and parses JSON stdout into `data`.
    - Destructive, host-filesystem, toolchain-switching, or privileged shell commands (`rm`, `build`,
      `cp`, `bundle use`, `image rm/prune/save/load`, `checkpoint restore/rm`, `app install/uninstall`,
      `exec`) fail unless `confirmed: true` is passed after explicit user confirmation.
    """
}

public struct MCPCLICommandOutcome: Sendable {
    public let result: MCPToolCallResult
    public let exitCode: Int32
    public let shouldReloadRuntime: Bool

    public init(result: MCPToolCallResult, exitCode: Int32, shouldReloadRuntime: Bool) {
        self.result = result
        self.exitCode = exitCode
        self.shouldReloadRuntime = shouldReloadRuntime
    }
}

private final class BoundedCLIStreamBuffer: Sendable {
    private let storage = Mutex<(text: String, truncated: Bool)>(("", false))
    private let maxBytes: Int

    init(maxBytes: Int) {
        self.maxBytes = maxBytes
    }

    func append(_ chunk: String) {
        storage.withLock { state in
            guard !state.truncated else { return }
            let remaining = maxBytes - state.text.utf8.count
            if remaining <= 0 {
                state.text += "\n...[truncated]"
                state.truncated = true
                return
            }
            if chunk.utf8.count <= remaining {
                state.text += chunk
                return
            }
            var endIdx = chunk.startIndex
            var byteCount = 0
            while endIdx < chunk.endIndex {
                let nextIdx = chunk.index(after: endIdx)
                let charBytes = chunk[endIdx..<nextIdx].utf8.count
                if byteCount + charBytes > remaining {
                    break
                }
                byteCount += charBytes
                endIdx = nextIdx
            }
            state.text += String(chunk[..<endIdx]) + "\n...[truncated]"
            state.truncated = true
        }
    }

    var text: String {
        storage.withLock { $0.text }
    }
}

public enum MCPCLICommandExecutor {
    public static let maxOutputBytes = 64 * 1024
    public static let maxArgumentCount = 64

    private static let compoundSubcommandRoots: Set<String> = [
        "host", "bundle", "image", "checkpoint", "app", "local-sign"
    ]

    private static let readOnlyCommands: Set<String> = [
        "-h", "--help", "help", "--version", "version", "ps", "inspect", "logs", "images", "host"
    ]

    public static func normalizeArguments(_ rawArgs: [String]) -> [String] {
        guard let first = rawArgs.first else { return rawArgs }
        let lower = first.lowercased()
        if lower == "macover" || lower == "macover-cli" {
            return Array(rawArgs.dropFirst())
        }
        return rawArgs
    }

    public static func positionalTokens(from normalizedArgs: [String]) -> [String] {
        var result: [String] = []
        var index = 0
        while index < normalizedArgs.count {
            let arg = normalizedArgs[index]
            if arg == "--" {
                result.append(contentsOf: normalizedArgs[index...])
                break
            }
            if arg == "--format" {
                index += 2
                continue
            }
            if arg.hasPrefix("--format=") {
                index += 1
                continue
            }
            result.append(arg)
            index += 1
        }
        return result
    }

    private static let confirmedRootCommands: Set<String> = ["rm", "exec", "cp", "build"]
    private static let confirmedSubcommands: [String: Set<String>] = [
        "bundle": ["use"],
        "image": ["rm", "prune", "save", "load"],
        "checkpoint": ["restore", "rm"],
        "app": ["uninstall", "install"],
        "local-sign": ["setup", "apply", "remove"]
    ]
    private static let readOnlySubcommands: [String: Set<String>] = [
        "bundle": ["ls", "verify"],
        "image": ["ls"],
        "checkpoint": ["ls"],
        "app": ["ls"],
        "local-sign": ["status"]
    ]
    private static let longTimeoutRootCommands: Set<String> = ["build", "run", "start", "commit", "checkpoint", "cp"]
    private static let longTimeoutSubcommands: [String: Set<String>] = [
        "image": ["pull", "save", "load"],
        "app": ["install", "refresh"]
    ]

    public static func confirmationRequirement(for normalizedArgs: [String]) -> String? {
        guard let (cmd, sub) = commandAndSubcommand(from: normalizedArgs) else { return nil }
        if confirmedRootCommands.contains(cmd) {
            return cmd
        }
        if let sub, confirmedSubcommands[cmd]?.contains(sub) == true {
            return "\(cmd) \(sub)"
        }
        if cmd == "run" {
            let hasSensitiveRunFlags = normalizedArgs.dropFirst().contains { arg in
                arg == "--ipa" || arg.hasPrefix("--ipa=") || arg == "--rm"
            }
            if hasSensitiveRunFlags {
                return "run"
            }
        }
        return nil
    }

    public static func isMutatingCommand(_ normalizedArgs: [String]) -> Bool {
        guard let (cmd, sub) = commandAndSubcommand(from: normalizedArgs) else { return false }
        if readOnlyCommands.contains(cmd) {
            return false
        }
        if cmd == "image", sub == nil {
            return false
        }
        if let sub, readOnlySubcommands[cmd]?.contains(sub) == true {
            return false
        }
        return true
    }

    public static func operationLabel(fromArguments arguments: [String: MCPJSONValue]) -> String? {
        guard let rawValues = arguments["args"]?.arrayValue else { return nil }
        let rawStrings = rawValues.compactMap(\.stringValue)
        guard rawStrings.count == rawValues.count else { return nil }
        let normalized = normalizeArguments(rawStrings)
        guard let (cmd, sub) = commandAndSubcommand(from: normalized) else { return "help" }
        if cmd == "-h" || cmd == "--help" || cmd == "help" {
            return "help"
        }
        if cmd == "--version" || cmd == "version" {
            return "version"
        }
        guard isSafeLabelToken(cmd) else { return nil }
        if compoundSubcommandRoots.contains(cmd), let sub, isSafeLabelToken(sub) {
            return "\(cmd) \(sub)"
        }
        return cmd
    }

    public static func recommendedTimeoutSeconds(forArguments arguments: [String: MCPJSONValue]) -> Double {
        guard let rawValues = arguments["args"]?.arrayValue else { return 120.0 }
        let rawStrings = rawValues.compactMap(\.stringValue)
        guard let (cmd, sub) = commandAndSubcommand(from: normalizeArguments(rawStrings)) else { return 120.0 }
        if longTimeoutRootCommands.contains(cmd) {
            return 300.0
        }
        if let sub, longTimeoutSubcommands[cmd]?.contains(sub) == true {
            return 300.0
        }
        return 120.0
    }

    private static func commandAndSubcommand(from normalizedArgs: [String]) -> (cmd: String, sub: String?)? {
        let tokens = positionalTokens(from: normalizedArgs)
        guard let cmd = tokens.first else { return nil }
        return (cmd, tokens.dropFirst().first)
    }

    private static func failureOutcome(_ message: String, exitCode: Int32 = 2) -> MCPCLICommandOutcome {
        MCPCLICommandOutcome(
            result: .text(message, isError: true),
            exitCode: exitCode,
            shouldReloadRuntime: false
        )
    }

    public static func execute(
        arguments: [String: MCPJSONValue],
        manager: MCContainerManager
    ) async -> MCPToolCallResult {
        await executeDetailed(arguments: arguments, manager: manager).result
    }

    public static func executeDetailed(
        arguments: [String: MCPJSONValue],
        manager: MCContainerManager,
        redactSensitiveLogs: Bool = true
    ) async -> MCPCLICommandOutcome {
        guard let rawArgs = parseValidatedArgs(from: arguments) else {
            return failureOutcome("Invalid 'args': expected array of up to \(maxArgumentCount) non-null strings.")
        }

        let requestedFormat: String
        if let rawFormatValue = arguments["format"] {
            guard let formatStr = rawFormatValue.stringValue?.lowercased(),
                  formatStr == "json" || formatStr == "table" else {
                return failureOutcome("Invalid 'format': expected 'json' or 'table'.")
            }
            requestedFormat = formatStr
        } else {
            requestedFormat = "json"
        }

        let normalized = normalizeArguments(rawArgs)
        if let gatedOp = confirmationRequirement(for: normalized),
           arguments.bool("confirmed") != true {
            return failureOutcome(
                "CLI operation '\(gatedOp)' requires explicit user confirmation. "
                    + "Confirm with the user and retry with confirmed: true."
            )
        }

        if let pathError = validateHostPaths(in: normalized) {
            return failureOutcome(pathError)
        }

        if Task.isCancelled {
            return failureOutcome("CLI command cancelled.", exitCode: 130)
        }

        let effectiveArgs = buildEffectiveArgs(normalized, requestedFormat: requestedFormat)
        let stdoutBuffer = BoundedCLIStreamBuffer(maxBytes: maxOutputBytes)
        let stderrBuffer = BoundedCLIStreamBuffer(maxBytes: maxOutputBytes)
        let streams = MCCLIStreams(
            writeStdout: { chunk in
                stdoutBuffer.append(chunk)
            },
            writeStderr: { chunk in
                stderrBuffer.append(chunk)
            }
        )

        let worker = Task.detached(priority: .utility) {
            await MacOverCLIRunner.run(arguments: effectiveArgs, manager: manager, streams: streams)
        }
        let exitCode = await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }

        if Task.isCancelled && exitCode == 0 {
            return failureOutcome("CLI command cancelled.", exitCode: 130)
        }

        let resolvedCommand = commandAndSubcommand(from: normalized)?.cmd
        let result = formatOutcome(
            exitCode: exitCode,
            stdout: stdoutBuffer.text,
            stderr: stderrBuffer.text,
            redactSensitiveOutput: redactSensitiveLogs && resolvedCommand == "logs"
        )
        let shouldReload = (exitCode == 0) && isMutatingCommand(normalized)
        return MCPCLICommandOutcome(result: result, exitCode: exitCode, shouldReloadRuntime: shouldReload)
    }

    private static let generalPathFlagsWithValue: Set<String> = [
        "-o", "--output", "-i", "--input", "--ipa", "--app"
    ]
    private static let sensitiveHomeSubpaths: [String] = [
        ".ssh", ".gnupg", ".aws", ".kube", ".docker", ".config", ".vphone",
        ".zshrc", ".bashrc", ".zprofile", ".bash_profile",
        ".zshenv", ".zlogin", ".profile",
        ".npmrc", ".netrc", ".pypirc", ".git-credentials",
        "Library/Keychains", "Library/Cookies", "Library/Mail", "Library/Messages",
        "Library/Safari", "Library/LaunchAgents", "Library/Preferences",
        "Library/Application Support/Google/Chrome",
        "Library/Application Support/Firefox",
        "Library/Application Support/MacOver",
        "Library/Application Support/vphone-launchpad",
        "Library/Containers/app.makedie.MacOver",
        "Library/Containers/io.playcover.PlayCover"
    ]

    public static func validateHostPaths(in normalizedArgs: [String]) -> String? {
        if let bundlePathError = validateBundleUsePath(in: normalizedArgs) {
            return bundlePathError
        }
        let hostPaths = extractHostPathArguments(from: normalizedArgs)
        for rawPath in hostPaths {
            if let error = validateSingleHostPath(rawPath) {
                return error
            }
        }
        return validateBuildCoverfileReferences(in: normalizedArgs)
    }

    private static func isStrictBundleVersionIdentifier(_ target: String) -> Bool {
        guard !target.isEmpty,
              target != ".",
              target != "..",
              !target.contains("/"),
              !target.lowercased().hasSuffix(".bundle"),
              let firstScalar = target.unicodeScalars.first else {
            return false
        }
        let firstOK = (firstScalar.value >= 0x30 && firstScalar.value <= 0x39)
            || (firstScalar.value >= 0x41 && firstScalar.value <= 0x5A)
            || (firstScalar.value >= 0x61 && firstScalar.value <= 0x7A)
        guard firstOK else { return false }
        return target.unicodeScalars.allSatisfy { s in
            (s.value >= 0x30 && s.value <= 0x39)
                || (s.value >= 0x41 && s.value <= 0x5A)
                || (s.value >= 0x61 && s.value <= 0x7A)
                || s.value == 0x2E || s.value == 0x5F || s.value == 0x2D
        }
    }

    private static func validateBundleUsePath(in normalizedArgs: [String]) -> String? {
        let tokens = positionalTokens(from: normalizedArgs)
        guard tokens.first == "bundle",
              tokens.dropFirst().first == "use" || tokens.dropFirst().first == "verify",
              tokens.count >= 3 else {
            return nil
        }
        let target = tokens[2].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty, !target.contains("\0"), target != ".", target != ".." else {
            return "Rejected invalid bundle path."
        }
        let expanded = (target as NSString).expandingTildeInPath
        var cwdStat = Darwin.stat()
        if tokens[1] == "use",
           expanded == target,
           isStrictBundleVersionIdentifier(target),
           Darwin.lstat(URL(fileURLWithPath: expanded).path, &cwdStat) != 0 {
            return nil
        }
        let rawURL = URL(fileURLWithPath: expanded)
        if expanded.split(separator: "/").contains("..") || rawURL.pathComponents.contains("..") {
            return "Rejected bundle path containing parent traversal ('..')."
        }
        var leafStat = Darwin.stat()
        if Darwin.lstat(rawURL.path, &leafStat) == 0, (leafStat.st_mode & S_IFMT) == S_IFLNK {
            return "Rejected symbolic link bundle path: '\(rawURL.lastPathComponent)'."
        }
        let canonical = MCPAgentPluginExporter.canonicalPathForContainment(rawURL)
        let fm = FileManager.default
        let homeRoot = MCPAgentPluginExporter.canonicalPathForContainment(fm.homeDirectoryForCurrentUser)
        let managedRoots = [
            "/Applications",
            "/opt/homebrew",
            "/usr/local",
            "/Library/Application Support/vphone-launchpad/Bundles",
            "/Library/Application Support/vphone-launchpad/bundles",
            homeRoot + "/Applications",
            homeRoot + "/Library/Application Support/MacOver/VPhone/bundles",
            homeRoot + "/Library/Application Support/vphone-launchpad/bundles",
            homeRoot + "/Library/Application Support/vphone-launchpad/Bundles",
            homeRoot + "/Library/Containers/app.makedie.MacOver"
        ]
        guard managedRoots.contains(where: { MCPAgentPluginExporter.isSameOrInside(canonical, parent: $0) }) else {
            return "Rejected untrusted bundle path outside managed toolchain roots: '\(rawURL.lastPathComponent)'."
        }
        return nil
    }

    private static func isContainerCopyPath(_ arg: String) -> Bool {
        guard let colonIndex = arg.firstIndex(of: ":") else { return false }
        let containerRef = arg[..<colonIndex]
        let guestPath = arg[arg.index(after: colonIndex)...]
        return !containerRef.isEmpty
            && !containerRef.contains("/")
            && containerRef != "."
            && containerRef != ".."
            && guestPath.hasPrefix("/")
    }

    private static func extractHostPathArguments(from args: [String]) -> [String] {
        let filtered = positionalTokens(from: args)
        let cmd = commandAndSubcommand(from: args)?.cmd
        let activePathFlags = (cmd == "build")
            ? generalPathFlagsWithValue.union(["-f", "--file"])
            : generalPathFlagsWithValue
        var paths: [String] = []
        var positionals: [String] = []
        var postDashTokens: [String] = []
        var index = 0
        let valueTakingOtherFlags: Set<String> = ["-t", "--tag", "-n", "--name", "--cpu", "--memory", "--disk",
                                                 "--platform", "--device", "--seconds"]
        while index < filtered.count {
            let arg = filtered[index]
            if arg == "--" {
                postDashTokens = Array(filtered.dropFirst(index + 1))
                break
            }
            if let eqIdx = arg.firstIndex(of: "="), arg.hasPrefix("--") {
                let flag = String(arg[..<eqIdx])
                if activePathFlags.contains(flag) {
                    paths.append(String(arg[arg.index(after: eqIdx)...]))
                }
                index += 1
                continue
            }
            if activePathFlags.contains(arg) {
                if index + 1 < filtered.count {
                    paths.append(filtered[index + 1])
                }
                index += 2
                continue
            }
            if valueTakingOtherFlags.contains(arg) {
                index += 2
                continue
            }
            if !arg.hasPrefix("-") {
                positionals.append(arg)
            }
            index += 1
        }

        if let cmd = filtered.first {
            switch cmd {
            case "build":
                paths.append(contentsOf: positionals.dropFirst())
                paths.append(contentsOf: postDashTokens)
            case "app":
                if filtered.dropFirst().first == "install", filtered.count >= 4 {
                    paths.append(filtered[3])
                }
            case "cp":
                for arg in filtered.dropFirst() where arg != "--" && !isContainerCopyPath(arg) {
                    paths.append(arg)
                }
            default:
                break
            }
        }
        return paths
    }

    private static func validateSingleHostPath(_ rawPath: String) -> String? {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\0") else {
            return "Rejected invalid host path."
        }
        let expanded = (trimmed as NSString).expandingTildeInPath
        let rawURL = URL(fileURLWithPath: expanded)
        if expanded.split(separator: "/").contains("..") || rawURL.pathComponents.contains("..") {
            return "Rejected host path containing parent traversal ('..'): '\(rawURL.lastPathComponent)'."
        }
        var leafStat = Darwin.stat()
        if Darwin.lstat(rawURL.path, &leafStat) == 0, (leafStat.st_mode & S_IFMT) == S_IFLNK {
            return "Rejected symbolic link host path: '\(rawURL.lastPathComponent)'."
        }

        let canonical = MCPAgentPluginExporter.canonicalPathForContainment(rawURL)
        let fm = FileManager.default
        let homeRoot = MCPAgentPluginExporter.canonicalPathForContainment(fm.homeDirectoryForCurrentUser)
        let tempRoot = MCPAgentPluginExporter.canonicalPathForContainment(fm.temporaryDirectory)
        let privateTmpRoot = "/private/tmp"

        let allowedRoots = [homeRoot, tempRoot, privateTmpRoot]
        let insideAllowedRoot = allowedRoots.contains { root in
            MCPAgentPluginExporter.isSameOrInside(canonical, parent: root) && canonical != root
        }
        guard insideAllowedRoot else {
            return "Rejected host path outside user home or temporary directory: '\(rawURL.lastPathComponent)'."
        }

        let lowerCanonical = canonical.lowercased()
        let lowerHomeRoot = homeRoot.lowercased()
        let protectedBundles = [
            MCPAgentPluginExporter.canonicalPathForContainment(Bundle.main.bundleURL),
            "/Applications/MacOver.app"
        ]
        for bundlePath in protectedBundles {
            let lowerBundle = bundlePath.lowercased()
            if MCPAgentPluginExporter.isSameOrInside(lowerCanonical, parent: lowerBundle)
                || MCPAgentPluginExporter.isSameOrInside(lowerBundle, parent: lowerCanonical) {
                return "Rejected host path targeting MacOver.app bundle: '\(rawURL.lastPathComponent)'."
            }
        }

        for sub in sensitiveHomeSubpaths {
            let sensitivePath = lowerHomeRoot + "/" + sub.lowercased()
            if MCPAgentPluginExporter.isSameOrInside(lowerCanonical, parent: sensitivePath)
                || MCPAgentPluginExporter.isSameOrInside(sensitivePath, parent: lowerCanonical) {
                return "Rejected sensitive host path: '\(rawURL.lastPathComponent)'."
            }
        }

        let lastName = rawURL.lastPathComponent.lowercased()
        let lowerPath = canonical.lowercased()
        if lowerPath.contains("/playchain")
            || lastName == "daemon.json"
            || lastName == "mcp-session.json"
            || lastName == "keycover.json"
            || lastName == "mitm-root-key.der"
            || ((lastName == "token" || lastName.hasSuffix(".token"))
                && (lowerPath.contains("/vphone") || lowerPath.contains("/macover"))) {
            return "Rejected protected MacOver credential/session path: '\(rawURL.lastPathComponent)'."
        }
        return nil
    }

    private static func validateBuildCoverfileReferences(in normalizedArgs: [String]) -> String? {
        let filtered = positionalTokens(from: normalizedArgs)
        guard filtered.first == "build" else { return nil }
        let rawPaths = extractHostPathArguments(from: normalizedArgs)
        guard let rawContext = rawPaths.last else { return nil }
        let cleanContext = (rawContext.trimmingCharacters(in: .whitespacesAndNewlines) as NSString)
            .expandingTildeInPath
        let contextURL = URL(fileURLWithPath: cleanContext, isDirectory: true)
        var explicitCoverfilePath: String?
        let skipNextFlags: Set<String> = ["-t", "--tag", "-o", "--output", "--platform", "--device"]
        var idx = 0
        while idx < filtered.count {
            let arg = filtered[idx]
            if arg == "--" { break }
            if arg == "-f" || arg == "--file", idx + 1 < filtered.count {
                explicitCoverfilePath = filtered[idx + 1]
                break
            }
            if arg.hasPrefix("--file=") {
                explicitCoverfilePath = String(arg.dropFirst("--file=".count))
                break
            }
            if skipNextFlags.contains(arg) {
                idx += 2
                continue
            }
            idx += 1
        }
        let coverfileURL: URL
        if let explicitCoverfilePath {
            let cleanFile = (explicitCoverfilePath.trimmingCharacters(in: .whitespacesAndNewlines) as NSString)
                .expandingTildeInPath
            coverfileURL = URL(fileURLWithPath: cleanFile)
        } else {
            coverfileURL = contextURL.appendingPathComponent("Coverfile", isDirectory: false)
            if let defaultFileError = validateSingleHostPath(coverfileURL.path) {
                return defaultFileError
            }
        }
        guard FileManager.default.fileExists(atPath: coverfileURL.path),
              let contents = try? String(contentsOf: coverfileURL, encoding: .utf8) else {
            return nil
        }
        do {
            let parsed = try MCCoverfileParser.parse(contents: contents, contextDirectory: contextURL)
            for step in parsed.steps {
                for relPath in step.instruction.referencedContextPaths {
                    let candidateURL = URL(fileURLWithPath: relPath, relativeTo: contextURL).standardizedFileURL
                    if let error = validateSingleHostPath(candidateURL.path) {
                        return error
                    }
                }
            }
            return nil
        } catch {
            return "Rejected Coverfile context reference: \(error.localizedDescription)"
        }
    }

    private static func parseValidatedArgs(from arguments: [String: MCPJSONValue]) -> [String]? {
        guard let items = arguments["args"]?.arrayValue, items.count <= maxArgumentCount else {
            return nil
        }
        var strings: [String] = []
        strings.reserveCapacity(items.count)
        for item in items {
            guard let value = item.stringValue, !value.contains("\0") else {
                return nil
            }
            strings.append(value)
        }
        return strings
    }

    private static func buildEffectiveArgs(_ normalized: [String], requestedFormat: String) -> [String] {
        guard let first = normalized.first else { return [] }
        if first == "-h" || first == "--help" || first == "help" || first == "--version" || first == "version" {
            return normalized
        }
        let prefixBeforeSeparator = normalized.prefix { $0 != "--" }
        let hasFormat = prefixBeforeSeparator.contains { $0 == "--format" || $0.hasPrefix("--format=") }
        guard !hasFormat else { return normalized }
        return ["--format", requestedFormat] + normalized
    }

    private static func formatOutcome(
        exitCode: Int32,
        stdout: String,
        stderr: String,
        redactSensitiveOutput: Bool = false
    ) -> MCPToolCallResult {
        let finalStdout = redactSensitiveOutput ? MCPDiagnosticsFilter.redactLogText(stdout) : stdout
        let finalStderr = redactSensitiveOutput ? MCPDiagnosticsFilter.redactLogText(stderr) : stderr
        var payload: [String: MCPJSONValue] = [
            "exitCode": .int(Int(exitCode))
        ]
        if exitCode == 0 {
            let trimmed = finalStdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("{") || trimmed.hasPrefix("["),
               let jsonData = trimmed.data(using: .utf8),
               let parsed = try? JSONDecoder().decode(MCPJSONValue.self, from: jsonData),
               parsed.objectValue != nil || parsed.arrayValue != nil {
                payload["data"] = parsed
            } else if !finalStdout.isEmpty {
                payload["stdout"] = .string(finalStdout)
            }
        } else if !finalStdout.isEmpty {
            payload["stdout"] = .string(finalStdout)
        }
        if !finalStderr.isEmpty {
            payload["stderr"] = .string(finalStderr)
        }
        return .json(.object(payload), isError: exitCode != 0)
    }

    private static func isSafeLabelToken(_ token: String) -> Bool {
        !token.isEmpty && token.allSatisfy { ch in
            ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-" || ch == "_")
        }
    }
}
