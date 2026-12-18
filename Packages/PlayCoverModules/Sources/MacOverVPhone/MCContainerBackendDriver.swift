//
//  MCContainerBackendDriver.swift
//  MacOverVPhone
//

import Foundation

public struct MCPrepareBaseVMRequest: Sendable {
    public let vmName: String
    public let spec: String
    public let deviceModel: String?
    public let cpu: Int
    public let memoryMB: Int
    public let diskGB: Int
    public let noTemplate: Bool
    public let iphoneVersion: String?
    public let iphoneBuild: String?
    public let bootstrap: String?
    public let networkMode: String?
    public let unlockAtStartup: Bool?

    public init(
        vmName: String,
        spec: String,
        deviceModel: String? = nil,
        cpu: Int,
        memoryMB: Int,
        diskGB: Int,
        noTemplate: Bool = false,
        iphoneVersion: String? = nil,
        iphoneBuild: String? = nil,
        bootstrap: String? = nil,
        networkMode: String? = nil,
        unlockAtStartup: Bool? = nil
    ) {
        self.vmName = vmName
        self.spec = spec
        self.deviceModel = deviceModel
        self.cpu = cpu
        self.memoryMB = memoryMB
        self.diskGB = diskGB
        self.noTemplate = noTemplate
        self.iphoneVersion = iphoneVersion
        self.iphoneBuild = iphoneBuild
        self.bootstrap = bootstrap
        self.networkMode = networkMode
        self.unlockAtStartup = unlockAtStartup
    }
}

public struct MCVMLaunchRequest: Sendable {
    public let vmName: String
    public let mode: MCContainerExecutionMode
    public let cpu: Int
    public let memoryMB: Int
    public let apiPort: UInt16
    public let apiToken: String

    public init(
        vmName: String,
        mode: MCContainerExecutionMode,
        cpu: Int,
        memoryMB: Int,
        apiPort: UInt16,
        apiToken: String
    ) {
        self.vmName = vmName
        self.mode = mode
        self.cpu = cpu
        self.memoryMB = memoryMB
        self.apiPort = apiPort
        self.apiToken = apiToken
    }
}

public protocol MCContainerBackendDriver: Sendable {
    var driverName: String { get }
    var vphoneRootURL: URL { get }
    var machinesDirectoryURL: URL { get }
    func socketPath(forVMNamed vmName: String) -> String

    func prepareBaseVM(_ request: MCPrepareBaseVMRequest) async throws

    func cloneVM(
        sourceVMName: String,
        targetVMName: String,
        newIdentity: Bool
    ) async throws

    func launchVM(_ request: MCVMLaunchRequest) async throws
    func listVMs() async throws -> [MCVPhoneVMInfo]

    func stopVM(vmName: String) async throws
    func pauseVM(vmName: String) async throws
    func resumeVM(vmName: String) async throws
    func deleteVM(vmName: String) async throws
    func rebaseVM(vmName: String, ontoBaseVMName: String) async throws

    func snapshotCreate(vmName: String, snapshotName: String) async throws
    func snapshotList(vmName: String) async throws -> [MCContainerSnapshotRecord]
    func snapshotRevert(vmName: String, snapshotName: String) async throws
    func snapshotDelete(vmName: String, snapshotName: String) async throws

    func exportVM(vmName: String, outputArchiveURL: URL, maxCompression: Bool) async throws
    func importVM(archiveURL: URL, targetVMName: String) async throws

    func daemonClient(port: UInt16, token: String) throws -> any MCVPhoneDaemonControlling
    func socketClient() -> any MCVPhoneSocketControlling
}

public extension MCContainerBackendDriver {
    var machinesDirectoryURL: URL {
        vphoneRootURL.appendingPathComponent("machines", isDirectory: true)
    }

    func listVMs() async throws -> [MCVPhoneVMInfo] {
        []
    }
}

public final class MCVPhoneBackendDriver: MCContainerBackendDriver, Sendable {
    public let driverName = "vphone"
    public let toolchain: MCVPhoneToolchainManager
    private let executor: any MCVPhoneCommandExecuting
    private let unixSocketClient: any MCVPhoneSocketControlling
    private let launchpadCLIURL: URL?

    public var vphoneRootURL: URL {
        toolchain.config.vphoneRootURL
    }

    public var machinesDirectoryURL: URL {
        vphoneRootURL.appendingPathComponent("machines", isDirectory: true)
    }

    public init(
        toolchain: MCVPhoneToolchainManager = MCVPhoneToolchainManager(),
        executor: any MCVPhoneCommandExecuting = MCProcessVPhoneCLIExecutor(),
        socketClient: any MCVPhoneSocketControlling = MCVPhoneSocketClient(),
        launchpadCLIURL: URL? = nil,
        autoDetectLaunchpad: Bool = true
    ) {
        self.toolchain = toolchain
        self.executor = executor
        self.unixSocketClient = socketClient
        self.launchpadCLIURL = launchpadCLIURL ?? (autoDetectLaunchpad ? toolchain.resolveLaunchpadCLIURL() : nil)
    }

    public func socketPath(forVMNamed vmName: String) -> String {
        machinesDirectoryURL
            .appendingPathComponent(vmName, isDirectory: true)
            .appendingPathComponent("vphone.sock")
            .path
    }

    private struct ParsedImageSpec {
        let explicitTemplate: String?
        let iphoneVersion: String?
        let wantsBootstrap: Bool
    }

    private static func parseImageSpec(_ rawSpec: String) -> ParsedImageSpec {
        let trimmed = rawSpec.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.lowercased() == "default" || trimmed.lowercased() == "ios" {
            return ParsedImageSpec(explicitTemplate: nil, iphoneVersion: nil, wantsBootstrap: false)
        }
        if trimmed.hasPrefix("template:") {
            let tpl = String(trimmed.dropFirst("template:".count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return ParsedImageSpec(
                explicitTemplate: tpl.isEmpty ? nil : tpl,
                iphoneVersion: nil,
                wantsBootstrap: false
            )
        }
        if trimmed.lowercased().hasPrefix("ios:") {
            var rest = String(trimmed.dropFirst("ios:".count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            var wantsBootstrap = false
            if rest.lowercased().hasSuffix("-jb") {
                wantsBootstrap = true
                rest = String(rest.dropLast(3)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            let lower = rest.lowercased()
            let version = (rest.isEmpty || lower == "latest" || lower == "default") ? nil : rest
            return ParsedImageSpec(
                explicitTemplate: nil,
                iphoneVersion: version,
                wantsBootstrap: wantsBootstrap
            )
        }
        return ParsedImageSpec(explicitTemplate: trimmed, iphoneVersion: nil, wantsBootstrap: false)
    }

    public func prepareBaseVM(_ request: MCPrepareBaseVMRequest) async throws {
        let vmName = try Self.validateCLIIdentifier(request.vmName, field: "vmName")
        let parsed = Self.parseImageSpec(request.spec)
        let resolvedVersion = (request.iphoneVersion?.isEmpty == false)
            ? request.iphoneVersion
            : parsed.iphoneVersion
        let resolvedBootstrap: String?
        if let explicit = request.bootstrap, !explicit.isEmpty {
            resolvedBootstrap = explicit
        } else if parsed.wantsBootstrap {
            resolvedBootstrap = "roothide"
        } else {
            resolvedBootstrap = nil
        }
        let activeBundleSource = (try? toolchain.resolveActiveBundle())?.source
        let hasUserSelectedBundle = activeBundleSource == .explicitSelection
            || ProcessInfo.processInfo.environment["MACOVER_VPHONE_BUNDLE"] != nil
        let canUseLaunchpad = launchpadCLIURL != nil
            && !hasUserSelectedBundle
            && parsed.explicitTemplate == nil
            && resolvedVersion == nil
            && request.iphoneBuild == nil
            && resolvedBootstrap == nil
            && !parsed.wantsBootstrap
            && request.unlockAtStartup == nil

        if canUseLaunchpad, let launchpadCLIURL {
            var args = [
                "vm", "create", vmName,
                "--root", machinesDirectoryURL.path,
                "--cpu", String(request.cpu),
                "--memory", String(request.memoryMB),
                "--disk-size", String(request.diskGB)
            ]
            if let deviceModel = request.deviceModel, !deviceModel.isEmpty {
                let validDevice = try Self.validateCLIIdentifier(deviceModel, field: "deviceModel")
                args.append(contentsOf: ["--device", validDevice])
            }
            if let networkMode = request.networkMode, !networkMode.isEmpty {
                let validNetwork = try Self.validateCLIIdentifier(networkMode, field: "networkMode")
                args.append(contentsOf: ["--network", validNetwork])
            }
            if request.noTemplate {
                args.append("--no-template")
            }
            _ = try await runExecutable(
                launchpadCLIURL,
                binaryName: "vphone-launchpad-cli",
                arguments: args,
                timeoutSeconds: 3600
            )
            _ = try await runExecutable(
                launchpadCLIURL,
                binaryName: "vphone-launchpad-cli",
                arguments: ["vm", "stop", vmName, "--root", machinesDirectoryURL.path],
                timeoutSeconds: 90
            )
            return
        }

        var args = [
            "vm", "create", vmName,
            "--cpu", String(request.cpu),
            "--memory", String(request.memoryMB),
            "--disk-size", String(request.diskGB)
        ]
        if let deviceModel = request.deviceModel, !deviceModel.isEmpty {
            let validDevice = try Self.validateCLIIdentifier(deviceModel, field: "deviceModel")
            args.append(contentsOf: ["--device", validDevice])
        }
        if let resolvedVersion, !resolvedVersion.isEmpty {
            let validVer = try Self.validateCLIIdentifier(resolvedVersion, field: "iphoneVersion")
            args.append(contentsOf: ["--iphone-version", validVer])
        }
        if let iphoneBuild = request.iphoneBuild, !iphoneBuild.isEmpty {
            let validBuild = try Self.validateCLIIdentifier(iphoneBuild, field: "iphoneBuild")
            args.append(contentsOf: ["--iphone-build", validBuild])
        }
        if let resolvedBootstrap {
            let validBootstrap = try Self.validateCLIIdentifier(resolvedBootstrap, field: "bootstrap")
            args.append(contentsOf: ["--bootstrap", validBootstrap])
        }
        if let networkMode = request.networkMode, !networkMode.isEmpty {
            let validNet = try Self.validateCLIIdentifier(networkMode, field: "networkMode")
            args.append(contentsOf: ["--network", validNet])
        }
        if let unlock = request.unlockAtStartup {
            args.append(contentsOf: ["--unlock-at-startup", unlock ? "on" : "off"])
        }
        if request.noTemplate {
            args.append("--no-template")
        }
        if let templateID = parsed.explicitTemplate {
            let validTemplate = try Self.validateCLIIdentifier(templateID, field: "templateID")
            args.append(contentsOf: ["--template", validTemplate])
        }
        _ = try await runCLI(args, timeoutSeconds: 3600)
    }

    public func cloneVM(
        sourceVMName: String,
        targetVMName: String,
        newIdentity: Bool
    ) async throws {
        let safeSource = try Self.validateCLIIdentifier(sourceVMName, field: "sourceVMName")
        let safeTarget = try Self.validateCLIIdentifier(targetVMName, field: "targetVMName")
        var args = ["vm", "clone", safeSource, safeTarget]
        if newIdentity {
            args.append("--new-identity")
        }
        _ = try await runCLI(args, timeoutSeconds: 300)
    }

    public func launchVM(_ request: MCVMLaunchRequest) async throws {
        let safeVMName = try Self.validateCLIIdentifier(request.vmName, field: "vmName")
        var configArgs = [
            "vm", "config", safeVMName,
            "--cpu", String(request.cpu),
            "--memory", String(request.memoryMB)
        ]
        if request.mode == .gui {
            configArgs.append(contentsOf: ["--unlock-at-startup", "on"])
        }
        _ = try await runCLI(configArgs, timeoutSeconds: 60)

        var launchArgs = [
            "vm", "launch", safeVMName,
            "--detach",
            "--timeout", "300",
            "--api-listen", "127.0.0.1:\(request.apiPort)"
        ]
        if request.mode == .headless {
            launchArgs.append("--headless")
        }
        // Pass API token ONLY via subprocess environment, never CLI arguments.
        let launchEnv = ["VPHONE_API_TOKEN": request.apiToken]
        do {
            _ = try await runCLI(launchArgs, extraEnvironment: launchEnv, timeoutSeconds: 360)
        } catch let MCRuntimeError.commandFailed(_, _, stderr) where Self.isAMFIBlockedMessage(stderr) {
            if await recoverAMFIWithLaunchpadIfAvailable() {
                _ = try await runCLI(launchArgs, extraEnvironment: launchEnv, timeoutSeconds: 360)
            } else {
                throw MCRuntimeError.commandFailed(binary: "vphone-cli", exitCode: 1, stderr: stderr)
            }
        }
    }

    private static func isAMFIBlockedMessage(_ message: String) -> Bool {
        message.localizedCaseInsensitiveContains("AMFI blocked vphone-vm")
    }

    private func recoverAMFIWithLaunchpadIfAvailable() async -> Bool {
        guard let launchpadCLIURL,
              let bundle = try? toolchain.resolveActiveBundle(),
              let rawVersion = bundle.version,
              let version = try? Self.validateCLIIdentifier(rawVersion, field: "bundleVersion") else {
            return false
        }
        let result = try? await runExecutable(
            launchpadCLIURL,
            binaryName: "vphone-launchpad-cli",
            arguments: ["bundle", "verify", version],
            timeoutSeconds: 60
        )
        return result != nil
    }

    public func listVMs() async throws -> [MCVPhoneVMInfo] {
        let output = try await runCLI(["vm", "list", "--json"], timeoutSeconds: 30)
        return Self.parseVMListJSON(output.stdout)
    }

    public func stopVM(vmName: String) async throws {
        let safeName = try Self.validateCLIIdentifier(vmName, field: "vmName")
        _ = try await runCLI(["vm", "stop", safeName, "--timeout", "20"], timeoutSeconds: 60)
    }

    public func pauseVM(vmName: String) async throws {
        let safeName = try Self.validateCLIIdentifier(vmName, field: "vmName")
        _ = try await runCLI(["vm", "pause", safeName], timeoutSeconds: 60)
    }

    public func resumeVM(vmName: String) async throws {
        let safeName = try Self.validateCLIIdentifier(vmName, field: "vmName")
        _ = try await runCLI(["vm", "resume", safeName], timeoutSeconds: 60)
    }

    public func deleteVM(vmName: String) async throws {
        let safeName = try Self.validateCLIIdentifier(vmName, field: "vmName")
        _ = try await runCLI(["vm", "delete", safeName, "--force"], timeoutSeconds: 120)
    }

    public func rebaseVM(vmName: String, ontoBaseVMName: String) async throws {
        let safeVM = try Self.validateCLIIdentifier(vmName, field: "vmName")
        let safeBase = try Self.validateCLIIdentifier(ontoBaseVMName, field: "ontoBaseVMName")
        _ = try await runCLI(["vm", "rebase", safeVM, "--onto", safeBase], timeoutSeconds: 600)
    }

    public func snapshotCreate(vmName: String, snapshotName: String) async throws {
        let safeVM = try Self.validateCLIIdentifier(vmName, field: "vmName")
        let safeSnapshot = try Self.validateCLIIdentifier(snapshotName, field: "snapshotName")
        _ = try await runCLI(["vm", "snapshot", "create", safeVM, safeSnapshot], timeoutSeconds: 120)
    }

    public func snapshotList(vmName: String) async throws -> [MCContainerSnapshotRecord] {
        let safeVM = try Self.validateCLIIdentifier(vmName, field: "vmName")
        let output = try await runCLI(["vm", "snapshot", "list", safeVM, "--json"], timeoutSeconds: 60)
        if let decoded = Self.parseSnapshotListJSON(output.stdout) {
            return decoded
        }
        return output.stdout
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.hasPrefix("NAME") && !$0.hasPrefix("---") }
            .map { line in
                let name = line.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? line
                return MCContainerSnapshotRecord(name: name, createdAt: nil, rawSummary: line)
            }
    }

    public func snapshotRevert(vmName: String, snapshotName: String) async throws {
        let safeVM = try Self.validateCLIIdentifier(vmName, field: "vmName")
        let safeSnapshot = try Self.validateCLIIdentifier(snapshotName, field: "snapshotName")
        _ = try await runCLI(["vm", "snapshot", "revert", safeVM, safeSnapshot, "--force"], timeoutSeconds: 120)
    }

    public func snapshotDelete(vmName: String, snapshotName: String) async throws {
        let safeVM = try Self.validateCLIIdentifier(vmName, field: "vmName")
        let safeSnapshot = try Self.validateCLIIdentifier(snapshotName, field: "snapshotName")
        _ = try await runCLI(["vm", "snapshot", "delete", safeVM, safeSnapshot, "--force"], timeoutSeconds: 120)
    }

    public func exportVM(vmName: String, outputArchiveURL: URL, maxCompression: Bool) async throws {
        let safeVM = try Self.validateCLIIdentifier(vmName, field: "vmName")
        var args = ["vm", "export", safeVM, "--out", outputArchiveURL.path]
        if maxCompression {
            args.append("--max")
        }
        _ = try await runCLI(args, timeoutSeconds: 1800)
    }

    public func importVM(archiveURL: URL, targetVMName: String) async throws {
        let safeTarget = try Self.validateCLIIdentifier(targetVMName, field: "targetVMName")
        _ = try await runCLI(["vm", "import", archiveURL.path, "--name", safeTarget], timeoutSeconds: 1800)
    }

    public func daemonClient(port: UInt16, token: String) throws -> any MCVPhoneDaemonControlling {
        let endpoint = try MCVPhoneDaemonEndpoint(host: "127.0.0.1", port: port, token: token)
        return MCHTTPVPhoneDaemonClient(endpoint: endpoint)
    }

    public func socketClient() -> any MCVPhoneSocketControlling {
        unixSocketClient
    }

    private func runCLI(
        _ arguments: [String],
        extraEnvironment: [String: String] = [:],
        timeoutSeconds: TimeInterval
    ) async throws -> MCCommandOutput {
        let bundle = try toolchain.resolveActiveBundle()
        return try await runExecutable(
            URL(fileURLWithPath: bundle.cliPath),
            binaryName: "vphone-cli",
            arguments: arguments,
            extraEnvironment: extraEnvironment,
            timeoutSeconds: timeoutSeconds
        )
    }

    private func runExecutable(
        _ executableURL: URL,
        binaryName: String,
        arguments: [String],
        extraEnvironment: [String: String] = [:],
        timeoutSeconds: TimeInterval
    ) async throws -> MCCommandOutput {
        var env: [String: String] = [
            "VPHONE_ROOT": vphoneRootURL.path,
            "VPHONE_LIBRARY_ROOT": machinesDirectoryURL.path
        ]
        for (key, value) in extraEnvironment {
            env[key] = value
        }
        let result = try await executor.run(
            executableURL: executableURL,
            arguments: arguments,
            environment: env,
            workingDirectory: nil,
            timeoutSeconds: timeoutSeconds
        )
        if result.exitCode != 0 {
            let rawText = result.stderr.isEmpty ? result.stdout : result.stderr
            let sanitizedText: String
            if let token = extraEnvironment["VPHONE_API_TOKEN"], !token.isEmpty {
                sanitizedText = rawText.replacingOccurrences(of: token, with: "[redacted]")
            } else {
                sanitizedText = rawText
            }
            throw MCRuntimeError.commandFailed(
                binary: binaryName,
                exitCode: result.exitCode,
                stderr: sanitizedText
            )
        }
        return result
    }

    @discardableResult
    static func validateCLIIdentifier(_ value: String, field: String) throws -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.count <= 128,
              !trimmed.hasPrefix("-"),
              !trimmed.contains(".."),
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains("\0"),
              trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              trimmed.range(of: #"^[A-Za-z0-9][A-Za-z0-9._:,-]{0,127}$"#, options: .regularExpression) != nil else {
            throw MCRuntimeError.invalidArguments("Invalid \(field) identifier '\(value)'.")
        }
        return trimmed
    }

    private static func parseSnapshotListJSON(_ raw: String) -> [MCContainerSnapshotRecord]? {
        guard let data = raw.data(using: .utf8),
              let json = try? JSONDecoder().decode(MCJSONValue.self, from: data) else {
            return nil
        }
        let items = json.arrayValue
            ?? json.objectValue?["snapshots"]?.arrayValue
        guard let items else { return nil }
        return items.compactMap { item -> MCContainerSnapshotRecord? in
            if let name = item.stringValue {
                return MCContainerSnapshotRecord(name: name, createdAt: nil, rawSummary: name)
            }
            guard let entry = item.objectValue,
                  let name = entry["name"]?.stringValue ?? entry["id"]?.stringValue else {
                return nil
            }
            let summary = entry["note"]?.stringValue ?? entry["createdAt"]?.stringValue ?? name
            return MCContainerSnapshotRecord(name: name, createdAt: nil, rawSummary: summary)
        }
    }

    private static func parseVMListJSON(_ raw: String) -> [MCVPhoneVMInfo] {
        guard let data = raw.data(using: .utf8),
              let json = try? JSONDecoder().decode(MCJSONValue.self, from: data) else {
            return []
        }
        let items = json.arrayValue
            ?? json.objectValue?["vms"]?.arrayValue
            ?? json.objectValue?["machines"]?.arrayValue
            ?? []
        return items.compactMap { item -> MCVPhoneVMInfo? in
            guard let entry = item.objectValue,
                  let name = entry["name"]?.stringValue else {
                return nil
            }
            let state = entry["state"]?.stringValue
            let running = entry["running"]?.boolValue ?? (state?.lowercased() == "running")
            return MCVPhoneVMInfo(
                name: name,
                path: entry["path"]?.stringValue,
                state: state,
                running: running,
                cpu: entry["cpu"]?.intValue,
                memoryMB: entry["memoryMB"]?.intValue ?? entry["memory"]?.intValue,
                diskGB: entry["diskGB"]?.intValue ?? entry["diskSize"]?.intValue,
                deviceModel: entry["device"]?.stringValue ?? entry["deviceModel"]?.stringValue
            )
        }
    }
}

/// Shared guest command router: routes `uicache` to `apps.refresh`, `ps`/`launchctl`/`log` to `processes.spawn`,
/// and general shell commands to `vphone.sock` (`{"t":"shell"}`).
enum MCGuestCommandRouter {
    private static let shellMetaCharacters = CharacterSet(charactersIn: "&|;><$`\n\"'\\")

    private static let socketQueue = DispatchQueue(
        label: "app.makedie.MacOver.GuestCommandSocket",
        qos: .userInitiated,
        attributes: .concurrent
    )

    static func runShellString(
        _ command: String,
        socketPath: String,
        socketClient: any MCVPhoneSocketControlling,
        daemon: any MCVPhoneDaemonControlling
    ) async throws -> MCJSONValue {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw MCRuntimeError.invalidArguments("Command cannot be empty.")
        }

        let hasShellMeta = trimmed.rangeOfCharacter(from: shellMetaCharacters) != nil
        if !hasShellMeta {
            let parts = trimmed.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            if let first = parts.first {
                let base = URL(fileURLWithPath: first).lastPathComponent
                if base == "uicache" {
                    return try await daemon.appsRefresh(directory: nil)
                }
                if MCHTTPVPhoneDaemonClient.allowedSpawnExecutables.contains(base) {
                    return try await daemon.spawnProcess(
                        executable: base,
                        arguments: Array(parts.dropFirst()),
                        timeoutMs: 10_000
                    )
                }
            }
        }

        let result = try await withCheckedThrowingContinuation { continuation in
            socketQueue.async {
                do {
                    let shellResult = try socketClient.runShellCommand(
                        socketPath: socketPath,
                        command: trimmed,
                        program: "sh",
                        timeoutSeconds: 60
                    )
                    continuation.resume(returning: shellResult)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
        if result.exitCode != 0 {
            throw MCRuntimeError.commandFailed(
                binary: "vphone.sock/shell",
                exitCode: result.exitCode,
                stderr: result.output
            )
        }
        return .object([
            "exit_code": .integer(Int64(result.exitCode)),
            "stdout": .string(result.output)
        ])
    }

    static func runArguments(
        _ command: [String],
        socketPath: String,
        socketClient: any MCVPhoneSocketControlling,
        daemon: any MCVPhoneDaemonControlling
    ) async throws -> MCJSONValue {
        guard let first = command.first, !first.isEmpty else {
            throw MCRuntimeError.invalidArguments("Command executable cannot be empty.")
        }
        if first == "/bin/sh", command.count >= 3, command[1] == "-c" {
            let script = command.dropFirst(2).joined(separator: " ")
            return try await runShellString(
                script,
                socketPath: socketPath,
                socketClient: socketClient,
                daemon: daemon
            )
        }
        let base = URL(fileURLWithPath: first).lastPathComponent
        if base == "uicache" {
            return try await daemon.appsRefresh(directory: nil)
        }
        if MCHTTPVPhoneDaemonClient.allowedSpawnExecutables.contains(base) {
            return try await daemon.spawnProcess(
                executable: base,
                arguments: Array(command.dropFirst()),
                timeoutMs: 10_000
            )
        }
        let shellLine = command.map(shellQuote).joined(separator: " ")
        return try await runShellString(
            shellLine,
            socketPath: socketPath,
            socketClient: socketClient,
            daemon: daemon
        )
    }

    private static func shellQuote(_ arg: String) -> String {
        if arg.isEmpty { return "''" }
        let safeSet = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_./:=@"))
        if arg.unicodeScalars.allSatisfy({ safeSet.contains($0) }) {
            return arg
        }
        return "'" + arg.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }
}
