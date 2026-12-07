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
      - `bundle ls` / `bundle use <path-or-ver>` / `bundle verify [path]`
    - **Images & Coverfiles**:
      - `image ls` (`images`), `image pull <spec> [--tag <name:tag>] [--device <model>]`, `image tag <src> <dst>`
      - `image save <image> -o <file.tzst> [--max]`, `image load -i <archive.tzst> [-t <name:tag>]`
      - `build -t <name:tag> [-f Coverfile] [--no-cache] <context-dir>`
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
      - `app ls <container>`, `app refresh <container>`, `app install <container> <local.ipa>`
      - `app launch <container> <bundleID>`, `app stop <container> <bundleID>`,
        `app uninstall <container> <bundleID>` *(confirm)*
      - `logs [--crashes] [--seconds N] <container>`,
        `cp <local> <container>:<path> | <container>:<path> <local>`
      - `exec <container> -- <cmd...>` *(confirm)*

    ## Output Format & Safety Rules

    - `macover_cli` defaults to `format: "json"` (prepending `--format json` when
      `--format` is omitted) and parses JSON stdout into `data`.
    - Destructive or privileged shell commands (`rm`, `image rm`, `image prune`,
      `checkpoint restore`, `checkpoint rm`, `app uninstall`, `exec`) fail unless
      `confirmed: true` is passed after explicit user confirmation.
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
        "host", "bundle", "image", "checkpoint", "app"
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

    public static func confirmationRequirement(for normalizedArgs: [String]) -> String? {
        let tokens = positionalTokens(from: normalizedArgs)
        guard let cmd = tokens.first else { return nil }
        let sub = tokens.dropFirst().first
        switch cmd {
        case "rm":
            return "rm"
        case "exec":
            return "exec"
        case "image":
            if sub == "rm" || sub == "prune" {
                return "image \(sub ?? "")"
            }
            return nil
        case "checkpoint":
            if sub == "restore" || sub == "rm" {
                return "checkpoint \(sub ?? "")"
            }
            return nil
        case "app":
            if sub == "uninstall" {
                return "app uninstall"
            }
            return nil
        default:
            return nil
        }
    }

    public static func isMutatingCommand(_ normalizedArgs: [String]) -> Bool {
        let tokens = positionalTokens(from: normalizedArgs)
        guard let cmd = tokens.first else { return false }
        if readOnlyCommands.contains(cmd) {
            return false
        }
        let sub = tokens.dropFirst().first
        switch cmd {
        case "bundle":
            return !(sub == "ls" || sub == "verify")
        case "image":
            return !(sub == nil || sub == "ls")
        case "checkpoint":
            return sub != "ls"
        case "app":
            return sub != "ls"
        default:
            return true
        }
    }

    public static func operationLabel(fromArguments arguments: [String: MCPJSONValue]) -> String? {
        guard let rawValues = arguments["args"]?.arrayValue else { return nil }
        let rawStrings = rawValues.compactMap(\.stringValue)
        guard rawStrings.count == rawValues.count else { return nil }
        let normalized = normalizeArguments(rawStrings)
        let tokens = positionalTokens(from: normalized)
        guard let cmd = tokens.first else { return "help" }
        if cmd == "-h" || cmd == "--help" || cmd == "help" {
            return "help"
        }
        if cmd == "--version" || cmd == "version" {
            return "version"
        }
        guard isSafeLabelToken(cmd) else { return nil }
        if compoundSubcommandRoots.contains(cmd),
           let sub = tokens.dropFirst().first,
           isSafeLabelToken(sub) {
            return "\(cmd) \(sub)"
        }
        return cmd
    }

    public static func recommendedTimeoutSeconds(forArguments arguments: [String: MCPJSONValue]) -> Double {
        guard let rawValues = arguments["args"]?.arrayValue else { return 120.0 }
        let rawStrings = rawValues.compactMap(\.stringValue)
        let tokens = positionalTokens(from: normalizeArguments(rawStrings))
        guard let cmd = tokens.first else { return 120.0 }
        switch cmd {
        case "build", "run", "start", "commit", "checkpoint":
            return 300.0
        case "image":
            let sub = tokens.dropFirst().first
            if sub == "pull" || sub == "save" || sub == "load" {
                return 300.0
            }
            return 120.0
        default:
            return 120.0
        }
    }

    public static func execute(
        arguments: [String: MCPJSONValue],
        manager: MCContainerManager
    ) async -> MCPToolCallResult {
        await executeDetailed(arguments: arguments, manager: manager).result
    }

    public static func executeDetailed(
        arguments: [String: MCPJSONValue],
        manager: MCContainerManager
    ) async -> MCPCLICommandOutcome {
        guard let rawArgs = parseValidatedArgs(from: arguments) else {
            return MCPCLICommandOutcome(
                result: .text(
                    "Invalid 'args': expected array of up to \(maxArgumentCount) non-null strings.",
                    isError: true
                ),
                exitCode: 2,
                shouldReloadRuntime: false
            )
        }

        let requestedFormat: String
        if let rawFormatValue = arguments["format"] {
            guard let formatStr = rawFormatValue.stringValue?.lowercased(),
                  formatStr == "json" || formatStr == "table" else {
                return MCPCLICommandOutcome(
                    result: .text("Invalid 'format': expected 'json' or 'table'.", isError: true),
                    exitCode: 2,
                    shouldReloadRuntime: false
                )
            }
            requestedFormat = formatStr
        } else {
            requestedFormat = "json"
        }

        let normalized = normalizeArguments(rawArgs)
        if let gatedOp = confirmationRequirement(for: normalized),
           arguments.bool("confirmed") != true {
            return MCPCLICommandOutcome(
                result: .text(
                    "CLI operation '\(gatedOp)' requires explicit user confirmation. "
                        + "Confirm with the user and retry with confirmed: true.",
                    isError: true
                ),
                exitCode: 2,
                shouldReloadRuntime: false
            )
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
        let exitCode = await worker.value

        let result = formatOutcome(exitCode: exitCode, stdout: stdoutBuffer.text, stderr: stderrBuffer.text)
        let shouldReload = (exitCode == 0) && isMutatingCommand(normalized)
        return MCPCLICommandOutcome(result: result, exitCode: exitCode, shouldReloadRuntime: shouldReload)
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

    private static func formatOutcome(exitCode: Int32, stdout: String, stderr: String) -> MCPToolCallResult {
        var payload: [String: MCPJSONValue] = [
            "exitCode": .int(Int(exitCode))
        ]
        if exitCode == 0 {
            let trimmed = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("{") || trimmed.hasPrefix("["),
               let jsonData = trimmed.data(using: .utf8),
               let parsed = try? JSONDecoder().decode(MCPJSONValue.self, from: jsonData),
               parsed.objectValue != nil || parsed.arrayValue != nil {
                payload["data"] = parsed
            } else if !stdout.isEmpty {
                payload["stdout"] = .string(stdout)
            }
        } else if !stdout.isEmpty {
            payload["stdout"] = .string(stdout)
        }
        if !stderr.isEmpty {
            payload["stderr"] = .string(stderr)
        }
        return .json(.object(payload), isError: exitCode != 0)
    }

    private static func isSafeLabelToken(_ token: String) -> Bool {
        !token.isEmpty && token.allSatisfy { ch in
            ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-" || ch == "_")
        }
    }
}
