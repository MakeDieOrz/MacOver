//
//  MCTestDoubles.swift
//  MacOverVPhoneSPMTests
//

import Foundation
import MacOverVPhone
import Synchronization

final class MCTempWorkspace: @unchecked Sendable {
    let rootURL: URL
    let runtimeRootURL: URL
    let vphoneRootURL: URL
    let bundleURL: URL
    let cliURL: URL

    init(name: String = "MacOverVPhoneTests") throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
        let runtime = base.appendingPathComponent("VPhoneRuntime", isDirectory: true)
        let vphone = base.appendingPathComponent(".vphone", isDirectory: true)
        let bundle = base.appendingPathComponent("VPhone.bundle", isDirectory: true)
        let macOSDir = bundle.appendingPathComponent("Contents/MacOS", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: runtime, withIntermediateDirectories: true)
        try fm.createDirectory(
            at: vphone.appendingPathComponent("machines", isDirectory: true),
            withIntermediateDirectories: true
        )
        try fm.createDirectory(at: macOSDir, withIntermediateDirectories: true)

        let plistData = try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleShortVersionString": "2.19.0"],
            format: .xml,
            options: 0
        )
        try plistData.write(to: bundle.appendingPathComponent("Contents/Info.plist"))

        let cli = macOSDir.appendingPathComponent("vphone-cli")
        try Data("#!/bin/sh\necho ok\n".utf8).write(to: cli)
        try fm.setAttributes([.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: cli.path)

        self.rootURL = base
        self.runtimeRootURL = runtime
        self.vphoneRootURL = vphone
        self.bundleURL = bundle
        self.cliURL = cli
    }

    deinit {
        try? FileManager.default.removeItem(at: rootURL)
    }

    func makeToolchain() -> MCVPhoneToolchainManager {
        MCVPhoneToolchainManager(
            config: MCVPhoneToolchainConfig(
                runtimeRootURL: runtimeRootURL,
                vphoneRootURL: vphoneRootURL,
                explicitBundleURL: bundleURL
            )
        )
    }
}

final class FakeVPhoneCLIExecutor: MCVPhoneCommandExecuting, @unchecked Sendable {
    struct Invocation: Equatable, Sendable {
        let executablePath: String
        let arguments: [String]
        let environment: [String: String]
    }

    private let lock = Mutex<[Invocation]>([])
    var handler: @Sendable (Invocation) throws -> MCCommandOutput = { _ in
        MCCommandOutput(exitCode: 0, stdout: "ok\n", stderr: "")
    }

    var invocations: [Invocation] {
        lock.withLock { $0 }
    }

    func run(
        executableURL: URL,
        arguments: [String],
        environment: [String: String],
        workingDirectory: URL?,
        timeoutSeconds: TimeInterval?
    ) async throws -> MCCommandOutput {
        let call = Invocation(
            executablePath: executableURL.path,
            arguments: arguments,
            environment: environment
        )
        lock.withLock { $0.append(call) }
        return try handler(call)
    }
}

final class FakeDaemonClient: MCVPhoneDaemonControlling, @unchecked Sendable {
    struct State: Sendable {
        var healthy = true
        var installedCAs: [String] = []
        var installedIPAs: [String] = []
        var installedIPABytes: [Int] = []
        var uploadedFiles: [String: Data] = [:]
        var rpcCalls: [(method: String, params: [String: MCJSONValue]?)] = []
        var rpcResponses: [String: MCJSONValue] = [:]
        var foregroundReplies: [MCJSONValue] = []
        var spawnedCommands: [(executable: String, arguments: [String])] = []
        var refreshDirectories: [String?] = []
        var apps: [MCGuestAppInfo] = [
            MCGuestAppInfo(bundleIdentifier: "com.example.demo", name: "Demo", version: "1.0")
        ]
        var launchedBundles: [String] = []
        var terminatedBundles: [String] = []
        var uninstalledBundles: [String] = []
        var settings: [String: MCJSONValue] = [:]
        var failOnSpawnCommand: String?
        var failOnAppsRefresh = false
    }

    private let lock = Mutex<State>(State())

    func mutate(_ body: (inout State) -> Void) {
        lock.withLock { body(&$0) }
    }

    func snapshot() -> State {
        lock.withLock { $0 }
    }

    func healthStatus() async throws -> MCVPhoneHealthStatus {
        let healthy = lock.withLock { $0.healthy }
        return MCVPhoneHealthStatus(name: "vphoned", apiVersion: 1, status: healthy ? "ok" : "error")
    }

    func health() async throws -> Bool {
        lock.withLock { $0.healthy }
    }

    func methodsList() async throws -> Set<String> {
        ["methods.list", "apps.list", "apps.install", "apps.launch", "apps.refresh", "processes.spawn"]
    }

    func rpc(method: String, params: [String: MCJSONValue]?) async throws -> MCJSONValue {
        let custom = lock.withLock { state -> MCJSONValue? in
            state.rpcCalls.append((method, params))
            return state.rpcResponses[method]
        }
        return custom ?? .object(["ok": .bool(true)])
    }

    func appsList(filter: String?) async throws -> [MCGuestAppInfo] {
        lock.withLock { $0.apps }
    }

    func appsRefresh(directory: String?) async throws -> MCJSONValue {
        let shouldFail = lock.withLock { $0.failOnAppsRefresh }
        if shouldFail {
            throw MCRuntimeError.daemonUnavailable("Simulated apps.refresh failure")
        }
        lock.withLock { $0.refreshDirectories.append(directory) }
        return .object(["registered": .integer(1)])
    }

    func appInstall(localIPAURL: URL) async throws -> MCJSONValue {
        let attrs = try? FileManager.default.attributesOfItem(atPath: localIPAURL.path)
        let size = (attrs?[.size] as? NSNumber)?.intValue ?? 0
        lock.withLock {
            $0.installedIPAs.append(localIPAURL.lastPathComponent)
            $0.installedIPABytes.append(size)
        }
        return .object(["installed": .bool(true)])
    }

    func appLaunch(bundleID: String) async throws {
        lock.withLock { $0.launchedBundles.append(bundleID) }
    }

    func appTerminate(bundleID: String) async throws {
        lock.withLock { $0.terminatedBundles.append(bundleID) }
    }

    func appUninstall(bundleID: String) async throws -> MCJSONValue {
        lock.withLock { $0.uninstalledBundles.append(bundleID) }
        return .object(["uninstalled": .bool(true)])
    }

    func appInfo(bundleID: String) async throws -> MCJSONValue {
        .object(["bundle_id": .string(bundleID)])
    }

    func foregroundApp() async throws -> MCJSONValue {
        lock.withLock { state in
            if !state.foregroundReplies.isEmpty {
                return state.foregroundReplies.removeFirst()
            }
            return .object(["bundle_id": .string("com.example.demo")])
        }
    }

    func uploadFile(localURL: URL, guestPath: String, mode: String?) async throws {
        let data = try Data(contentsOf: localURL)
        lock.withLock { $0.uploadedFiles[guestPath] = data }
    }

    func downloadFile(guestPath: String, localURL: URL) async throws {
        let data = lock.withLock { $0.uploadedFiles[guestPath] } ?? Data("guest-file".utf8)
        try data.write(to: localURL)
    }

    func spawnProcess(
        executable: String,
        arguments: [String],
        timeoutMs: Int?
    ) async throws -> MCJSONValue {
        let joined = ([executable] + arguments).joined(separator: " ")
        let failPattern = lock.withLock { $0.failOnSpawnCommand }
        if let failPattern, joined.contains(failPattern) {
            throw MCRuntimeError.daemonUnavailable("Simulated RUN failure: \(failPattern)")
        }
        lock.withLock { $0.spawnedCommands.append((executable, arguments)) }
        return .object(["stdout": .string("ran: \(joined)"), "exit_code": .integer(0)])
    }

    func evalScript(source: String, timeoutMs: Int?) async throws -> MCJSONValue {
        .object(["ok": .bool(true)])
    }

    func settingGet(domain: String, key: String?) async throws -> MCJSONValue {
        let fullKey = "\(domain):\(key ?? "")"
        let value = lock.withLock { $0.settings[fullKey] ?? .null }
        return .object(["domain": .string(domain), "value": value])
    }

    func settingSet(
        domain: String,
        key: String,
        value: MCJSONValue,
        type: String?
    ) async throws -> MCJSONValue {
        let fullKey = "\(domain):\(key)"
        lock.withLock { $0.settings[fullKey] = value }
        return .object(["domain": .string(domain), "key": .string(key), "value": value])
    }

    func settingDelete(domain: String, key: String) async throws -> MCJSONValue {
        let fullKey = "\(domain):\(key)"
        _ = lock.withLock { $0.settings.removeValue(forKey: fullKey) }
        return .object(["removed": .bool(true)])
    }

    func installCA(pemData: Data, admin: Bool) async throws {
        let text = String(data: pemData, encoding: .utf8) ?? ""
        lock.withLock { $0.installedCAs.append(text) }
    }

    func listCAs() async throws -> MCJSONValue {
        .array([])
    }

    func removeCA(sha256: String) async throws {}

    func syslog(seconds: Int) async throws -> String {
        "syslog sample (\(seconds)s)"
    }

    func crashes(bundleID: String?) async throws -> MCJSONValue {
        .object(["count": .integer(0), "crashes": .array([])])
    }

    func crashContent(path: String) async throws -> MCJSONValue {
        .object(["path": .string(path), "content": .string("")])
    }
}

final class FakeSocketClient: MCVPhoneSocketControlling, @unchecked Sendable {
    struct State: Sendable {
        var pingResult = true
        var shellCommands: [String] = []
        var shellPrograms: [String?] = []
        var requests: [(socketPath: String, payload: [String: MCJSONValue])] = []
        var shellExitCode: Int32 = 0
    }

    private let lock = Mutex<State>(State())

    func mutate(_ body: (inout State) -> Void) {
        lock.withLock { body(&$0) }
    }

    func snapshot() -> State {
        lock.withLock { $0 }
    }

    func sendRequest(
        socketPath: String,
        payload: [String: MCJSONValue],
        timeoutSeconds: TimeInterval
    ) throws -> MCJSONValue {
        lock.withLock { $0.requests.append((socketPath, payload)) }
        let ok = lock.withLock { $0.pingResult }
        return .object(["ok": .bool(ok)])
    }

    func ping(socketPath: String) throws -> Bool {
        lock.withLock { $0.pingResult }
    }

    func runShellCommand(
        socketPath: String,
        command: String,
        program: String?,
        timeoutSeconds: TimeInterval
    ) throws -> MCVPhoneShellResult {
        lock.withLock {
            $0.shellCommands.append(command)
            $0.shellPrograms.append(program)
        }
        let exitCode = lock.withLock { $0.shellExitCode }
        return MCVPhoneShellResult(output: "shell: \(command)", exitCode: exitCode, signal: nil)
    }
}

final class FakeContainerBackendDriver: MCContainerBackendDriver, @unchecked Sendable {
    struct RecordedLaunch: Equatable, Sendable {
        let vmName: String
        let mode: MCContainerExecutionMode
        let cpu: Int
        let memoryMB: Int
        let apiPort: UInt16
        let apiToken: String
    }

    struct State: Sendable {
        var preparedVMs: [(vmName: String, spec: String, noTemplate: Bool)] = []
        var clonedVMs: [(src: String, dst: String, newIdentity: Bool)] = []
        var launches: [RecordedLaunch] = []
        var stoppedVMs: [String] = []
        var pausedVMs: [String] = []
        var resumedVMs: [String] = []
        var deletedVMs: [String] = []
        var snapshots: [String: [String]] = [:]
        var exportedArchives: [String: URL] = [:]
        var shouldFailLaunch = false
        var onLaunch: (@Sendable () -> Void)?
    }

    let driverName = "fake-vphone"
    let vphoneRootURL: URL
    let daemon: FakeDaemonClient
    let fakeSocket: FakeSocketClient
    private let lock = Mutex<State>(State())

    init(
        vphoneRootURL: URL,
        daemon: FakeDaemonClient = FakeDaemonClient(),
        socketClient: FakeSocketClient = FakeSocketClient()
    ) {
        self.vphoneRootURL = vphoneRootURL
        self.daemon = daemon
        self.fakeSocket = socketClient
    }

    func snapshot() -> State {
        lock.withLock { $0 }
    }

    func setShouldFailLaunch(_ fail: Bool) {
        lock.withLock { $0.shouldFailLaunch = fail }
    }

    func setOnLaunch(_ hook: (@Sendable () -> Void)?) {
        lock.withLock { $0.onLaunch = hook }
    }

    func socketPath(forVMNamed vmName: String) -> String {
        vphoneRootURL.appendingPathComponent("machines/\(vmName)/vphone.sock").path
    }

    func prepareBaseVM(_ request: MCPrepareBaseVMRequest) async throws {
        let dir = vphoneRootURL.appendingPathComponent("machines/\(request.vmName)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        lock.withLock { $0.preparedVMs.append((request.vmName, request.spec, request.noTemplate)) }
    }

    func cloneVM(sourceVMName: String, targetVMName: String, newIdentity: Bool) async throws {
        let dir = vphoneRootURL.appendingPathComponent("machines/\(targetVMName)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        lock.withLock { $0.clonedVMs.append((sourceVMName, targetVMName, newIdentity)) }
    }

    func launchVM(_ request: MCVMLaunchRequest) async throws {
        let (fail, onLaunch) = lock.withLock { ($0.shouldFailLaunch, $0.onLaunch) }
        if fail {
            throw MCRuntimeError.commandFailed(binary: "vphone-cli", exitCode: 1, stderr: "simulated boot failure")
        }
        lock.withLock {
            $0.launches.append(RecordedLaunch(
                vmName: request.vmName,
                mode: request.mode,
                cpu: request.cpu,
                memoryMB: request.memoryMB,
                apiPort: request.apiPort,
                apiToken: request.apiToken
            ))
        }
        onLaunch?()
    }

    func stopVM(vmName: String) async throws {
        lock.withLock { $0.stoppedVMs.append(vmName) }
    }

    func pauseVM(vmName: String) async throws {
        lock.withLock { $0.pausedVMs.append(vmName) }
    }

    func resumeVM(vmName: String) async throws {
        lock.withLock { $0.resumedVMs.append(vmName) }
    }

    func deleteVM(vmName: String) async throws {
        lock.withLock { $0.deletedVMs.append(vmName) }
        let dir = vphoneRootURL.appendingPathComponent("machines/\(vmName)", isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
    }

    func rebaseVM(vmName: String, ontoBaseVMName: String) async throws {}

    func snapshotCreate(vmName: String, snapshotName: String) async throws {
        lock.withLock { $0.snapshots[vmName, default: []].append(snapshotName) }
    }

    func snapshotList(vmName: String) async throws -> [MCContainerSnapshotRecord] {
        let names = lock.withLock { $0.snapshots[vmName] ?? [] }
        return names.map { MCContainerSnapshotRecord(name: $0) }
    }

    func snapshotRevert(vmName: String, snapshotName: String) async throws {}

    func snapshotDelete(vmName: String, snapshotName: String) async throws {
        lock.withLock { $0.snapshots[vmName]?.removeAll { $0 == snapshotName } }
    }

    func exportVM(vmName: String, outputArchiveURL: URL, maxCompression: Bool) async throws {
        lock.withLock { $0.exportedArchives[vmName] = outputArchiveURL }
        try Data("tzst-archive-\(vmName)".utf8).write(to: outputArchiveURL)
    }

    func importVM(archiveURL: URL, targetVMName: String) async throws {
        let dir = vphoneRootURL.appendingPathComponent("machines/\(targetVMName)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    func daemonClient(port: UInt16, token: String) throws -> any MCVPhoneDaemonControlling {
        daemon
    }

    func socketClient() -> any MCVPhoneSocketControlling {
        fakeSocket
    }
}
