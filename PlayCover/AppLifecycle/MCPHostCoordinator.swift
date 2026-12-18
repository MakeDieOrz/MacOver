import AppKit
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import MacOverVPhone
import Observation
import PlayCoverCore
import PlayCoverKeymapping
import PlayCoverMCP
import PlayCoverMachO
import PlayCoverNetwork
import PlayCoverTelemetry
import Synchronization
import UniformTypeIdentifiers

struct MCPToolCallRecord: Identifiable, Sendable, Equatable {
    let id = UUID()
    let tool: String
    let operation: String?
    let bundleID: String?
    let startedAt: Date
    let durationMs: Double
    let isError: Bool

    init(
        tool: String,
        operation: String? = nil,
        bundleID: String? = nil,
        startedAt: Date,
        durationMs: Double,
        isError: Bool
    ) {
        self.tool = tool
        self.operation = operation
        self.bundleID = bundleID
        self.startedAt = startedAt
        self.durationMs = durationMs
        self.isError = isError
    }
}

nonisolated private struct WebDOMNodesResponse: Decodable, Sendable {
    let nodes: [UITreeNode]?
}

@MainActor
@Observable
final class MCPHostCoordinator {
    let preferences: MCPPreferences
    let extensionStore: MCPExtensionStore
    private(set) var isRunning = false
    private(set) var daemonPort: UInt16?
    private(set) var bridgePort: UInt16?
    private(set) var connectedBridgeBundleIDs: [String] = []
    private(set) var axTrusted: Bool = AXAccessibilityEngine.isProcessTrusted(prompt: false)
    private(set) var lastError: String?
    /// Ring buffer (newest last) of recent tool-call summaries, shown read-only in the 1.1 console.
    private(set) var recentToolCalls: [MCPToolCallRecord] = []
    static let recentToolCallLimit = 100

    @ObservationIgnored weak var dependencies: PlayCoverDependencies?
    @ObservationIgnored private let bridgeHub = MCPBridgeHub(requireAppBundleMatch: true)
    @ObservationIgnored private let axEngine = AXAccessibilityEngine()
    @ObservationIgnored private let revisionStore = UITreeRevisionStore()
    @ObservationIgnored private lazy var extensionRunner = MCPExtensionRunner(coordinator: self)
    @ObservationIgnored private let expectedExecutablePaths = Mutex<[String: String]>([:])
    @ObservationIgnored private var lastAppsExecutableSignature: [String] = []
    @ObservationIgnored private let diagnosticsQueue = DispatchQueue(
        label: "app.makedie.MacOver.MCPHostCoordinator.diagnostics",
        qos: .utility,
        attributes: .concurrent
    )
    @ObservationIgnored private var daemonServer: MCPLoopbackServer?
    @ObservationIgnored private var startedDeferred = false
    @ObservationIgnored private var clipboardBusy = false
    @ObservationIgnored private var clipboardWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var appActiveObserver: NSObjectProtocol?

    init(
        preferences: MCPPreferences,
        extensionStore: MCPExtensionStore? = nil
    ) {
        self.preferences = preferences
        self.extensionStore = extensionStore ?? MCPExtensionStore()
    }

    func startIfEnabled() {
        refreshAXTrustStatus(prompt: false)
        guard !ProcessInfo.isRunningUnitTests else { return }
        if appActiveObserver == nil {
            appActiveObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    _ = self?.refreshAXTrustStatus(prompt: false)
                }
            }
        }
        if preferences.isEnabled {
            start()
        } else {
            MCPDaemonSessionFile.remove()
        }
    }

    func setEnabled(_ enabled: Bool) {
        preferences.isEnabled = enabled
        if enabled {
            start()
        } else {
            stop()
        }
    }

    func start() {
        guard !isRunning else { return }
        do {
            let bPort = try bridgeHub.start()
            let server = MCPLoopbackServer { [weak self] toolName, arguments in
                guard let self else {
                    return .text("MacOver host coordinator deallocated", isError: true)
                }
                let startedAt = Date()
                let result = await self.handleToolCall(name: toolName, arguments: arguments)
                await self.recordToolCall(name: toolName, arguments: arguments, startedAt: startedAt, result: result)
                return result
            }
            let (dPort, token) = try server.start()
            self.daemonServer = server
            let session = MCPDaemonSession(
                port: dPort,
                token: token,
                pid: ProcessInfo.processInfo.processIdentifier,
                version: MCPProtocol.serverVersion
            )
            try MCPDaemonSessionFile.write(session)
            self.daemonPort = dPort
            self.bridgePort = bPort
            self.isRunning = true
            self.lastError = nil
        } catch {
            self.lastError = error.localizedDescription
            stop()
        }
    }

    func stop() {
        daemonServer?.stop()
        daemonServer = nil
        bridgeHub.stop()
        MCPDaemonSessionFile.remove()
        isRunning = false
        daemonPort = nil
        bridgePort = nil
        connectedBridgeBundleIDs = []
    }

    func prepareForHostTermination() {
        if let appActiveObserver {
            NotificationCenter.default.removeObserver(appActiveObserver)
            self.appActiveObserver = nil
        }
        stop()
    }

    /// Records a read-only summary of a completed tool call for the 1.1 MCP console.
    /// Only the tool name, target bundle id, timing and error flag are kept; argument
    /// contents and results are never stored.
    func recordToolCall(
        name: String,
        arguments: [String: MCPJSONValue],
        startedAt: Date,
        result: MCPToolCallResult
    ) {
        var bundleID: String?
        if case .string(let value)? = arguments["bundleID"], !value.isEmpty {
            bundleID = value
        }
        let op: String?
        if name == "macover_cli" {
            op = MCPCLICommandExecutor.operationLabel(fromArguments: arguments)
        } else {
            op = arguments.string("op") ?? arguments.string("action") ?? arguments.string("condition")
        }
        let record = MCPToolCallRecord(
            tool: name,
            operation: op,
            bundleID: bundleID,
            startedAt: startedAt,
            durationMs: max(0, Date().timeIntervalSince(startedAt) * 1000),
            isError: result.isError ?? false
        )
        recentToolCalls.append(record)
        let overflow = recentToolCalls.count - Self.recentToolCallLimit
        if overflow > 0 {
            recentToolCalls.removeFirst(overflow)
        }
    }

    func clearRecentToolCalls() {
        recentToolCalls.removeAll()
    }

    func handleAppTerminated(bundleID: String) {
        guard !bundleID.isEmpty else { return }
        bridgeHub.disconnect(bundleID: bundleID)
        revisionStore.clear(bundleID: bundleID)
        Task { await axEngine.clearCache(for: bundleID) }
        syncBridgeState()
    }

    @discardableResult
    func refreshAXTrustStatus(prompt: Bool = false) -> Bool {
        let trusted = AXAccessibilityEngine.isProcessTrusted(prompt: prompt)
        axTrusted = trusted
        return trusted
    }

    nonisolated func prepareAutomationEnvironment(for bundleID: String) -> [String: String] {
        guard !bundleID.isEmpty,
              let port = bridgeHub.currentPort else {
            return [:]
        }
        let expectedPath = expectedExecutablePaths.withLock { $0[bundleID] }
        let token = bridgeHub.issueLaunchToken(
            for: bundleID,
            expectedExecutablePath: expectedPath,
            ttlSeconds: 15.0
        )
        return [
            "MACOVER_AUTOMATION_PORT": String(port),
            "MACOVER_AUTOMATION_TOKEN": token,
            "MACOVER_AUTOMATION_BUNDLE_ID": bundleID
        ]
    }

    func syncBridgeState() {
        let nextIDs = bridgeHub.connectedBundleIDs()
        if nextIDs != connectedBridgeBundleIDs {
            connectedBridgeBundleIDs = nextIDs
        }
        cacheExpectedExecutablePaths()
    }

    func handleToolCall(name: String, arguments: [String: MCPJSONValue]) async -> MCPToolCallResult {
        syncBridgeState()
        switch name {
        case "macover_apps":
            return await handleAppsTool(arguments)
        case "macover_settings":
            return await handleSettingsTool(arguments)
        case "macover_ui_snapshot":
            return await handleUISnapshotTool(arguments)
        case "macover_act":
            return await handleActTool(arguments)
        case "macover_wait":
            return await handleWaitTool(arguments)
        case "macover_screenshot":
            return await handleScreenshotTool(arguments)
        case "macover_network":
            return await handleNetworkTool(arguments)
        case "macover_network_rules":
            return await handleNetworkRulesTool(arguments)
        case "macover_diagnostics":
            return await handleDiagnosticsTool(arguments)
        case "macover_keymap":
            return handleKeymapTool(arguments)
        case "macover_ext":
            return await handleExtTool(arguments)
        case "macover_cli":
            return await handleCLITool(arguments)
        case "lumine_start":
            return await handleLumineTool(op: "start", args: arguments)
        case "lumine_stop":
            return await handleLumineTool(op: "stop", args: arguments)
        case "lumine_status":
            return await handleLumineTool(op: "status", args: arguments)
        default:
            return .text("Unknown tool: \(name)", isError: true)
        }
    }

    private func handleLumineTool(op: String, args: [String: MCPJSONValue]) async -> MCPToolCallResult {
        var validatedBundleID = ""
        if op == "start" {
            guard args.bool("confirmed") == true else {
                return .text(
                    "Confirmation required: pass confirmed=true to start Lumine 2 autonomous control.",
                    isError: true
                )
            }
            guard let bundleID = args.string("bundleID")?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !bundleID.isEmpty else {
                return .text("Missing required 'bundleID' parameter.", isError: true)
            }
            if LumineAgentCoordinator.isVPhoneBundleIdentifier(bundleID) {
                return .text(LumineCoordinatorError.vphoneNotSupported(bundleID).localizedDescription, isError: true)
            }
            validatedBundleID = bundleID
        }
        guard let lumine = dependencies?.lumineCoordinator else {
            return .text("Lumine coordinator is unavailable.", isError: true)
        }
        if op == "start" {
            do {
                try await lumine.startSession(
                    bundleID: validatedBundleID,
                    endpointID: args.string("endpointID"),
                    templateID: args.string("templateID"),
                    instruction: args.string("instruction")
                )
            } catch {
                return .text(error.localizedDescription, isError: true)
            }
        } else if op == "stop" {
            await lumine.stopSession(reason: args.string("reason") ?? "Stopped via MCP")
        }
        return .json(.object(lumine.statusSnapshot()))
    }

    private func handleCLITool(_ args: [String: MCPJSONValue]) async -> MCPToolCallResult {
        let manager = dependencies?.containerRuntime.manager ?? MCContainerManager()
        let outcome = await MCPCLICommandExecutor.executeDetailed(
            arguments: args,
            manager: manager,
            redactSensitiveLogs: !preferences.allowSensitiveHeaders
        )
        if outcome.shouldReloadRuntime {
            dependencies?.containerRuntime.reloadStoreSnapshots(reconcile: false)
        }
        return outcome.result
    }

    func runExtensionCommandFromUI(
        bundleID: String,
        commandName: String,
        args: [String: MCPJSONValue] = [:]
    ) async -> MCPToolCallResult {
        guard let app = findApp(bundleID: bundleID) else {
            return .text("App '\(bundleID)' not found.", isError: true)
        }
        guard let pid = resolvedPID(for: app), pid > 0 else {
            return .text("App '\(bundleID)' is not running. Launch it first to test this command.", isError: true)
        }
        guard let manifest = extensionStore.manifest(for: bundleID),
              let cmd = manifest.commands.first(where: { $0.name == commandName }) else {
            return .text("Command '\(commandName)' not found for '\(bundleID)'.", isError: true)
        }
        return await extensionRunner.run(command: cmd, app: app, pid: pid, args: args, confirmed: true)
    }

    // MARK: - 1. macover_apps

    private func handleAppsTool(_ args: [String: MCPJSONValue]) async -> MCPToolCallResult {
        guard let op = args.string("op") else {
            return .text("Missing required 'op'", isError: true)
        }
        if op == "inspect_ipa" {
            guard let path = args.string("path") else {
                return .text("Missing 'path' for inspect_ipa", isError: true)
            }
            return await MCPCLIRunner.inspectBinaryOrIPAAsync(atPath: path)
        }
        guard let deps = dependencies else {
            return .text("Host dependencies unavailable", isError: true)
        }
        let apps = deps.appsVM.apps
        let runtime = deps.containerRuntime
        if op == "list" {
            runtime.reloadStoreSnapshots(reconcile: false)
            let containersByID = Dictionary(uniqueKeysWithValues: runtime.containers.map { ($0.id, $0) })
            var lines = [
                "# hostRunning=true apps=\(apps.count) "
                    + "containers=\(runtime.containers.count) runningContainers=\(runtime.runningContainerCount)"
            ]
            lines.append("# bundleID\tname\tversion\truntime\tcontainerID\tstate\tpid\tcustomCommands\tmitmPort")
            for app in apps.sorted(by: { $0.info.bundleIdentifier < $1.info.bundleIdentifier }) {
                let bid = app.info.bundleIdentifier
                let runningApp = resolvedRunningApp(for: app)
                let pid = runningApp?.processIdentifier ?? 0
                let state = pid > 0 ? (runningApp?.isActive == true ? "active" : "running") : "idle"
                let extCount = extensionStore.manifest(for: bid)?.commands.count ?? 0
                let mitmPort = deps.mitmCoordinator.activePorts[bid] ?? 0
                let row = [
                    bid, app.name, app.info.bundleVersion, "native", "-", state,
                    String(pid), String(extCount), String(mitmPort)
                ].joined(separator: "\t")
                lines.append(row)
            }
            for cApp in runtime.installedApps.sorted(by: {
                ($0.bundleIdentifier, $0.containerID) < ($1.bundleIdentifier, $1.containerID)
            }) {
                let ctr = containersByID[cApp.containerID]
                let state = ctr?.state.rawValue ?? "unknown"
                let row = [
                    cApp.bundleIdentifier,
                    cApp.name,
                    cApp.version ?? "-",
                    "container",
                    cApp.containerID,
                    state,
                    "0",
                    "0",
                    "0"
                ].joined(separator: "\t")
                lines.append(row)
            }
            return .text(lines.joined(separator: "\n"))
        }

        guard let rawBundleID = args.string("bundleID"),
              let target = await resolveAppTarget(bundleID: rawBundleID, containerID: args.string("containerID")) else {
            return .text("App not found for bundleID: \(args.string("bundleID") ?? "")", isError: true)
        }
        let app: PlayApp
        switch target {
        case .container(let ctx):
            return await handleContainerAppsOp(op: op, target: ctx)
        case .native(let nativeApp):
            app = nativeApp
        }
        let bundleID = app.info.bundleIdentifier

        switch op {
        case "launch", "restart":
            if op == "launch", app.isRunning {
                let pid = resolvedRunningApp(for: app)?.processIdentifier ?? 0
                return .json(.object([
                    "bundleID": .string(bundleID),
                    "status": .string("already_running"),
                    "pid": .int(Int(pid)),
                    "mitmPort": .int(Int(deps.mitmCoordinator.activePorts[bundleID] ?? 0))
                ]))
            }
            let safeMode = args.bool("safeMode") ?? false
            let useBridge = args.bool("bridge") ?? (!safeMode)
            let debugTrace = args.bool("debugTrace") ?? false
            if args.bool("enableMITM") == true && app.settings.settings.networkProxyMode != "builtInMITM" {
                app.settings.update { $0.networkProxyMode = "builtInMITM" }
                _ = app.settings.flush()
            }
            if op == "restart" {
                await app.restart(
                    safeModeOneShot: safeMode,
                    automationOneShot: useBridge,
                    captureDebugLog: debugTrace
                )
            } else {
                await app.launch(
                    safeModeOneShot: safeMode,
                    automationOneShot: useBridge,
                    captureDebugLog: debugTrace
                )
            }
            if useBridge && !safeMode {
                let deadline = Date().addingTimeInterval(5.0)
                while !Task.isCancelled && bridgeHub.sessionInfo(for: bundleID) == nil && Date() < deadline {
                    do {
                        try await Task.sleep(nanoseconds: 100_000_000)
                    } catch {
                        break
                    }
                }
            }
            syncBridgeState()
            let pid = resolvedRunningApp(for: app)?.processIdentifier ?? 0
            return .json(.object([
                "bundleID": .string(bundleID),
                "pid": .int(Int(pid)),
                "running": .bool(pid > 0),
                "mitmPort": .int(Int(deps.mitmCoordinator.activePorts[bundleID] ?? 0))
            ]))

        case "stop":
            await app.terminate()
            handleAppTerminated(bundleID: bundleID)
            return .json(.object(["bundleID": .string(bundleID), "stopped": .bool(true)]))

        case "focus":
            let focused = app.activateRunningApplication()
            return .json(.object(["bundleID": .string(bundleID), "focused": .bool(focused)]))

        default:
            return .text("Unsupported op '\(op)'", isError: true)
        }
    }

    // MARK: - 2. macover_settings

    private func handleSettingsTool(_ args: [String: MCPJSONValue]) async -> MCPToolCallResult {
        if let containerErr = nativeOnlyContainerErrorIfApplicable(args, tool: "macover_settings") {
            return containerErr
        }
        guard let op = args.string("op"),
              let bundleID = args.string("bundleID"),
              let app = findApp(bundleID: bundleID) else {
            return .text("Missing or unknown bundleID", isError: true)
        }
        let defaults = AppSettingsData()
        guard let defaultDict = encodeJSONValue(defaults)?.objectValue else {
            return .text("Failed to encode default settings", isError: true)
        }

        if op == "get" {
            guard var dict = encodeJSONValue(app.settings.settings)?.objectValue else {
                return .text("Failed to encode app settings", isError: true)
            }
            if let keys = args.stringArray("keys"), !keys.isEmpty {
                let allow = Set(keys)
                dict = dict.filter { allow.contains($0.key) }
            } else if args.bool("nonDefaultOnly") == true {
                dict = dict.filter { key, value in defaultDict[key] != value }
            }
            return .json(.object(["bundleID": .string(bundleID), "settings": .object(dict)]))
        }

        if op == "patch" {
            guard let patch = args["patch"]?.objectValue else {
                return .text("Missing 'patch' object", isError: true)
            }
            if let policyViolation = MCPSettingsPatchPolicy.validate(
                patch: patch,
                knownKeys: Set(defaultDict.keys),
                schemaDefaults: defaultDict
            ) {
                return .text(policyViolation, isError: true)
            }
            guard var merged = encodeJSONValue(app.settings.settings)?.objectValue else {
                return .text("Failed to encode current settings", isError: true)
            }
            for (key, value) in patch {
                merged[key] = value
            }
            do {
                let data = try JSONEncoder().encode(MCPJSONValue.object(merged))
                var updated = try JSONDecoder().decode(AppSettingsData.self, from: data)
                updated.bundleIdentifier = app.info.bundleIdentifier
                normalizePatchedDisplaySettings(&updated, patch: patch)
                app.settings.update { current in
                    current = updated
                    current.bundleIdentifier = app.info.bundleIdentifier
                }
                _ = app.settings.flush()
                let effective = app.settings.settings
                if let mitm = dependencies?.mitmCoordinator {
                    await mitm.updateLiveConfiguration(for: bundleID, settings: effective)
                }
                let restartFields = app.restartRequiredChanges.map(\.rawValue)
                return .json(.object([
                    "bundleID": .string(bundleID),
                    "updated": .bool(true),
                    "restartRequiredChanges": .array(restartFields.map { .string($0) })
                ]))
            } catch {
                return .text("Invalid settings patch: \(error.localizedDescription)", isError: true)
            }
        }

        return .text("Unsupported op '\(op)'", isError: true)
    }

    // MARK: - 3. macover_ui_snapshot

    private func handleUISnapshotTool(_ args: [String: MCPJSONValue]) async -> MCPToolCallResult {
        let bundleID: String
        let pid: pid_t
        switch await resolveRunningTarget(args) {
        case .failure(let err):
            return err
        case .container(let ctx):
            return await handleContainerUISnapshotTool(args: args, target: ctx)
        case .native(_, let resolvedBundleID, let resolvedPID):
            bundleID = resolvedBundleID
            pid = resolvedPID
        }
        let sourceArg = args.string("source")
        return await executeUISnapshot(args: args, bundleID: bundleID, revisionKey: bundleID) {
            try await self.captureRawTree(bundleID: bundleID, pid: pid, sourceArg: sourceArg)
        }
    }

    private func executeUISnapshot(
        args: [String: MCPJSONValue],
        bundleID: String,
        revisionKey: String,
        capture: () async throws -> RawUITreeSnapshot
    ) async -> MCPToolCallResult {
        var scopeRawID: String?
        var scopeSemanticKey: String?
        if let scopeRef = args.string("scopeRef") {
            guard let scopeNode = revisionStore.scopeNode(forRef: scopeRef, bundleID: revisionKey) else {
                return .text("STALE_REF \(scopeRef): unknown scopeRef for \(bundleID)", isError: true)
            }
            scopeRawID = scopeNode.rawID
            scopeSemanticKey = scopeNode.semanticKey
        }

        let boundsMode = UITreeBoundsMode(rawValue: args.string("bounds") ?? "none") ?? .none
        let query = UISnapshotQuery(
            interactiveOnly: args.bool("interactiveOnly") ?? true,
            viewportOnly: args.bool("viewportOnly") ?? true,
            query: args.string("query"),
            roles: args.stringArray("roles") ?? [],
            scopeRef: scopeRawID,
            scopeSemanticKey: scopeSemanticKey,
            maxNodes: args.int("maxNodes") ?? 80,
            maxDepth: args.int("maxDepth") ?? 8,
            bounds: boundsMode
        )

        do {
            let raw = try await capture()
            let recorded = revisionStore.record(rawSnapshot: raw, query: query)
            if recorded.current.scopeNotFound {
                let refLabel = args.string("scopeRef") ?? ""
                return .text(
                    "STALE_REF \(refLabel): scoped element is no longer present in live UI tree",
                    isError: true
                )
            }
            if args.bool("diff") == true {
                let baseSnap = args.int("sinceRev").flatMap {
                    revisionStore.snapshot(for: revisionKey, revision: $0)
                } ?? recorded.previous
                if let baseSnap {
                    return .text(UITreeRevisionStore.formatDiff(from: baseSnap, to: recorded.current))
                }
            }
            return .text(recorded.current.text)
        } catch {
            return .text(error.localizedDescription, isError: true)
        }
    }

    // MARK: - 4. macover_act

    private func normalizeActionName(_ rawAction: String) -> String {
        switch rawAction {
        case "press": return "tap"
        case "set_value": return "input"
        default: return rawAction
        }
    }

    private func resolveRefNode(
        bundleID: String,
        ref: String,
        expectedRevision: Int?
    ) throws -> CompactedUINode {
        switch revisionStore.resolveRef(bundleID: bundleID, ref: ref, expectedRevision: expectedRevision) {
        case .found(let node):
            return node
        case .stale(let message, let candidates):
            let hint = candidates.map(\.lineText).joined(separator: "\n")
            throw AXBridgeError.actionFailed(hint.isEmpty ? message : "\(message)\nCandidates:\n\(hint)")
        }
    }

    private func executeActSteps(
        args: [String: MCPJSONValue],
        runStep: (Int, [String: MCPJSONValue], Int?) async throws -> String,
        observeTree: () async throws -> RawUITreeSnapshot
    ) async -> MCPToolCallResult {
        let stepObjects: [[String: MCPJSONValue]]
        if let steps = args["steps"]?.arrayValue, !steps.isEmpty {
            stepObjects = steps.compactMap(\.objectValue)
        } else {
            stepObjects = [args]
        }

        let topLevelRev = args.int("rev")
        var stepLogs: [String] = []
        for (idx, step) in stepObjects.enumerated() {
            do {
                stepLogs.append(try await runStep(idx, step, topLevelRev))
            } catch {
                return .text(error.localizedDescription, isError: true)
            }
        }

        let settleMs = max(0, min(5_000, args.int("settleMs") ?? 250))
        if settleMs > 0 {
            try? await Task.sleep(nanoseconds: UInt64(settleMs) * 1_000_000)
        }

        let observe = args.string("observe") ?? "diff"
        var summary = stepLogs.joined(separator: "; ")
        if observe != "none", let raw = try? await observeTree() {
            let recorded = revisionStore.record(rawSnapshot: raw, query: UISnapshotQuery())
            if observe == "diff", let prev = recorded.previous {
                summary += "\n" + UITreeRevisionStore.formatDiff(from: prev, to: recorded.current)
            } else {
                summary += "\n" + recorded.current.text
            }
        }
        return .text(summary)
    }

    private func handleActTool(_ args: [String: MCPJSONValue]) async -> MCPToolCallResult {
        let app: PlayApp
        let bundleID: String
        let pid: pid_t
        switch await resolveRunningTarget(args) {
        case .failure(let err):
            return err
        case .container(let ctx):
            return await handleContainerActTool(args: args, target: ctx)
        case .native(let resolvedApp, let resolvedBundleID, let resolvedPID):
            app = resolvedApp
            bundleID = resolvedBundleID
            pid = resolvedPID
        }
        let sourceArg = args.string("source")
        return await executeActSteps(
            args: args,
            runStep: { idx, step, topLevelRev in
                guard let action = step.string("action") else {
                    throw AXBridgeError.actionFailed("Missing 'action' in step \(idx)")
                }
                return try await self.executeSingleAction(
                    app: app,
                    pid: pid,
                    action: action,
                    step: step,
                    defaultRevision: topLevelRev
                )
            },
            observeTree: {
                try await self.captureRawTree(bundleID: bundleID, pid: pid, sourceArg: sourceArg)
            }
        )
    }

    private enum KeyClipboardTarget {
        case native(PlayApp, pid_t)
        case container(any MCVPhoneDaemonControlling)
    }

    private func handleKeyOrClipboardAction(
        _ action: String,
        step: [String: MCPJSONValue],
        target: KeyClipboardTarget
    ) async throws -> String? {
        if action == "key" || action == "shortcut" {
            guard let keyName = step.string("key"), !keyName.isEmpty else {
                throw AXBridgeError.actionFailed("Missing 'key' parameter")
            }
            let modifiers = step.stringArray("modifiers") ?? []
            switch target {
            case .native(let app, let pid):
                if !preferences.allowSensitiveHeaders && Self.isHostPasteShortcut(key: keyName, modifiers: modifiers) {
                    throw AXBridgeError.actionFailed(
                        "Pasting host clipboard requires enabling 'Allow Sensitive Headers' in Settings -> MCP."
                    )
                }
                try await sendKeyToApp(app: app, pid: pid, key: keyName, modifiers: modifiers)
            case .container(let daemon):
                let cmd = ContainerUITreeNormalizer.buildKeyCommand(key: keyName, modifiers: modifiers)
                _ = try await daemon.rpc(method: cmd.method, params: cmd.params)
            }
            let prefix = modifiers.isEmpty ? "" : modifiers.joined(separator: "+") + "+"
            return "key:\(prefix)\(keyName)"
        }
        guard action == "clipboard" else { return nil }
        let clipOp = step.string("clipboardOp") ?? (step.string("text") != nil ? "set" : "get")
        if clipOp == "set" {
            let text = step.string("text") ?? ""
            switch target {
            case .native:
                NSPasteboard.general.clearContents()
                let transientItem = NSPasteboardItem()
                transientItem.setString(text, forType: .string)
                let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
                transientItem.setData(Data(), forType: transientType)
                NSPasteboard.general.writeObjects([transientItem])
            case .container(let daemon):
                _ = try await daemon.clipboardSet(text: text)
            }
            return "clipboard:set(\(text.count) chars)"
        }
        let scopeLabel: String
        switch target {
        case .native:
            scopeLabel = "host"
        case .container:
            scopeLabel = "container"
        }
        guard preferences.allowSensitiveHeaders else {
            throw AXBridgeError.actionFailed(
                "Reading \(scopeLabel) clipboard requires enabling 'Allow Sensitive Headers' in Settings -> MCP."
            )
        }
        let content: String
        switch target {
        case .native:
            content = NSPasteboard.general.string(forType: .string) ?? ""
        case .container(let daemon):
            let rawClip = try await daemon.clipboardGet()
            content = rawClip.objectValue?.string("text") ?? rawClip.stringValue ?? ""
        }
        return "clipboard:\(String(content.prefix(4_096)))"
    }

    private struct AXFallbackActionRequest {
        let app: PlayApp
        let pid: pid_t
        let action: String
        let node: CompactedUINode?
        let point: LogicalPoint
        let step: [String: MCPJSONValue]
    }

    private func performAXActionWithFallback(_ request: AXFallbackActionRequest) async throws -> String {
        let bundleID = request.app.info.bundleIdentifier
        if let node = request.node, node.source == .ax {
            try await axEngine.performAction(
                bundleID: bundleID,
                nodeID: node.rawID,
                action: request.action,
                text: request.step.string("text"),
                clear: request.step.bool("clear") ?? true
            )
            return "\(request.action)[\(node.ref)]"
        }
        try await axEngine.performActionAtPoint(
            pid: request.pid,
            logicalPoint: request.point,
            action: request.action
        )
        if let node = request.node {
            return "\(request.action)[\(node.ref)]"
        }
        let px = Int(request.point.x.rounded())
        let py = Int(request.point.y.rounded())
        return "\(request.action)@(\(px),\(py))"
    }

    private func executeSingleAction(
        app: PlayApp,
        pid: pid_t,
        action rawAction: String,
        step: [String: MCPJSONValue],
        defaultRevision: Int?
    ) async throws -> String {
        let bundleID = app.info.bundleIdentifier
        let action = normalizeActionName(rawAction)
        let axActions: Set<String> = ["scroll_to", "menu", "increment", "decrement"]

        if let handled = try await handleKeyOrClipboardAction(action, step: step, target: .native(app, pid)) {
            return handled
        }

        // Abstract semantic/visual target support
        var resolvedTargetStartPoint: LogicalPoint?
        if let rawTarget = step["target"],
           let targetObj = decodeJSONValue(MCPExtensionTarget.self, from: rawTarget) {
            let resolved = try await extensionRunner.resolveTarget(targetObj, app: app, pid: pid)
            if action == "input" {
                try await performResolvedInput(
                    app: app,
                    pid: pid,
                    resolved: resolved,
                    text: step.string("text") ?? "",
                    clear: step.bool("clear") ?? true
                )
                return "input:\(resolved.label ?? "target")"
            }
            if axActions.contains(action) {
                _ = try await performAXActionWithFallback(
                    AXFallbackActionRequest(
                        app: app,
                        pid: pid,
                        action: action,
                        node: resolved.node,
                        point: resolved.point,
                        step: step
                    )
                )
                return "\(action):\(resolved.label ?? "target")"
            }
            if action == "tap" || action == "long_press" {
                try await performResolvedTouchOrSemantic(
                    app: app,
                    pid: pid,
                    action: action,
                    resolved: resolved,
                    durationMs: step.int("durationMs")
                )
                return "\(action):\(resolved.label ?? "target")"
            }
            resolvedTargetStartPoint = resolved.point
        }

        var targetNode: CompactedUINode?
        if let ref = step.string("ref") {
            let expectedRev = step.int("rev") ?? defaultRevision
            targetNode = try resolveRefNode(bundleID: bundleID, ref: ref, expectedRevision: expectedRev)
        }

        let viewport = currentLogicalViewport(for: app)
        if let targetNode {
            let centerPoint = try CoordinateMapper.centerPoint(of: targetNode.frame, viewport: viewport)
            let resolved = MCPExtensionRunner.ResolvedTarget(
                point: centerPoint,
                node: targetNode,
                label: targetNode.label,
                frame: targetNode.frame
            )
            if action == "input" {
                try await performResolvedInput(
                    app: app,
                    pid: pid,
                    resolved: resolved,
                    text: step.string("text") ?? "",
                    clear: step.bool("clear") ?? true
                )
                return "input[\(targetNode.ref)]"
            }
            if action == "tap" || action == "long_press" {
                try await performResolvedTouchOrSemantic(
                    app: app,
                    pid: pid,
                    action: action,
                    resolved: resolved,
                    durationMs: step.int("durationMs")
                )
                return "\(action)[\(targetNode.ref)]"
            }
            if axActions.contains(action) {
                return try await performAXActionWithFallback(
                    AXFallbackActionRequest(
                        app: app,
                        pid: pid,
                        action: action,
                        node: targetNode,
                        point: centerPoint,
                        step: step
                    )
                )
            }
        }

        let startPoint: LogicalPoint
        if let resolvedTargetStartPoint {
            startPoint = resolvedTargetStartPoint
        } else if let targetNode {
            startPoint = try CoordinateMapper.centerPoint(of: targetNode.frame, viewport: viewport)
        } else {
            startPoint = try CoordinateMapper.resolvePoint(
                x: step.double("x"),
                y: step.double("y"),
                nx: step.double("nx"),
                ny: step.double("ny"),
                viewport: viewport
            )
        }

        if axActions.contains(action) {
            return try await performAXActionWithFallback(
                AXFallbackActionRequest(
                    app: app,
                    pid: pid,
                    action: action,
                    node: nil,
                    point: startPoint,
                    step: step
                )
            )
        }

        var endPoint: LogicalPoint?
        if action == "swipe" || action == "drag" {
            endPoint = try CoordinateMapper.resolvePoint(
                x: step.double("toX"),
                y: step.double("toY"),
                nx: step.double("toNx"),
                ny: step.double("toNy"),
                viewport: viewport
            )
        }

        try await performBridgeTouchGesture(
            bundleID: bundleID,
            pid: pid,
            gesture: action,
            start: startPoint,
            end: endPoint,
            durationMs: step.int("durationMs"),
            scale: step.double("scale")
        )
        return "\(action)@(\(Int(startPoint.x.rounded())),\(Int(startPoint.y.rounded())))"
    }

    // MARK: - 5. macover_wait

    private struct WaitStabilityState {
        var lastStableText: String?
        var stableSince: Date?
    }

    private struct WaitConditionSpec {
        let condition: String
        let needle: String
        let refTargetKey: String?
        let stableMs: Int
    }

    private func evaluatePolledWaitCondition(
        _ spec: WaitConditionSpec,
        polled: CompactedUISnapshot,
        stability: inout WaitStabilityState
    ) -> Bool {
        let bodyText = polled.text
        switch spec.condition {
        case "textAppears":
            return !spec.needle.isEmpty && bodyText.localizedCaseInsensitiveContains(spec.needle)
        case "textDisappears":
            return !spec.needle.isEmpty && !bodyText.localizedCaseInsensitiveContains(spec.needle)
        case "refExists":
            if let refTargetKey = spec.refTargetKey {
                return polled.nodes.contains(where: { $0.semanticKey == refTargetKey })
            }
            return !spec.needle.isEmpty && polled.nodes.contains(where: {
                $0.ref == spec.needle || $0.identifier == spec.needle
            })
        case "uiStable":
            let now = Date()
            if stability.lastStableText == bodyText {
                return stability.stableSince.map {
                    now.timeIntervalSince($0) * 1000.0 >= Double(spec.stableMs)
                } ?? false
            }
            stability.lastStableText = bodyText
            stability.stableSince = now
            return false
        default:
            return false
        }
    }

    private func finishSatisfiedWait(
        condition: String,
        observe: String,
        raw: RawUITreeSnapshot,
        fallbackBridgeRaw: RawUITreeSnapshot? = nil
    ) -> MCPToolCallResult {
        if observe == "none" {
            if let fallbackBridgeRaw {
                _ = revisionStore.record(rawSnapshot: fallbackBridgeRaw, query: UISnapshotQuery())
            }
            return .text("wait satisfied: \(condition)")
        }
        let recorded = revisionStore.record(rawSnapshot: raw, query: UISnapshotQuery())
        if observe == "snapshot" {
            return .text(recorded.current.text)
        }
        if observe == "diff", let prev = recorded.previous {
            return .text(UITreeRevisionStore.formatDiff(from: prev, to: recorded.current))
        }
        return .text("wait satisfied: \(condition)")
    }

    private func evaluateRawTreeWait(
        raw: RawUITreeSnapshot,
        spec: WaitConditionSpec,
        observe: String,
        stability: inout WaitStabilityState,
        fallbackBridgeRaw: RawUITreeSnapshot? = nil
    ) -> MCPToolCallResult? {
        // Compact transiently for polling without overwriting AX elementCache (H-15 / #29).
        let polled = AXTreeCompactor.compact(
            snapshot: raw,
            query: UISnapshotQuery(interactiveOnly: false),
            revision: 0
        )
        guard evaluatePolledWaitCondition(spec, polled: polled, stability: &stability) else {
            return nil
        }
        return finishSatisfiedWait(
            condition: spec.condition,
            observe: observe,
            raw: raw,
            fallbackBridgeRaw: fallbackBridgeRaw
        )
    }

    private func runWaitLoop(
        args: [String: MCPJSONValue],
        condition: String,
        revisionKey: String,
        onTimeout: () -> Void = {},
        pollStep: (
            _ spec: WaitConditionSpec,
            _ observe: String,
            _ stability: inout WaitStabilityState
        ) async -> MCPToolCallResult?
    ) async -> MCPToolCallResult {
        let timeoutMs = max(100, min(60_000, args.int("timeoutMs") ?? 5_000))
        let pollMs = max(100, min(2_000, args.int("pollMs") ?? 250))
        let stableMs = max(200, min(10_000, args.int("stableMs") ?? 500))
        let observe = args.string("observe") ?? "diff"
        let needle = args.string("value") ?? ""
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        let refTargetKey = condition == "refExists"
            ? revisionStore.semanticKey(forScopeRef: needle, bundleID: revisionKey)
            : nil
        let spec = WaitConditionSpec(
            condition: condition,
            needle: needle,
            refTargetKey: refTargetKey,
            stableMs: stableMs
        )
        var stability = WaitStabilityState()

        while true {
            if Task.isCancelled {
                return .text("Wait cancelled for \(condition)", isError: true)
            }
            if let satisfied = await pollStep(spec, observe, &stability) {
                return satisfied
            }
            let remainingMs = Int((deadline.timeIntervalSinceNow * 1000.0).rounded(.down))
            if remainingMs <= 0 {
                onTimeout()
                return .text("Timed out after \(timeoutMs)ms waiting for \(condition)", isError: true)
            }
            let boundedSleepMs = max(1, min(pollMs, remainingMs))
            try? await Task.sleep(nanoseconds: UInt64(boundedSleepMs) * 1_000_000)
        }
    }

    private func handleWaitTool(_ args: [String: MCPJSONValue]) async -> MCPToolCallResult {
        guard let rawBundleID = args.string("bundleID"),
              let condition = args.string("condition"),
              let target = await resolveAppTarget(bundleID: rawBundleID, containerID: args.string("containerID")) else {
            return .text("Missing or unknown bundleID/condition", isError: true)
        }
        let app: PlayApp
        switch target {
        case .container(let ctx):
            return await handleContainerWaitTool(args: args, condition: condition, target: ctx)
        case .native(let nativeApp):
            app = nativeApp
        }
        let bundleID = app.info.bundleIdentifier
        let netFilter = NetworkEntryFilter(args: args, needle: args.string("value") ?? "")
        var lastBridgeRaw: RawUITreeSnapshot?
        return await runWaitLoop(
            args: args,
            condition: condition,
            revisionKey: bundleID,
            onTimeout: {
                if let bridgeRaw = lastBridgeRaw {
                    _ = self.revisionStore.record(rawSnapshot: bridgeRaw, query: UISnapshotQuery())
                }
            },
            pollStep: { spec, observe, stability in
                if condition == "networkMatch" {
                    let allowSecrets = self.preferences.allowSensitiveHeaders
                    let entries = self.dependencies?.mitmCoordinator.entries(for: bundleID) ?? []
                    if entries.contains(where: {
                        self.matchesNetworkEntry($0, filter: netFilter, allowSecrets: allowSecrets)
                    }) {
                        return .text("wait satisfied: networkMatch")
                    }
                    return nil
                }
                if condition == "appReady" {
                    if let pid = self.resolvedPID(for: app), pid > 0,
                       self.refreshAXTrustStatus() || self.bridgeHub.sessionInfo(for: bundleID) != nil {
                        return .text("wait satisfied: appReady pid=\(pid)")
                    }
                    return nil
                }
                guard let pid = self.resolvedPID(for: app), pid > 0,
                      let raw = try? await self.captureRawTree(
                          bundleID: bundleID,
                          pid: pid,
                          sourceArg: nil,
                          transient: true
                      ) else {
                    return nil
                }
                if raw.source == .bridge || raw.source == .hybrid {
                    lastBridgeRaw = raw
                }
                return self.evaluateRawTreeWait(
                    raw: raw,
                    spec: spec,
                    observe: observe,
                    stability: &stability,
                    fallbackBridgeRaw: lastBridgeRaw
                )
            }
        )
    }

    // MARK: - 6. macover_screenshot

    private enum ParseOutcome<Value> {
        case success(Value)
        case failure(String)
    }

    private struct ParsedScreenshotRequest {
        let format: String
        let maxDim: Int
        let quality: Double
        let overlayNodes: [CompactedUINode]
        let drawGrid: Bool
        let clipRect: UITreeRect?
    }

    private func parseScreenshotRequest(
        args: [String: MCPJSONValue],
        revisionKey: String,
        clampQualityAndValidateFormat: Bool,
        viewportProvider: () -> LogicalViewport
    ) -> ParseOutcome<ParsedScreenshotRequest> {
        let latestSnap = revisionStore.latestSnapshot(for: revisionKey)
        let format = (args.string("format") ?? "jpeg").lowercased()
        if clampQualityAndValidateFormat, format != "jpeg" && format != "png" {
            return .failure("Invalid screenshot format '\(format)'; expected 'jpeg' or 'png'.")
        }
        let maxDim = max(128, min(2048, args.int("maxDim") ?? 768))
        let rawQuality = args.double("quality") ?? 0.65
        let quality = clampQualityAndValidateFormat ? min(1.0, max(0.1, rawQuality)) : rawQuality
        let overlayNodes = (args.bool("overlayRefs") == true) ? (latestSnap?.nodes ?? []) : []
        let drawGrid = args.bool("grid") ?? false

        var requestedClip: UITreeRect?
        if let clipRef = args.string("clipRef") {
            switch revisionStore.resolveRef(
                bundleID: revisionKey,
                ref: clipRef,
                expectedRevision: args.int("rev")
            ) {
            case .found(let node):
                requestedClip = node.frame
            case .stale(let message, _):
                return .failure("\(message) for clipRef")
            }
        } else if let rawClipNorm = args["clipNorm"] {
            guard let clipNorm = rawClipNorm.objectValue,
                  let nx = clipNorm.double("x"),
                  let ny = clipNorm.double("y"),
                  let nw = clipNorm.double("w"),
                  let nh = clipNorm.double("h") else {
                return .failure("Invalid clipNorm: expected object with numeric x, y, w, h in 0...1")
            }
            do {
                requestedClip = try CoordinateMapper.normalizedRectToLogical(
                    nx: nx, ny: ny, nw: nw, nh: nh,
                    viewport: viewportProvider()
                )
            } catch {
                return .failure(error.localizedDescription)
            }
        }

        return .success(ParsedScreenshotRequest(
            format: format,
            maxDim: maxDim,
            quality: quality,
            overlayNodes: overlayNodes,
            drawGrid: drawGrid,
            clipRect: requestedClip
        ))
    }

    private func screenshotResult(meta: String, base64Data: String, mimeType: String) -> MCPToolCallResult {
        MCPToolCallResult(content: [.text(meta), .image(data: base64Data, mimeType: mimeType)])
    }

    private func handleScreenshotTool(_ args: [String: MCPJSONValue]) async -> MCPToolCallResult {
        let app: PlayApp
        let bundleID: String
        let pid: pid_t
        switch await resolveRunningTarget(args) {
        case .failure(let err):
            return err
        case .container(let ctx):
            return await handleContainerScreenshotTool(args: args, target: ctx)
        case .native(let resolvedApp, let resolvedBundleID, let resolvedPID):
            app = resolvedApp
            bundleID = resolvedBundleID
            pid = resolvedPID
        }

        let latestSnap = revisionStore.latestSnapshot(for: bundleID)
        let parsedRequest: ParsedScreenshotRequest
        switch parseScreenshotRequest(
            args: args,
            revisionKey: bundleID,
            clampQualityAndValidateFormat: true,
            viewportProvider: { resolvedViewport(for: app, bridgeSession: bridgeHub.sessionInfo(for: bundleID)) }
        ) {
        case .success(let req):
            parsedRequest = req
        case .failure(let message):
            return .text(message, isError: true)
        }

        let requestedSource = args.string("source") ?? "auto"
        let preferWindowCapture = requestedSource == "window"
            || parsedRequest.drawGrid
            || !parsedRequest.overlayNodes.isEmpty
            || latestSnap?.isCanvasOnlyHint == true
            || latestSnap?.source == .ocr
            || latestSnap?.source == .hybrid
        if !preferWindowCapture, bridgeHub.sessionInfo(for: bundleID) != nil {
            var bridgeParams: [String: MCPJSONValue] = [
                "maxDim": .int(parsedRequest.maxDim),
                "format": .string(parsedRequest.format),
                "quality": .double(parsedRequest.quality)
            ]
            if let resolvedClipRect = parsedRequest.clipRect {
                bridgeParams["clipRect"] = .object([
                    "x": .double(resolvedClipRect.x),
                    "y": .double(resolvedClipRect.y),
                    "w": .double(resolvedClipRect.width),
                    "h": .double(resolvedClipRect.height)
                ])
            }
            do {
                let resp = try await bridgeHub.sendRequestAsync(
                    bundleID: bundleID,
                    method: "screenshot",
                    params: bridgeParams
                )
                if let obj = resp.objectValue,
                   let b64 = obj.string("data"),
                   let mime = obj.string("mimeType") {
                    let meta = "screenshot size=\(obj.int("width") ?? 0)x\(obj.int("height") ?? 0)"
                    return screenshotResult(meta: meta, base64Data: b64, mimeType: mime)
                }
                if requestedSource == "bridge" {
                    return .text("Failed to capture view screenshot", isError: true)
                }
            } catch {
                if requestedSource == "bridge" {
                    return .text(error.localizedDescription, isError: true)
                }
            }
        }

        let targetViewport = resolvedViewport(for: app, bridgeSession: bridgeHub.sessionInfo(for: bundleID))
        do {
            let options = ScreenshotCaptureOptions(
                clipRect: parsedRequest.clipRect,
                maxDim: parsedRequest.maxDim,
                format: parsedRequest.format,
                quality: parsedRequest.quality,
                overlayNodes: parsedRequest.overlayNodes,
                drawGrid: parsedRequest.drawGrid,
                targetViewport: CGSize(width: targetViewport.width, height: targetViewport.height)
            )
            let shot = try await axEngine.captureWindowScreenshot(pid: pid, options: options)
            let meta = "screenshot px=\(shot.pixelWidth)x\(shot.pixelHeight)"
            return screenshotResult(meta: meta, base64Data: shot.base64Data, mimeType: shot.mimeType)
        } catch {
            return .text(error.localizedDescription, isError: true)
        }
    }

    // MARK: - 7. macover_network

    private func handleNetworkTool(_ args: [String: MCPJSONValue]) async -> MCPToolCallResult {
        if let containerErr = nativeOnlyContainerErrorIfApplicable(args, tool: "macover_network") {
            return containerErr
        }
        guard let bundleID = args.string("bundleID"),
              let op = args.string("op"),
              let mitm = dependencies?.mitmCoordinator else {
            return .text("Missing bundleID, op, or MITM coordinator", isError: true)
        }

        let allowSecrets = preferences.allowSensitiveHeaders
        switch op {
        case "clear":
            mitm.clearCaptures(for: bundleID)
            return .text("Cleared MITM captures for \(bundleID)")

        case "list":
            let limit = max(1, min(200, args.int("limit") ?? 40))
            let filter = NetworkEntryFilter(args: args, includeListFlags: true)
            let filtered = mitm.entries(for: bundleID).filter {
                matchesNetworkEntry($0, filter: filter, allowSecrets: allowSecrets)
            }
            let recent = filtered.suffix(limit)
            var lines = ["# total=\(filtered.count) shown=\(recent.count)"]
            lines.append("# id\tmethod\tstatus\tdurationMs\tdisp\tmutations\turl")
            for entry in recent {
                let code = entry.statusCode.map(String.init) ?? "-"
                let ms = Int(entry.durationMs.rounded())
                let disp = entry.disposition.rawValue
                let safeURL = HeaderRedactor.redactURL(entry.urlString, allowSensitiveHeaders: allowSecrets)
                let row = [
                    entry.id.uuidString,
                    entry.method,
                    code,
                    String(ms),
                    disp,
                    String(entry.appliedMutations.count),
                    safeURL
                ].joined(separator: "\t")
                lines.append(row)
            }
            return .text(lines.joined(separator: "\n"))

        case "detail", "curl":
            let entry: MITMCaptureEntry
            switch resolveMITMEntry(args: args, mitm: mitm, bundleID: bundleID) {
            case .success(let resolved):
                entry = resolved
            case .failure(let msg):
                return .text(msg, isError: true)
            }
            if op == "curl" {
                let safePath = visiblePathString(entry.path, allowSensitiveHeaders: allowSecrets)
                let cmd = await Self.buildCurlCommandOffMainActor(
                    entry: entry,
                    safePath: safePath,
                    allowSecrets: allowSecrets
                )
                return .text(cmd)
            }
            let detailObj = await Self.buildNetworkDetailPayload(
                entry: entry,
                allowSecrets: allowSecrets,
                maxBodyBytes: args.int("maxBodyBytes") ?? BodyExtractor.defaultMaxBodyBytes,
                jsonPath: args.string("jsonPath"),
                grep: args.string("grep")
            )
            return .json(.object(detailObj))

        case "replay":
            guard let idStr = args.string("id"), let targetID = UUID(uuidString: idStr) else {
                return .text("Missing or invalid 'id' UUID", isError: true)
            }
            let overrides = parseReplayOverrides(args["overrides"]?.objectValue)
            do {
                let replayed = try await mitm.replay(
                    entryID: targetID,
                    for: bundleID,
                    overrides: overrides,
                    allowSensitiveHeaders: allowSecrets,
                    blockLoopbackTargets: true
                )
                let safeURL = HeaderRedactor.redactURL(replayed.urlString, allowSensitiveHeaders: allowSecrets)
                return .json(.object([
                    "id": .string(replayed.id.uuidString),
                    "method": .string(replayed.method),
                    "url": .string(safeURL),
                    "status": replayed.statusCode.map { .int($0) } ?? .null,
                    "disposition": .string(replayed.disposition.rawValue),
                    "durationMs": .double(replayed.durationMs),
                    "isReplayed": .bool(replayed.isReplayed),
                    "error": replayed.errorDescription.map { .string($0) } ?? .null
                ]))
            } catch {
                return .text("Replay failed: \(error.localizedDescription)", isError: true)
            }

        case "export_har":
            do {
                let captureStore = mitm.existingCaptureStore(for: bundleID)
                let fallbackEntries = captureStore == nil ? mitm.entries(for: bundleID) : []
                let harData = try await Self.buildHARDataOffMainActor(
                    captureStore: captureStore,
                    fallbackEntries: fallbackEntries,
                    redactSensitive: !allowSecrets
                )
                let exportRoot = Self.harExportRootDirectory()
                let targetURL: URL
                if let rawPath = args.string("exportPath"), !rawPath.isEmpty {
                    guard let destURL = validateExportPath(rawPath) else {
                        return .text(
                            "Invalid exportPath: must be a non-hidden .har file inside ~/Downloads/MacOver Exports/",
                            isError: true
                        )
                    }
                    targetURL = destURL
                } else if harData.count <= 262_144, let text = String(data: harData, encoding: .utf8) {
                    return .text(text)
                } else {
                    let stamp = "\(bundleID)-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(6)).har"
                    targetURL = exportRoot.appendingPathComponent(stamp)
                }
                try await Self.writeExclusiveHARFile(harData, to: targetURL, rootURL: exportRoot)
                return .json(.object([
                    "bundleID": .string(bundleID),
                    "path": .string(Self.abbreviatePath(targetURL.path)),
                    "bytes": .int(harData.count),
                    "sensitiveRedacted": .bool(!allowSecrets)
                ]))
            } catch {
                return .text("HAR export failed: \(error.localizedDescription)", isError: true)
            }

        case "ws_frames":
            guard let idStr = args.string("id"), let targetID = UUID(uuidString: idStr) else {
                return .text("Missing or invalid 'id' UUID", isError: true)
            }
            let limit = max(1, min(200, args.int("limit") ?? 50))
            let frames = mitm.webSocketFrames(for: bundleID, entryID: targetID)
            let slice = Array(frames.suffix(limit))
            let frameItems = await Self.buildWSFramesPayloadOffMainActor(
                slice: slice,
                allowSecrets: allowSecrets
            )
            return .json(.object([
                "entryID": .string(targetID.uuidString),
                "total": .int(frames.count),
                "shown": .int(slice.count),
                "frames": .array(frameItems)
            ]))

        case "stats":
            guard let snap = mitm.statsSnapshot(for: bundleID) else {
                return .json(.object([
                    "bundleID": .string(bundleID),
                    "active": .bool(false)
                ]))
            }
            let activePort = mitm.activePorts[bundleID]
            let topHosts: [MCPJSONValue] = snap.topHosts.map { stat in
                MCPJSONValue.object(["host": .string(stat.host), "count": .int(stat.count)])
            }
            let statsObj: [String: MCPJSONValue] = [
                "bundleID": .string(bundleID),
                "active": .bool(activePort != nil),
                "port": .int(Int(activePort ?? 0)),
                "activeConnections": .int(snap.counters.activeConnections),
                "totalRequests": .double(Double(snap.counters.totalRequests)),
                "mitmCount": .double(Double(snap.counters.mitmCount)),
                "passthroughCount": .double(Double(snap.counters.passthroughCount)),
                "blockedCount": .double(Double(snap.counters.blockedCount)),
                "mock200Count": .double(Double(snap.counters.mock200Count)),
                "tlsFailureCount": .double(Double(snap.counters.tlsFailureCount)),
                "errorCount": .double(Double(snap.counters.errorCount)),
                "rxBytesTotal": .double(Double(snap.counters.rxBytesTotal)),
                "txBytesTotal": .double(Double(snap.counters.txBytesTotal)),
                "rewrittenCount": .double(Double(snap.rewrittenCount)),
                "customMockCount": .double(Double(snap.customMockCount)),
                "redirectedCount": .double(Double(snap.redirectedCount)),
                "replayedCount": .double(Double(snap.replayedCount)),
                "wsFrameCount": .double(Double(snap.wsFrameCount)),
                "topHosts": .array(topHosts)
            ]
            return .json(.object(statsObj))

        default:
            return .text("Unsupported op '\(op)'", isError: true)
        }
    }

    private func parseReplayOverrides(_ raw: [String: MCPJSONValue]?) -> MITMReplayOverrides {
        guard let raw else { return MITMReplayOverrides() }
        var overrides = MITMReplayOverrides()
        overrides.method = raw.string("method")
        overrides.urlString = raw.string("urlString") ?? raw.string("url")
        if let headersObj = raw["setHeaders"]?.objectValue {
            overrides.setHeaders = headersObj.compactMapValues(\.stringValue)
        }
        overrides.removeHeaders = raw.stringArray("removeHeaders") ?? []
        if let bodyB64 = raw.string("bodyBase64"), let decoded = Data(base64Encoded: bodyB64) {
            overrides.body = decoded
        } else if let bodyText = raw.string("body") {
            overrides.body = Data(bodyText.utf8)
        }
        return overrides
    }

    private nonisolated static func abbreviatePath(_ path: String) -> String {
        (path as NSString).abbreviatingWithTildeInPath
    }

    @concurrent
    private nonisolated static func buildCurlCommandOffMainActor(
        entry: MITMCaptureEntry,
        safePath: String,
        allowSecrets: Bool
    ) async -> String {
        let prepared = makeSafeCurlEntry(entry, safePath: safePath, allowSecrets: allowSecrets)
        return MITMCurlExporter.cURLCommand(for: prepared, redactSensitive: !allowSecrets)
    }

    @concurrent
    private nonisolated static func buildWSFramesPayloadOffMainActor(
        slice: [MITMWebSocketFrame],
        allowSecrets: Bool
    ) async -> [MCPJSONValue] {
        let formatter = ISO8601DateFormatter()
        return slice.map { frame in
            var textPreview = frame.previewText
            if !allowSecrets, let rawText = textPreview, !rawText.isEmpty {
                if let extracted = BodyExtractor.extract(
                    rawData: Data(rawText.utf8),
                    headers: [:],
                    maxBodyBytes: 8_192,
                    redactSensitive: true
                ) {
                    textPreview = extracted.text
                } else {
                    textPreview = HeaderRedactor.redactKeyValueDelimitedString(rawText, separator: "&")
                }
            }
            return .object([
                "id": .string(frame.id.uuidString),
                "timestamp": .string(formatter.string(from: frame.timestamp)),
                "direction": .string(frame.direction.rawValue),
                "opcode": .int(Int(frame.opcode)),
                "isText": .bool(frame.isText),
                "isFin": .bool(frame.isFin),
                "payloadSize": .int(frame.payloadSize),
                "previewText": textPreview.map { .string($0) } ?? .null,
                "payloadHex": .string(allowSecrets ? frame.payloadHex : "")
            ])
        }
    }

    private nonisolated static func makeSafeCurlEntry(
        _ entry: MITMCaptureEntry,
        safePath: String,
        allowSecrets: Bool
    ) -> MITMCaptureEntry {
        guard !allowSecrets else { return entry }
        let safeURL = HeaderRedactor.redactURL(entry.urlString, allowSensitiveHeaders: false)
        var safeHeaders = HeaderRedactor.redact(headers: entry.requestHeaders, allowSensitiveHeaders: false)
        let safeBody: Data?
        if let rawBody = entry.requestBody, !rawBody.isEmpty {
            let extracted = BodyExtractor.extract(
                rawData: rawBody,
                headers: entry.requestHeaders,
                maxBodyBytes: 65_536,
                redactSensitive: true
            )
            safeHeaders = safeHeaders.filter { $0.key.lowercased() != "content-encoding" }
            safeBody = extracted.flatMap { $0.text.data(using: .utf8) }
        } else {
            safeBody = nil
        }
        return MITMCaptureEntry(
            id: entry.id,
            timestamp: entry.timestamp,
            bundleID: entry.bundleID,
            method: entry.method,
            scheme: entry.scheme,
            host: entry.host,
            port: entry.port,
            path: safePath,
            urlString: safeURL,
            requestHeaders: safeHeaders,
            requestBody: safeBody,
            statusCode: entry.statusCode,
            responseHeaders: [:],
            durationMs: entry.durationMs,
            disposition: entry.disposition
        )
    }

    private func resolveMITMEntry(
        args: [String: MCPJSONValue],
        mitm: MITMProxyCoordinator,
        bundleID: String
    ) -> ParseOutcome<MITMCaptureEntry> {
        guard let idStr = args.string("id"),
              let targetID = UUID(uuidString: idStr),
              let entry = mitm.entry(id: targetID, for: bundleID) else {
            return .failure("MITM entry not found for id: \(args.string("id") ?? "")")
        }
        return .success(entry)
    }

    func validateRewriteRules(_ rules: [NetworkRewriteRule]) async -> String? {
        func extractRefreshURL(from headerValue: String) -> String? {
            let parts = headerValue.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { return nil }
            let rest = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
            if rest.lowercased().hasPrefix("url=") {
                return String(rest.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            }
            return nil
        }

        func validateRedirectDestination(
            _ rawDest: String,
            patternURL: URL?,
            kind: String,
            ruleName: String
        ) async -> String? {
            let trimmed = rawDest.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            if trimmed.hasPrefix("/") && !trimmed.hasPrefix("//") {
                return nil
            }
            guard let parsed = URL(string: trimmed),
                  let scheme = parsed.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  let host = parsed.host, !host.isEmpty else {
                return "Rewrite rule '\(ruleName)' has invalid \(kind) destination."
            }
            if patternURL?.scheme?.lowercased() == "https" && scheme == "http" {
                return "Rewrite rule '\(ruleName)' cannot downgrade HTTPS to HTTP in \(kind)."
            }
            if let patternURL {
                let pScheme = patternURL.scheme?.lowercased() ?? scheme
                let pHost = patternURL.host?.lowercased() ?? ""
                let pPort = patternURL.port ?? (pScheme == "https" ? 443 : 80)
                let tPort = parsed.port ?? (scheme == "https" ? 443 : 80)
                let sameOrigin = (pScheme == scheme && pHost == host.lowercased() && pPort == tPort)
                if !preferences.allowSensitiveHeaders && !sameOrigin {
                    return "Rewrite rule '\(ruleName)' cross-origin \(kind) requires enabling "
                        + "'Allow Sensitive Headers' in Settings -> MCP."
                }
            } else if !preferences.allowSensitiveHeaders {
                return "Rewrite rule '\(ruleName)' cross-origin \(kind) requires enabling "
                    + "'Allow Sensitive Headers' in Settings -> MCP."
            }
            if await NetworkReplayClient.isBlockedTargetHostAsync(host) {
                return "Rewrite rule '\(ruleName)' \(kind) target '\(host)' is blocked by SSRF policy."
            }
            return nil
        }

        func validateHeaderMap(
            _ headers: [String: String],
            kind: String,
            ruleName: String,
            patternURL: URL?,
            checkRedirectHeaders: Bool
        ) async -> String? {
            for (name, value) in headers {
                let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard NetworkRewriteEngine.isValidHeaderName(trimmedName) else {
                    return "Rewrite rule '\(ruleName)' contains invalid \(kind) name '\(name)'."
                }
                guard !NetworkRewriteEngine.containsControlNewlineOrNull(value) else {
                    return "Rewrite rule '\(ruleName)' contains illegal CR/LF/NUL characters in \(kind)."
                }
                if checkRedirectHeaders {
                    let lowerName = trimmedName.lowercased()
                    if lowerName == "location" {
                        if let err = await validateRedirectDestination(
                            value,
                            patternURL: patternURL,
                            kind: "\(kind) Location",
                            ruleName: ruleName
                        ) {
                            return err
                        }
                    } else if lowerName == "refresh", let refreshURL = extractRefreshURL(from: value) {
                        if let err = await validateRedirectDestination(
                            refreshURL,
                            patternURL: patternURL,
                            kind: "\(kind) Refresh",
                            ruleName: ruleName
                        ) {
                            return err
                        }
                    }
                }
            }
            return nil
        }

        for rule in rules {
            let trimmedPattern = rule.matcher.urlPattern.trimmingCharacters(in: .whitespacesAndNewlines)
            let patternURL = URL(string: trimmedPattern)
            switch rule.action {
            case let .mapRemote(targetScheme, targetHost, targetPort, targetPathPrefix):
                guard preferences.allowSensitiveHeaders else {
                    return "Rewrite rule '\(rule.name)' with mapRemote requires enabling "
                        + "'Allow Sensitive Headers' in Settings -> MCP."
                }
                guard !trimmedPattern.isEmpty,
                      !trimmedPattern.contains("*"),
                      let pURL = patternURL,
                      let pScheme = pURL.scheme?.lowercased(),
                      pScheme == "http" || pScheme == "https",
                      let pHost = pURL.host, !pHost.isEmpty, !pHost.contains("*") else {
                    return "Rewrite rule '\(rule.name)' with mapRemote requires a concrete origin/host urlPattern."
                }
                if let scheme = targetScheme?.trimmingCharacters(in: .whitespacesAndNewlines), !scheme.isEmpty {
                    guard !NetworkRewriteEngine.containsControlNewlineOrNull(scheme),
                          scheme.lowercased() == "http" || scheme.lowercased() == "https" else {
                        return "Rewrite rule '\(rule.name)' has invalid mapRemote targetScheme '\(scheme)'."
                    }
                }
                let cleanHost = targetHost.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleanHost.isEmpty,
                      !cleanHost.contains("*"),
                      !NetworkRewriteEngine.containsControlNewlineOrNull(cleanHost) else {
                    return "Rewrite rule '\(rule.name)' has invalid mapRemote targetHost."
                }
                if await NetworkReplayClient.isBlockedTargetHostAsync(cleanHost) {
                    return "Rewrite rule '\(rule.name)' mapRemote targetHost '\(cleanHost)' is blocked by SSRF policy."
                }
                if let port = targetPort, port <= 0 || port > 65_535 {
                    return "Rewrite rule '\(rule.name)' has out-of-range mapRemote targetPort \(port)."
                }
                if let prefix = targetPathPrefix, NetworkRewriteEngine.containsControlNewlineOrNull(prefix) {
                    return "Rewrite rule '\(rule.name)' has illegal CR/LF/NUL characters in targetPathPrefix."
                }
            case let .redirect(targetURL, _):
                guard !NetworkRewriteEngine.containsControlNewlineOrNull(targetURL) else {
                    return "Rewrite rule '\(rule.name)' has invalid redirect targetURL."
                }
                if let err = await validateRedirectDestination(
                    targetURL,
                    patternURL: patternURL,
                    kind: "redirect",
                    ruleName: rule.name
                ) {
                    return err
                }
            case let .modifyHeaders(_, set, _):
                if let err = await validateHeaderMap(
                    set,
                    kind: "HTTP header",
                    ruleName: rule.name,
                    patternURL: patternURL,
                    checkRedirectHeaders: true
                ) {
                    return err
                }
            case let .mockResponse(statusCode, headers, _, _, _):
                if let err = await validateHeaderMap(
                    headers,
                    kind: "mock header",
                    ruleName: rule.name,
                    patternURL: patternURL,
                    checkRedirectHeaders: (300..<400).contains(statusCode)
                ) {
                    return err
                }
            case let .replaceBody(_, find, _, isRegex):
                if isRegex && !find.isEmpty {
                    guard NetworkRewriteEngine.isSafeRegexPattern(find),
                          NetworkRewriteEngine.compiledRegex(pattern: find) != nil else {
                        return "Rewrite rule '\(rule.name)' has invalid or unsafe regex pattern."
                    }
                }
            case .delay, .fault, .jsonPatchBody:
                break
            }
        }
        return nil
    }

    private static func harExportRootDirectory() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Downloads", isDirectory: true)
            .appendingPathComponent("MacOver Exports", isDirectory: true)
    }

    private func validateExportPath(_ rawPath: String) -> URL? {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\0") else { return nil }

        let rootURL = Self.harExportRootDirectory()
        let canonicalRoot = rootURL.standardizedFileURL.resolvingSymlinksInPath()
        let rootPrefix = canonicalRoot.path.hasSuffix("/") ? canonicalRoot.path : canonicalRoot.path + "/"

        let candidateURL: URL
        if trimmed.hasPrefix("/") || trimmed.hasPrefix("~") {
            let expanded = (trimmed as NSString).expandingTildeInPath
            candidateURL = URL(fileURLWithPath: expanded)
        } else {
            candidateURL = canonicalRoot.appendingPathComponent(trimmed)
        }

        if trimmed.split(separator: "/").contains("..") || candidateURL.pathComponents.contains("..") {
            return nil
        }

        let standardized = candidateURL.standardizedFileURL
        guard standardized.pathExtension.lowercased() == "har" else {
            return nil
        }
        let fileName = standardized.lastPathComponent
        guard !fileName.isEmpty, !fileName.hasPrefix("."), fileName.count > 4 else {
            return nil
        }

        let parentResolved = standardized.deletingLastPathComponent().resolvingSymlinksInPath()
        let resolved = parentResolved.appendingPathComponent(fileName)
        guard resolved.path.hasPrefix(rootPrefix) else {
            return nil
        }

        let relativePath = String(resolved.path.dropFirst(rootPrefix.count))
        let relComponents = relativePath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !relComponents.isEmpty else { return nil }
        for comp in relComponents where comp.hasPrefix(".") || comp == ".." {
            return nil
        }
        return resolved
    }

    @concurrent
    private nonisolated static func writeExclusiveHARFile(
        _ data: Data,
        to destURL: URL,
        rootURL: URL
    ) async throws {
        try FileManager.default.createDirectory(
            at: rootURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let canonicalRoot = rootURL.standardizedFileURL.resolvingSymlinksInPath()
        let rootPrefix = canonicalRoot.path.hasSuffix("/") ? canonicalRoot.path : canonicalRoot.path + "/"
        guard destURL.path.hasPrefix(rootPrefix) else {
            throw AXBridgeError.actionFailed("Export path escapes dedicated HAR export directory")
        }

        let relComponents = String(destURL.path.dropFirst(rootPrefix.count))
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
        guard let fileName = relComponents.last, !fileName.isEmpty else {
            throw AXBridgeError.actionFailed("Missing HAR export filename")
        }

        var currentFD = Darwin.open(canonicalRoot.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard currentFD >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { Darwin.close(currentFD) }

        for dirName in relComponents.dropLast() {
            if Darwin.mkdirat(currentFD, dirName, 0o700) != 0 && errno != EEXIST {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            let nextFD = Darwin.openat(currentFD, dirName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard nextFD >= 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            Darwin.close(currentFD)
            currentFD = nextFD
        }

        let fileFD = Darwin.openat(
            currentFD,
            fileName,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
            0o600
        )
        guard fileFD >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { Darwin.close(fileFD) }

        do {
            try POSIXFileIO.writeAll(fd: fileFD, data: data)
        } catch let error as POSIXError {
            Darwin.unlinkat(currentFD, fileName, 0)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(error.code.rawValue))
        } catch {
            Darwin.unlinkat(currentFD, fileName, 0)
            throw error
        }
        _ = Darwin.fsync(fileFD)
    }

    // MARK: - 8. macover_network_rules

    private func nativeOnlyContainerErrorIfApplicable(
        _ args: [String: MCPJSONValue],
        tool: String
    ) -> MCPToolCallResult? {
        let parsed = ContainerUITreeNormalizer.parseTargetSpecifier(
            bundleID: args.string("bundleID") ?? "",
            explicitContainerID: args.string("containerID")
        )
        guard let cid = parsed.containerID else { return nil }
        return .text(
            "\(tool) only supports native MacOver apps; container target '@\(cid)' is not supported.",
            isError: true
        )
    }

    private func handleNetworkRulesTool(_ args: [String: MCPJSONValue]) async -> MCPToolCallResult {
        if let containerErr = nativeOnlyContainerErrorIfApplicable(args, tool: "macover_network_rules") {
            return containerErr
        }
        guard let bundleID = args.string("bundleID"),
              let op = args.string("op"),
              let app = findApp(bundleID: bundleID) else {
            return .text("Unknown bundleID or op", isError: true)
        }

        if op == "get" {
            return .json(networkRulesSummaryPayload(bundleID: bundleID, app: app, includeProxyMode: true))
        }

        if op == "test" {
            guard let urlStr = args.string("url"), !urlStr.isEmpty else {
                return .text("Missing 'url' parameter for rule dry-run", isError: true)
            }
            let method = args.string("method") ?? "GET"
            let settings = app.settings.settings
            let dryRun: NetworkRuleDryRunResult
            if let mitm = dependencies?.mitmCoordinator {
                dryRun = mitm.dryRunRules(method: method, urlString: urlStr, settings: settings)
            } else {
                let engine = CanonicalNetworkRuleEngine(rawPatterns: settings.blockedURLPatterns)
                dryRun = engine.dryRun(
                    method: method,
                    urlString: urlStr,
                    enableNetworkRules: settings.enableNetworkRules,
                    networkBlockMock200: settings.networkBlockMock200,
                    mitmAllHosts: settings.mitmAllHosts,
                    mitmHostPatterns: settings.mitmHostPatterns,
                    rewriteRules: settings.networkRewriteRules
                )
            }
            guard let encoded = encodeJSONValue(dryRun) else {
                return .text("Failed to encode dry-run result", isError: true)
            }
            return .json(encoded)
        }

        if op == "rewrites_get" {
            return .json(rewritesPayload(bundleID: bundleID, rules: app.settings.settings.networkRewriteRules))
        }

        if op == "rewrites_add" || op == "rewrites_set" {
            guard let rawRewrites = args["rewrites"],
                  let decodedRules = decodeJSONValue([NetworkRewriteRule].self, from: rawRewrites) else {
                return .text("Invalid or missing 'rewrites' array", isError: true)
            }
            if let ruleError = await validateRewriteRules(decodedRules) {
                return .text(ruleError, isError: true)
            }
            let snapshot = await persistAndSyncNetworkSettings(for: app, bundleID: bundleID) { s in
                if op == "rewrites_set" {
                    s.networkRewriteRules = decodedRules
                } else {
                    for rule in decodedRules {
                        if let existingIdx = s.networkRewriteRules.firstIndex(where: { $0.id == rule.id }) {
                            s.networkRewriteRules[existingIdx] = rule
                        } else {
                            s.networkRewriteRules.append(rule)
                        }
                    }
                }
            }
            return .json(rewritesPayload(bundleID: bundleID, rules: snapshot.networkRewriteRules))
        }

        if op == "rewrites_remove" {
            guard let ruleIDStr = args.string("ruleID"), let ruleID = UUID(uuidString: ruleIDStr) else {
                return .text("Missing or invalid 'ruleID' UUID", isError: true)
            }
            let snapshot = await persistAndSyncNetworkSettings(for: app, bundleID: bundleID) { s in
                s.networkRewriteRules.removeAll { $0.id == ruleID }
            }
            return .json(rewritesPayload(bundleID: bundleID, rules: snapshot.networkRewriteRules))
        }

        guard op == "add" || op == "remove" || op == "set" else {
            return .text("Unsupported op '\(op)'", isError: true)
        }

        let patterns = args.stringArray("patterns") ?? []
        _ = await persistAndSyncNetworkSettings(for: app, bundleID: bundleID) { s in
            if let enable = args.bool("enableNetworkRules") { s.enableNetworkRules = enable }
            if let mock200 = args.bool("networkBlockMock200") { s.networkBlockMock200 = mock200 }
            if let mitmAll = args.bool("mitmAllHosts") { s.mitmAllHosts = mitmAll }
            if let hosts = args.stringArray("mitmHostPatterns") { s.mitmHostPatterns = hosts }
            switch op {
            case "add":
                for p in patterns where !s.blockedURLPatterns.contains(p) {
                    s.blockedURLPatterns.append(p)
                }
            case "remove":
                let removeSet = Set(patterns)
                s.blockedURLPatterns.removeAll { removeSet.contains($0) }
            case "set":
                s.blockedURLPatterns = patterns
            default:
                break
            }
        }
        return .json(networkRulesSummaryPayload(bundleID: bundleID, app: app, includeProxyMode: false))
    }

    private func persistAndSyncNetworkSettings(
        for app: PlayApp,
        bundleID: String,
        mutate: (inout AppSettingsData) -> Void
    ) async -> AppSettingsData {
        app.settings.update(mutate)
        _ = app.settings.flush()
        let snapshot = app.settings.settings
        if let mitm = dependencies?.mitmCoordinator {
            await mitm.updateLiveConfiguration(for: bundleID, settings: snapshot)
        }
        return snapshot
    }

    private func rewritesPayload(bundleID: String, rules: [NetworkRewriteRule]) -> MCPJSONValue {
        .object([
            "bundleID": .string(bundleID),
            "count": .int(rules.count),
            "rewrites": encodeJSONValue(rules) ?? .array([])
        ])
    }

    private func networkRulesSummaryPayload(
        bundleID: String,
        app: PlayApp,
        includeProxyMode: Bool
    ) -> MCPJSONValue {
        let s = app.settings.settings
        var obj: [String: MCPJSONValue] = [
            "bundleID": .string(bundleID),
            "enableNetworkRules": .bool(s.enableNetworkRules),
            "networkBlockMock200": .bool(s.networkBlockMock200),
            "mitmAllHosts": .bool(s.mitmAllHosts),
            "mitmHostPatterns": .array(s.mitmHostPatterns.map { .string($0) }),
            "blockedURLPatterns": .array(s.blockedURLPatterns.map { .string($0) }),
            "rewriteRulesCount": .int(s.networkRewriteRules.count),
            "restartRequiredChanges": .array(app.restartRequiredChanges.map { .string($0.rawValue) })
        ]
        if includeProxyMode {
            obj["networkProxyMode"] = .string(s.networkProxyMode)
        }
        return .object(obj)
    }

    private func encodeJSONValue<T: Encodable>(_ value: T) -> MCPJSONValue? {
        guard let data = try? JSONEncoder().encode(value),
              let val = try? JSONDecoder().decode(MCPJSONValue.self, from: data) else {
            return nil
        }
        return val
    }

    private func decodeJSONValue<T: Decodable>(_ type: T.Type, from jsonValue: MCPJSONValue) -> T? {
        guard let data = try? JSONEncoder().encode(jsonValue) else {
            return nil
        }
        return try? JSONDecoder().decode(type, from: data)
    }

    // MARK: - 9. macover_diagnostics

    private func handleDiagnosticsTool(_ args: [String: MCPJSONValue]) async -> MCPToolCallResult {
        guard let rawBundleID = args.string("bundleID"),
              let target = await resolveAppTarget(bundleID: rawBundleID, containerID: args.string("containerID")) else {
            return .text("Unknown bundleID", isError: true)
        }
        let app: PlayApp
        switch target {
        case .container(let ctx):
            return await handleContainerDiagnosticsTool(args: args, target: ctx)
        case .native(let nativeApp):
            app = nativeApp
        }
        let bundleID = app.info.bundleIdentifier
        let requested = Set(args.stringArray("sections") ?? ["runtime", "safemode"])
        var payload: [String: MCPJSONValue] = ["bundleID": .string(bundleID)]

        if requested.contains("runtime") {
            let pid = resolvedPID(for: app) ?? 0
            payload["runtime"] = .object([
                "pid": .int(Int(pid)),
                "running": .bool(pid > 0),
                "axReady": .bool(refreshAXTrustStatus(prompt: false)),
                "bridgeReady": .bool(bridgeHub.sessionInfo(for: bundleID) != nil),
                "mitmPort": .int(Int(dependencies?.mitmCoordinator.activePorts[bundleID] ?? 0)),
                "restartRequiredChanges": .array(app.restartRequiredChanges.map { .string($0.rawValue) })
            ])
        }

        if requested.contains("macho") {
            let execURL = app.executable
            let ptPath = PlayTools.playToolsPath.path
            let machoInfo: MCPJSONValue = await withCheckedContinuation { continuation in
                diagnosticsQueue.async {
                    let inspection = try? Macho.inspectBinary(atURL: execURL, playToolsPath: ptPath)
                    let plugins = PlayTools.userDylibs(bundleIdentifier: bundleID).map {
                        MCPJSONValue.string($0.lastPathComponent)
                    }
                    continuation.resume(returning: .object([
                        "executable": .string(Self.abbreviatePath(execURL.path)),
                        "hasPlayTools": .bool(inspection?.hasPlayTools ?? false),
                        "isCatalyst": .bool(inspection?.isCatalyst ?? false),
                        "userPlugins": .array(plugins)
                    ]))
                }
            }
            payload["macho"] = machoInfo
        }

        if requested.contains("safemode") {
            let breadcrumb = app.container.containerUrl
                .appendingPathComponent("Data/Library/Caches/app.makedie.PlayTools/.launching_in_progress")
            payload["safemode"] = .object([
                "breadcrumbPresent": .bool(FileManager.default.fileExists(atPath: breadcrumb.path)),
                "breadcrumbPath": .string(Self.abbreviatePath(breadcrumb.path))
            ])
        }

        if requested.contains("logs") {
            let lineBudget = max(10, min(400, args.int("logLines") ?? 80))
            let filteredLogs = MCPDiagnosticsFilter.filterScopedLogLines(
                rawLog: dependencies?.log.logdata ?? "",
                bundleID: bundleID,
                appName: app.name,
                appBundleFilename: app.url.lastPathComponent,
                userFilter: args.string("logFilter"),
                limit: lineBudget
            )
            payload["logs"] = .array(filteredLogs.map { .string($0) })
        }

        if requested.contains("crash") {
            let execName = app.info.executableName
            let reports = await diagnosticsCrashSection(executableName: execName, bundleID: bundleID)
            payload["crash"] = .array(reports)
        }

        if requested.contains("telemetry") {
            payload["telemetry"] = await diagnosticsTelemetrySection(for: bundleID)
        }

        if requested.contains("shield") {
            payload["shield"] = await diagnosticsShieldSection(for: bundleID)
        }

        if requested.contains("storage") {
            payload["storage"] = await diagnosticsStorageSection(for: app, bundleID: bundleID)
        }

        if requested.contains("compat_report") {
            payload["compat_report"] = await diagnosticsCompatReportSection(for: app, bundleID: bundleID)
        }

        return .json(.object(payload))
    }

    private func diagnosticsCompatReportSection(for app: PlayApp, bundleID: String) async -> MCPJSONValue {
        let pid = resolvedPID(for: app) ?? 0
        let breadcrumb = app.container.containerUrl
            .appendingPathComponent("Data/Library/Caches/app.makedie.PlayTools/.launching_in_progress")
        let breadcrumbPresent = FileManager.default.fileExists(atPath: breadcrumb.path)

        let (snap, gpu) = await resolveTelemetrySnapshot(for: bundleID)
        let mitm = dependencies?.mitmCoordinator
        let entries = mitm?.entries(for: bundleID) ?? []
        let statsSnap = mitm?.statsSnapshot(for: bundleID)
        let tlsErrors = entries.filter { $0.disposition == .error }
        let crashes = await diagnosticsCrashSection(executableName: app.info.executableName, bundleID: bundleID)

        var recommendations: [String] = []
        if breadcrumbPresent {
            recommendations.append(
                "Safe mode launch breadcrumb present (.launching_in_progress); "
                    + "test launching with safeMode:true via macover_apps to isolate crash triggers."
            )
        }
        let probeIntensity = snap?.probeIntensity ?? .quiet
        let svcTraps = Int(snap?.tier1?.svcTrapsPerSec ?? 0)
        if probeIntensity != .quiet || svcTraps > 50 {
            recommendations.append(
                "Elevated anti-cheat / integrity probe activity (intensity=\(probeIntensity.rawValue), "
                    + "svcTraps/s=\(svcTraps)); inspect shield domains, toggle strictEmulationMode via "
                    + "macover_settings, or adjust interceptInlineSyscalls in MacOver Studio App Settings "
                    + "(protected from MCP patching)."
            )
        }
        if !tlsErrors.isEmpty {
            let sampleHosts = Array(Set(tlsErrors.map(\.host))).sorted().prefix(3).joined(separator: ", ")
            recommendations.append(
                "Observed \(tlsErrors.count) MITM error(s) (\(sampleHosts)); "
                    + "verify SSL pinning or add 'DOMAIN-SUFFIX,<host>,NO-MITM' to bypass interception."
            )
        }
        if let t0 = snap?.tier0, t0.jetsamPressure != .nominal {
            recommendations.append(
                "Elevated Jetsam memory pressure (\(t0.jetsamPressure.rawValue), "
                    + "ratio=\(String(format: "%.2f", t0.jetsamUsageRatio))); inspect caches or memory usage."
            )
        }
        if !crashes.isEmpty {
            recommendations.append(
                "Found \(crashes.count) recent crash report(s); inspect sections:['crash','logs'] for top frames."
            )
        }
        if recommendations.isEmpty {
            recommendations.append("No active compatibility, TLS, crash, or memory pressure anomalies detected.")
        }

        let topDomains: [MCPJSONValue] = (snap?.shieldDomains ?? [])
            .sorted { $0.totalHits > $1.totalHits }
            .prefix(5)
            .map { dom in
                .object([
                    "code": .string(dom.code),
                    "totalHits": .double(Double(dom.totalHits)),
                    "securityHits": .double(Double(dom.securityHits)),
                    "deltaPerSec": .double(dom.deltaPerSec)
                ])
            }

        return .object([
            "running": .bool(pid > 0),
            "pid": .int(Int(pid)),
            "safeModeBreadcrumb": .bool(breadcrumbPresent),
            "settingsSummary": .object([
                "strictEmulationMode": .bool(app.settings.settings.strictEmulationMode),
                "interceptInlineSyscalls": .bool(app.settings.settings.interceptInlineSyscalls),
                "networkProxyMode": .string(app.settings.settings.networkProxyMode),
                "enableNetworkRules": .bool(app.settings.settings.enableNetworkRules),
                "rewriteRulesCount": .int(app.settings.settings.networkRewriteRules.count),
                "restartRequiredChanges": .array(app.restartRequiredChanges.map { .string($0.rawValue) })
            ]),
            "telemetry": .object([
                "jetsamPressure": .string(snap?.tier0?.jetsamPressure.rawValue ?? "unknown"),
                "jetsamUsageRatio": snap?.tier0.map { .double($0.jetsamUsageRatio) } ?? .null,
                "presentedFps": snap?.tier1.map { .double($0.presentedFps) } ?? .null,
                "svcTrapsPerSec": .int(svcTraps),
                "hostThermalState": .string(gpu.hostThermalState),
                "hostMemoryPressure": .string(gpu.hostMemoryPressure)
            ]),
            "shield": .object([
                "totalShieldHits": .double(Double(snap?.totalShieldHits ?? 0)),
                "securityProbesPerSec": .double(snap?.securityProbesPerSec ?? 0),
                "probeIntensity": .string(probeIntensity.rawValue),
                "topDomains": .array(topDomains)
            ]),
            "network": .object([
                "mitmActive": .bool(mitm?.activePorts[bundleID] != nil),
                "mitmPort": .int(Int(mitm?.activePorts[bundleID] ?? 0)),
                "capturedCount": .int(entries.count),
                "errorCount": .double(Double(statsSnap?.counters.errorCount ?? UInt64(tlsErrors.count))),
                "blockedCount": .double(Double(statsSnap?.counters.blockedCount ?? 0)),
                "rewrittenCount": .double(Double(statsSnap?.rewrittenCount ?? 0))
            ]),
            "recentCrashCount": .int(crashes.count),
            "latestCrash": crashes.first ?? .null,
            "recommendations": .array(recommendations.map { .string($0) })
        ])
    }

    private func resolveTelemetrySnapshot(
        for bundleID: String
    ) async -> (AppTelemetrySnapshot?, HostGPUMetrics) {
        let store = dependencies?.telemetryStore
        var snap = store?.snapshot(for: bundleID)
        if snap == nil, let engine = dependencies?.telemetryEngine {
            snap = (await engine.pollOnce())[bundleID]
        }
        let gpu = store?.hostGPU ?? IOAcceleratorGPUSampler.sample()
        return (snap, gpu)
    }

    private func diagnosticsTelemetrySection(for bundleID: String) async -> MCPJSONValue {
        let (snap, gpu) = await resolveTelemetrySnapshot(for: bundleID)
        var obj: [String: MCPJSONValue] = [
            "hostGPU": .object([
                "acceleratorName": .string(gpu.acceleratorName),
                "deviceUtilizationPercent": .int(gpu.deviceUtilizationPercent),
                "rendererUtilizationPercent": .int(gpu.rendererUtilizationPercent),
                "tilerUtilizationPercent": .int(gpu.tilerUtilizationPercent),
                "inUseSystemMemoryBytes": .double(Double(gpu.inUseSystemMemoryBytes)),
                "hostThermalState": .string(gpu.hostThermalState),
                "hostMemoryPressure": .string(gpu.hostMemoryPressure)
            ])
        ]
        guard let snap else {
            obj["running"] = .bool(false)
            return .object(obj)
        }
        obj["running"] = .bool(snap.pid != nil)
        if let pid = snap.pid {
            obj["pid"] = .int(Int(pid))
        }
        if let t0 = snap.tier0 {
            obj["cpuPercent"] = .double(t0.cpuPercent)
            obj["hostCPUPercent"] = .double(t0.hostCPUPercent)
            obj["threadCount"] = .int(t0.threadCount)
            obj["physFootprintBytes"] = .double(Double(t0.physFootprintBytes))
            obj["peakFootprintBytes"] = .double(Double(t0.peakFootprintBytes))
            obj["jetsamUsageRatio"] = .double(t0.jetsamUsageRatio)
            obj["jetsamPressure"] = .string(t0.jetsamPressure.rawValue)
        }
        if let t1 = snap.tier1 {
            obj["presentedFps"] = .double(t1.presentedFps)
            obj["frameTimeP95Us"] = .int(Int(t1.frameTimeP95Us))
            obj["gpuFrameUs"] = .int(Int(t1.gpuFrameUs))
            obj["shaderCompileCount"] = .int(Int(t1.shaderCompileCount))
            obj["inputLatencyP95Us"] = .int(Int(t1.inputLatencyP95Us))
            obj["svcTrapsPerSec"] = .int(Int(t1.svcTrapsPerSec))
            obj["isStale"] = .bool(t1.isStale)
        }
        if let net = snap.network {
            obj["rxBytesPerSec"] = .double(Double(net.rxBytesPerSec))
            obj["txBytesPerSec"] = .double(Double(net.txBytesPerSec))
        }
        if let ms = snap.lastLaunchDurationMs {
            obj["lastLaunchDurationMs"] = .double(ms)
        }
        if let fast = snap.usedFastPathLaunch {
            obj["usedFastPathLaunch"] = .bool(fast)
        }
        return .object(obj)
    }

    private func diagnosticsShieldSection(for bundleID: String) async -> MCPJSONValue {
        let snap = dependencies?.telemetryStore.snapshot(for: bundleID)
        let domains = (snap?.shieldDomains ?? []).map { dom -> MCPJSONValue in
            .object([
                "code": .string(dom.code),
                "routineHits": .double(Double(dom.routineHits)),
                "securityHits": .double(Double(dom.securityHits)),
                "totalHits": .double(Double(dom.totalHits)),
                "deltaPerSec": .double(dom.deltaPerSec)
            ])
        }
        func mapHotEntry(_ entry: TelemetryHotEntry) -> MCPJSONValue {
            .object([
                "keyID": .int(Int(entry.keyID)),
                "name": .string(entry.name),
                "hits": .double(Double(entry.hits))
            ])
        }
        return .object([
            "totalShieldHits": .double(Double(snap?.totalShieldHits ?? 0)),
            "securityProbesPerSec": .double(snap?.securityProbesPerSec ?? 0),
            "probeIntensity": .string((snap?.probeIntensity ?? .quiet).rawValue),
            "svcPatchedSitesCount": .int(Int(snap?.tier1?.svcPatchedSitesCount ?? 0)),
            "domains": .array(domains),
            "topSvc": .array((snap?.tier1?.topSvc ?? []).map(mapHotEntry)),
            "topSysctl": .array((snap?.tier1?.topSysctl ?? []).map(mapHotEntry)),
            "recentEventsCount": .int(snap?.tier1?.recentEvents.count ?? 0),
            "droppedEvents": .double(Double(snap?.tier1?.droppedEvents ?? 0))
        ])
    }

    private func diagnosticsStorageSection(for app: PlayApp, bundleID: String) async -> MCPJSONValue {
        let targets = AppStorageAnalyzer.Targets(
            appBundleURL: app.url,
            containerURL: app.container.containerUrl,
            backupsURL: BaseApp.appBackupsRoot.appendingEscapedPathComponent(bundleID),
            metadataURL: PlayTools.playCoverContainer.appendingPathComponent("App Settings/\(bundleID).plist")
        )
        let breakdown: AppStorageBreakdown
        if let engine = dependencies?.telemetryEngine {
            breakdown = await engine.refreshStorage(for: bundleID, targets: targets)
        } else {
            breakdown = await AppStorageAnalyzer().analyze(bundleID: bundleID, targets: targets)
        }
        return .object([
            "appBundleBytes": .double(Double(breakdown.appBundleBytes)),
            "guestDataBytes": .double(Double(breakdown.guestDataBytes)),
            "guestCachesBytes": .double(Double(breakdown.guestCachesBytes)),
            "metalShaderCacheBytes": .double(Double(breakdown.metalShaderCacheBytes)),
            "backupsBytes": .double(Double(breakdown.backupsBytes)),
            "metadataBytes": .double(Double(breakdown.metadataBytes)),
            "totalBytes": .double(Double(breakdown.totalBytes))
        ])
    }

    private func diagnosticsCrashSection(executableName: String, bundleID: String) async -> [MCPJSONValue] {
        await withCheckedContinuation { continuation in
            diagnosticsQueue.async {
                let crashDir = IPSCrashReportParser.defaultReportsDirectory()
                let matchingReports = (try? FileManager.default.contentsOfDirectory(
                    at: crashDir,
                    includingPropertiesForKeys: [.contentModificationDateKey],
                    options: [.skipsHiddenFiles]
                ))?.filter {
                    MCPDiagnosticsFilter.matchesCrashReport(
                        fileURL: $0,
                        executableName: executableName,
                        bundleID: bundleID
                    )
                } ?? []
                let formatted: [MCPJSONValue] = matchingReports
                    .sorted { $0.lastPathComponent > $1.lastPathComponent }
                    .prefix(5)
                    .map { url in
                        if url.pathExtension.lowercased() == "ips",
                           let summary = IPSCrashReportParser.parseReport(at: url) {
                            return .object([
                                "id": .string(summary.id),
                                "filePath": .string(Self.abbreviatePath(summary.filePath)),
                                "bundleID": .string(summary.bundleID),
                                "processName": .string(summary.processName),
                                "exceptionType": .string(summary.exceptionType),
                                "signal": .string(summary.signal),
                                "terminationNamespace": .string(summary.terminationNamespace),
                                "terminationReason": .string(summary.terminationReason),
                                "blamedBinary": .string(summary.blamedBinary),
                                "category": .string(summary.category.rawValue),
                                "topFrames": .array(summary.topFrames.map { .string($0) })
                            ])
                        }
                        return .object(["filePath": .string(Self.abbreviatePath(url.path))])
                    }
                continuation.resume(returning: formatted)
            }
        }
    }

    // MARK: - 10. macover_keymap

    private func handleKeymapTool(_ args: [String: MCPJSONValue]) -> MCPToolCallResult {
        if let containerErr = nativeOnlyContainerErrorIfApplicable(args, tool: "macover_keymap") {
            return containerErr
        }
        guard let bundleID = args.string("bundleID"),
              let op = args.string("op"),
              let app = findApp(bundleID: bundleID) else {
            return .text("Unknown bundleID or op", isError: true)
        }

        let name = args.string("name") ?? "default"
        if op != "list" {
            guard MCPKeymapNameValidator.isValidName(name),
                  MCPKeymapNameValidator.resolvedPlistURL(
                      name: name,
                      in: app.keymapping.baseKeymapURL,
                      keymappingRoot: Keymapping.keymappingDir
                  ) != nil else {
                return .text("Invalid keymap name or unsafe keymap directory '\(name)'", isError: true)
            }
        }

        switch op {
        case "list":
            let names = app.keymapping.listKeymapNames()
            return .json(.object([
                "bundleID": .string(bundleID),
                "defaultName": .string(app.keymapping.keymapConfig.defaultKm.deletingPathExtension().lastPathComponent),
                "keymaps": .array(names.map { .string($0) })
            ]))

        case "get":
            do {
                let km = try app.keymapping.readKeymap(name: name)
                guard let value = encodeJSONValue(km) else {
                    return .text("Failed to encode keymap '\(name)'", isError: true)
                }
                return .json(.object(["name": .string(name), "keymap": value]))
            } catch {
                return .text("Failed to read keymap '\(name)': \(error.localizedDescription)", isError: true)
            }

        case "validate", "put":
            guard let kmObj = args["keymap"] else {
                return .text("Missing 'keymap' object", isError: true)
            }
            do {
                let data = try JSONEncoder().encode(kmObj)
                var km = try JSONDecoder().decode(Keymap.self, from: data)
                km.bundleIdentifier = bundleID
                let issues = validateKeymapCoordinates(km)
                if !issues.isEmpty {
                    return .json(.object([
                        "valid": .bool(false),
                        "issues": .array(issues.map { .string($0) })
                    ]), isError: op == "put")
                }
                if op == "put" {
                    try app.keymapping.saveKeymapValidated(name: name, map: km)
                }
                return .json(.object([
                    "valid": .bool(true),
                    "saved": .bool(op == "put"),
                    "name": .string(name)
                ]))
            } catch {
                return .text("Invalid keymap JSON: \(error.localizedDescription)", isError: true)
            }

        default:
            return .text("Unsupported op '\(op)'", isError: true)
        }
    }

    // MARK: - 11. macover_ext

    private func handleExtTool(_ args: [String: MCPJSONValue]) async -> MCPToolCallResult {
        guard let op = args.string("op") else {
            return .text("Missing required 'op'", isError: true)
        }
        if op != "guide",
           let containerErr = nativeOnlyContainerErrorIfApplicable(args, tool: "macover_ext") {
            return containerErr
        }

        switch op {
        case "guide":
            if let bundleID = args.string("bundleID"), !bundleID.isEmpty {
                let appName = findApp(bundleID: bundleID)?.name
                return .text(MCPExtensionGuide.authoringPrompt(bundleID: bundleID, appName: appName, goal: nil))
            }
            return .text(MCPExtensionGuide.guideText)

        case "list":
            if let bundleID = args.string("bundleID"), !bundleID.isEmpty {
                guard let manifest = extensionStore.manifest(for: bundleID) else {
                    return .json(.object([
                        "bundleID": .string(bundleID),
                        "commands": .array([])
                    ]))
                }
                let cmds: [MCPJSONValue] = manifest.commands.map { cmd in
                    let paramItems: [MCPJSONValue] = (cmd.params ?? []).map { p in
                        .object([
                            "name": .string(p.name),
                            "type": .string(p.type.rawValue),
                            "required": .bool(p.required ?? false),
                            "description": .string(p.description ?? "")
                        ])
                    }
                    return .object([
                        "name": .string(cmd.name),
                        "title": .string(cmd.title),
                        "description": .string(cmd.description),
                        "enabled": .bool(cmd.enabled),
                        "requiresConfirmation": .bool(cmd.requiresConfirmation),
                        "params": .array(paramItems)
                    ])
                }
                return .json(.object([
                    "bundleID": .string(bundleID),
                    "displayName": .string(manifest.displayName ?? findApp(bundleID: bundleID)?.name ?? bundleID),
                    "commands": .array(cmds)
                ]))
            }
            let appsSummary: [MCPJSONValue] = extensionStore.sortedManifests.map { manifest in
                let display = manifest.displayName
                    ?? findApp(bundleID: manifest.bundleID)?.name
                    ?? manifest.bundleID
                return .object([
                    "bundleID": .string(manifest.bundleID),
                    "displayName": .string(display),
                    "commandCount": .int(manifest.commands.count),
                    "commands": .array(manifest.commands.map { .string($0.name) })
                ])
            }
            return .json(.object(["extensions": .array(appsSummary)]))

        case "get":
            guard let bundleID = args.string("bundleID"),
                  MCPExtensionValidator.isValidBundleDirectoryName(bundleID) else {
                return .text("Missing or invalid 'bundleID'", isError: true)
            }
            let manifest = extensionStore.manifest(for: bundleID)
                ?? MCPAppExtensionManifest(
                    bundleID: bundleID,
                    displayName: findApp(bundleID: bundleID)?.name
                )
            guard let encoded = encodeJSONValue(manifest) else {
                return .text("Failed to encode manifest", isError: true)
            }
            return .json(encoded)

        case "validate", "put":
            guard let rawManifest = args["manifest"] else {
                return .text("Missing 'manifest' object", isError: true)
            }
            guard var manifest = decodeJSONValue(MCPAppExtensionManifest.self, from: rawManifest) else {
                return .text("Invalid manifest JSON structure", isError: true)
            }
            if let argBundleID = args.string("bundleID"), !argBundleID.isEmpty {
                if manifest.bundleID.isEmpty {
                    manifest.bundleID = argBundleID
                } else if manifest.bundleID != argBundleID {
                    return .text(
                        "Manifest bundleID '\(manifest.bundleID)' does not match requested '\(argBundleID)'",
                        isError: true
                    )
                }
            }
            let issues = MCPExtensionValidator.validate(manifest)
            if !issues.isEmpty {
                return .json(.object([
                    "valid": .bool(false),
                    "issues": .array(issues.map { .string($0) })
                ]), isError: op == "put")
            }
            if op == "put" {
                do {
                    try extensionStore.saveManifest(manifest)
                    extensionStore.invalidateCache(for: manifest.bundleID)
                } catch {
                    return .text("Failed to save extension: \(error.localizedDescription)", isError: true)
                }
            }
            return .json(.object([
                "valid": .bool(true),
                "saved": .bool(op == "put"),
                "bundleID": .string(manifest.bundleID),
                "commandCount": .int(manifest.commands.count)
            ]))

        case "delete":
            guard let bundleID = args.string("bundleID"),
                  MCPExtensionValidator.isValidBundleDirectoryName(bundleID) else {
                return .text("Missing or invalid 'bundleID'", isError: true)
            }
            do {
                if let command = args.string("command"), !command.isEmpty {
                    try extensionStore.deleteCommand(name: command, bundleID: bundleID)
                    return .json(.object([
                        "deleted": .bool(true),
                        "bundleID": .string(bundleID),
                        "command": .string(command)
                    ]))
                }
                try extensionStore.deleteManifest(for: bundleID)
                return .json(.object(["deleted": .bool(true), "bundleID": .string(bundleID)]))
            } catch {
                return .text("Failed to delete extension: \(error.localizedDescription)", isError: true)
            }

        case "capture_asset":
            guard let bundleID = args.string("bundleID"),
                  let app = findApp(bundleID: bundleID),
                  let pid = resolvedPID(for: app), pid > 0 else {
                return .text("Target app must be running to capture an extension asset", isError: true)
            }
            guard let assetName = args.string("assetName"),
                  MCPExtensionValidator.isValidAssetName(assetName),
                  let destURL = extensionStore.assetURL(named: assetName, bundleID: bundleID) else {
                return .text("Missing or invalid 'assetName' (must end in .png)", isError: true)
            }
            guard let rawRegion = args["region"],
                  let region = decodeJSONValue(MCPExtensionNormRect.self, from: rawRegion),
                  region.isValid else {
                return .text("Invalid 'region': expected {x, y, w, h} in 0...1", isError: true)
            }
            do {
                let captured = try await captureWindowCGImageForInternalUse(pid: pid)
                try await MCPVisualPerceptionEngine.cropAndSaveAsset(
                    windowImage: captured.image,
                    logicalSize: captured.logicalSize,
                    regionNorm: region,
                    to: destURL
                )
                return .json(.object([
                    "saved": .bool(true),
                    "bundleID": .string(bundleID),
                    "asset": .string(assetName)
                ]))
            } catch {
                return .text("Failed to capture asset: \(error.localizedDescription)", isError: true)
            }

        case "run":
            guard let bundleID = args.string("bundleID"),
                  let app = findApp(bundleID: bundleID) else {
                return .text("Unknown bundleID", isError: true)
            }
            guard let pid = resolvedPID(for: app), pid > 0 else {
                return .text("App '\(bundleID)' is not running", isError: true)
            }
            guard let commandName = args.string("command"), !commandName.isEmpty else {
                return .text("Missing 'command' name", isError: true)
            }
            guard let manifest = extensionStore.manifest(for: bundleID),
                  let cmd = manifest.commands.first(where: { $0.name == commandName }) else {
                return .text("Extension command '\(commandName)' not found for '\(bundleID)'", isError: true)
            }
            let cmdArgs = args["args"]?.objectValue ?? [:]
            let confirmed = args.bool("confirmed") ?? false
            return await extensionRunner.run(
                command: cmd,
                app: app,
                pid: pid,
                args: cmdArgs,
                confirmed: confirmed
            )

        default:
            return .text("Unsupported macover_ext op '\(op)'", isError: true)
        }
    }

    // MARK: - Internal Extension Runner Helpers & Unified Perception

    func currentLogicalViewport(for app: PlayApp) -> LogicalViewport {
        resolvedViewport(for: app, bridgeSession: bridgeHub.sessionInfo(for: app.info.bundleIdentifier))
    }

    func captureWindowCGImageForInternalUse(
        pid: pid_t,
        targetViewport: CGSize? = nil
    ) async throws -> (image: CGImage, logicalSize: CGSize) {
        try await axEngine.captureWindowCGImage(pid: pid, targetViewport: targetViewport)
    }

    func captureCompactedSnapshot(
        bundleID: String,
        pid: pid_t,
        query: UISnapshotQuery
    ) async throws -> CompactedUISnapshot {
        let raw = try await captureRawTree(bundleID: bundleID, pid: pid, sourceArg: nil)
        return revisionStore.record(rawSnapshot: raw, query: query).current
    }

    func captureTransientCompactedSnapshot(
        bundleID: String,
        pid: pid_t,
        query: UISnapshotQuery = UISnapshotQuery(interactiveOnly: false)
    ) async throws -> CompactedUISnapshot {
        let result = try await captureRawTreeWithBridgeFlag(
            bundleID: bundleID,
            pid: pid,
            sourceArg: nil,
            transient: true
        )
        if result.mutatedBridgeCache,
           let latest = revisionStore.latestSnapshot(for: bundleID),
           latest.nodes.contains(where: { $0.source == .bridge }) {
            _ = revisionStore.record(rawSnapshot: result.snapshot, query: UISnapshotQuery())
        }
        return AXTreeCompactor.compact(snapshot: result.snapshot, query: query, revision: 0)
    }

    static func isHostPasteShortcut(key: String, modifiers: [String]) -> Bool {
        let lowerKey = AXAccessibilityEngine.normalizedKeyName(key)
        let normalizedMods = AXAccessibilityEngine.normalizedModifiers(modifiers)
        return (normalizedMods.contains("cmd") && lowerKey == "v")
            || (normalizedMods.contains("ctrl") && lowerKey == "y")
    }

    func sendKeyToApp(app: PlayApp, pid: pid_t, key: String, modifiers: [String]) async throws {
        if !preferences.allowSensitiveHeaders && Self.isHostPasteShortcut(key: key, modifiers: modifiers) {
            throw AXBridgeError.actionFailed(
                "Pasting host clipboard requires enabling 'Allow Sensitive Headers' in Settings -> MCP."
            )
        }
        resolvedRunningApp(for: app)?.activate(options: [])
        try await axEngine.sendKeyboardEvent(pid: pid, key: key, modifiers: modifiers)
    }

    func performBridgeTouchGesture(
        bundleID: String,
        pid: pid_t,
        gesture: String,
        start: LogicalPoint,
        end: LogicalPoint? = nil,
        durationMs: Int? = nil,
        scale: Double? = nil
    ) async throws {
        guard bridgeHub.sessionInfo(for: bundleID) != nil else {
            throw AXBridgeError.actionFailed(
                "Gesture '\(gesture)' on pid \(pid) requires active session; "
                    + "relaunch via macover_apps(op:'restart', bundleID:'\(bundleID)')."
            )
        }
        var touchParams: [String: MCPJSONValue] = [
            "gesture": .string(gesture),
            "x": .double(start.x),
            "y": .double(start.y)
        ]
        if let end {
            touchParams["toX"] = .double(end.x)
            touchParams["toY"] = .double(end.y)
        }
        if let durationMs {
            touchParams["durationMs"] = .int(durationMs)
        }
        if let scale {
            touchParams["scale"] = .double(scale)
        }
        _ = try await bridgeHub.sendRequestAsync(bundleID: bundleID, method: "touch", params: touchParams)
    }

    private func tryDispatchSemanticNode(
        bundleID: String,
        node: CompactedUINode,
        axAction: (name: String, text: String?, clear: Bool),
        bridge: (method: String, params: [String: MCPJSONValue])
    ) async throws -> Bool {
        if node.source == .ax {
            do {
                try await axEngine.performAction(
                    bundleID: bundleID,
                    nodeID: node.rawID,
                    action: axAction.name,
                    text: axAction.text,
                    clear: axAction.clear
                )
                return true
            } catch {
                if bridgeHub.sessionInfo(for: bundleID) == nil {
                    throw error
                }
            }
        } else if node.source == .bridge {
            do {
                _ = try await bridgeHub.sendRequestAsync(
                    bundleID: bundleID,
                    method: bridge.method,
                    params: bridge.params
                )
                return true
            } catch {
                // Fall through to coordinate fallback
            }
        }
        return false
    }

    func performResolvedTouchOrSemantic(
        app: PlayApp,
        pid: pid_t,
        action: String,
        resolved: MCPExtensionRunner.ResolvedTarget,
        durationMs: Int?
    ) async throws {
        let bundleID = app.info.bundleIdentifier
        let isLongPress = (action == "long_press")

        if !isLongPress, let node = resolved.node {
            let handled = try await tryDispatchSemanticNode(
                bundleID: bundleID,
                node: node,
                axAction: ("press", nil, true),
                bridge: ("activate_node", ["nodeID": .string(node.rawID)])
            )
            if handled { return }
        }

        try await performBridgeTouchGesture(
            bundleID: bundleID,
            pid: pid,
            gesture: isLongPress ? "long_press" : "tap",
            start: resolved.point,
            durationMs: durationMs
        )
    }

    func performResolvedInput(
        app: PlayApp,
        pid: pid_t,
        resolved: MCPExtensionRunner.ResolvedTarget,
        text: String,
        clear: Bool
    ) async throws {
        let bundleID = app.info.bundleIdentifier
        if let node = resolved.node {
            let handled = try await tryDispatchSemanticNode(
                bundleID: bundleID,
                node: node,
                axAction: ("input", text, clear),
                bridge: ("set_text", [
                    "nodeID": .string(node.rawID),
                    "text": .string(text),
                    "clear": .bool(clear)
                ])
            )
            if handled { return }
        }

        try await performBridgeTouchGesture(bundleID: bundleID, pid: pid, gesture: "tap", start: resolved.point)
        try? await Task.sleep(nanoseconds: 120_000_000)
        try await performFocusedTextEntry(app: app, pid: pid, text: text, clear: clear)
    }

    private func withSerializedClipboard<T>(_ body: () async throws -> T) async throws -> T {
        while clipboardBusy {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                clipboardWaiters.append(cont)
            }
        }
        clipboardBusy = true
        defer {
            clipboardBusy = false
            if !clipboardWaiters.isEmpty {
                clipboardWaiters.removeFirst().resume()
            }
        }
        return try await body()
    }

    func performFocusedTextEntry(app: PlayApp, pid: pid_t, text: String, clear: Bool = true) async throws {
        try await withSerializedClipboard {
            let pasteboard = NSPasteboard.general
            let savedItems: [NSPasteboardItem] = (pasteboard.pasteboardItems ?? []).compactMap { item in
                let copy = NSPasteboardItem()
                var hasData = false
                for type in item.types {
                    if let data = item.data(forType: type) {
                        copy.setData(data, forType: type)
                        hasData = true
                    }
                }
                return hasData ? copy : nil
            }
            let savedChangeCount = pasteboard.changeCount
            var didModifyPasteboard = false
            defer {
                if didModifyPasteboard && pasteboard.changeCount == savedChangeCount + 1 {
                    pasteboard.clearContents()
                    if !savedItems.isEmpty {
                        pasteboard.writeObjects(savedItems)
                    }
                }
            }

            pasteboard.clearContents()
            let transientItem = NSPasteboardItem()
            transientItem.setString(text, forType: .string)
            transientItem.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
            transientItem.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
            pasteboard.writeObjects([transientItem])
            didModifyPasteboard = true
            resolvedRunningApp(for: app)?.activate(options: [])
            if clear {
                try await axEngine.sendKeyboardEvent(pid: pid, key: "a", modifiers: ["cmd"])
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            try await axEngine.sendKeyboardEvent(pid: pid, key: "v", modifiers: ["cmd"])
            try? await Task.sleep(nanoseconds: 60_000_000)
        }
    }

    func hasMatchingNetworkEntry(
        bundleID: String,
        filter: MCPExtensionNetworkFilter,
        args: [String: MCPJSONValue]
    ) -> Bool {
        latestMatchingNetworkEntry(bundleID: bundleID, filter: filter, args: args) != nil
    }

    func extractLatestNetworkEntry(
        bundleID: String,
        filter: MCPExtensionNetworkFilter,
        args: [String: MCPJSONValue]
    ) async throws -> MCPJSONValue {
        guard let entry = latestMatchingNetworkEntry(bundleID: bundleID, filter: filter, args: args) else {
            throw AXBridgeError.actionFailed("No captured network request matched filter for '\(bundleID)'")
        }
        return await Self.formatNetworkExtract(
            entry,
            filter: filter,
            args: args,
            allowSecrets: preferences.allowSensitiveHeaders
        )
    }

    func replayMatchingNetworkEntry(
        bundleID: String,
        filter: MCPExtensionNetworkFilter,
        args: [String: MCPJSONValue]
    ) async throws -> MCPJSONValue {
        guard let mitm = dependencies?.mitmCoordinator else {
            throw AXBridgeError.actionFailed("Network engine unavailable")
        }
        guard let entry = latestMatchingNetworkEntry(bundleID: bundleID, filter: filter, args: args) else {
            throw AXBridgeError.actionFailed("No captured network request matched replay filter for '\(bundleID)'")
        }
        var overrideRaw: [String: MCPJSONValue]?
        if let rawOverrides = filter.overrides {
            overrideRaw = rawOverrides.mapValues { Self.interpolateJSONValue($0, args: args) }
        }
        let overrides = parseReplayOverrides(overrideRaw)
        let replayed = try await mitm.replay(
            entryID: entry.id,
            for: bundleID,
            overrides: overrides,
            allowSensitiveHeaders: preferences.allowSensitiveHeaders,
            blockLoopbackTargets: true
        )
        return await Self.formatNetworkExtract(
            replayed,
            filter: filter,
            args: args,
            allowSecrets: preferences.allowSensitiveHeaders
        )
    }

    private struct NetworkEntryFilter {
        let host: String?
        let path: String?
        let method: String?
        let status: Int?
        let needle: String?
        let disposition: String?
        let rewrittenOnly: Bool

        init(args: [String: MCPJSONValue], needle: String? = nil, includeListFlags: Bool = false) {
            self.host = args.string("host")
            self.path = args.string("path")
            self.method = args.string("method")
            self.status = args.int("status")
            self.needle = needle
            self.disposition = includeListFlags ? args.string("disposition") : nil
            self.rewrittenOnly = includeListFlags ? (args.bool("rewrittenOnly") ?? false) : false
        }

        init(host: String?, path: String?, method: String?, status: Int?) {
            self.host = host
            self.path = path
            self.method = method
            self.status = status
            self.needle = nil
            self.disposition = nil
            self.rewrittenOnly = false
        }
    }

    private func matchesNetworkEntry(
        _ entry: MITMCaptureEntry,
        filter: NetworkEntryFilter,
        allowSecrets: Bool
    ) -> Bool {
        if let host = filter.host, !host.isEmpty,
           !entry.host.localizedCaseInsensitiveContains(host) {
            return false
        }
        if let path = filter.path, !path.isEmpty {
            let visiblePath = visiblePathString(entry.path, allowSensitiveHeaders: allowSecrets)
            if !visiblePath.localizedCaseInsensitiveContains(path) {
                return false
            }
        }
        if let method = filter.method, !method.isEmpty,
           entry.method.caseInsensitiveCompare(method) != .orderedSame {
            return false
        }
        if let status = filter.status, entry.statusCode != status {
            return false
        }
        if let needle = filter.needle, !needle.isEmpty {
            let visibleURL = HeaderRedactor.redactURL(entry.urlString, allowSensitiveHeaders: allowSecrets)
            if !visibleURL.localizedCaseInsensitiveContains(needle) {
                return false
            }
        }
        if let disp = filter.disposition, entry.disposition.rawValue != disp {
            return false
        }
        if filter.rewrittenOnly {
            let hasMutation = !entry.appliedMutations.isEmpty
                || entry.disposition == .rewritten
                || entry.disposition == .mocked
                || entry.disposition == .redirected
            if !hasMutation {
                return false
            }
        }
        return true
    }

    private func latestMatchingNetworkEntry(
        bundleID: String,
        filter: MCPExtensionNetworkFilter,
        args: [String: MCPJSONValue]
    ) -> MITMCaptureEntry? {
        guard let mitm = dependencies?.mitmCoordinator else { return nil }
        let allowSecrets = preferences.allowSensitiveHeaders
        let netFilter = NetworkEntryFilter(
            host: filter.host.map { MCPExtensionValidator.interpolate($0, args: args) },
            path: filter.path.map { MCPExtensionValidator.interpolate($0, args: args) },
            method: filter.method.map { MCPExtensionValidator.interpolate($0, args: args) },
            status: filter.status
        )
        return mitm.entries(for: bundleID).last {
            matchesNetworkEntry($0, filter: netFilter, allowSecrets: allowSecrets)
        }
    }

    @concurrent
    private nonisolated static func formatNetworkExtract(
        _ entry: MITMCaptureEntry,
        filter: MCPExtensionNetworkFilter,
        args: [String: MCPJSONValue],
        allowSecrets: Bool
    ) async -> MCPJSONValue {
        let safeURL = HeaderRedactor.redactURL(entry.urlString, allowSensitiveHeaders: allowSecrets)
        let jsonPath = filter.jsonPath.map { MCPExtensionValidator.interpolate($0, args: args) }
        let grep = filter.grep.map { MCPExtensionValidator.interpolate($0, args: args) }
        let extracted = BodyExtractor.extract(
            rawData: entry.responseBody,
            headers: entry.responseHeaders,
            maxBodyBytes: 8_192,
            jsonPath: jsonPath,
            grep: grep,
            redactSensitive: !allowSecrets
        )
        return .object([
            "status": entry.statusCode.map { .int($0) } ?? .null,
            "method": .string(entry.method),
            "url": .string(safeURL),
            "body": extracted.map { .string($0.text) } ?? .null
        ])
    }

    // MARK: - Helpers

    private static func interpolateJSONValue(
        _ value: MCPJSONValue,
        args: [String: MCPJSONValue]
    ) -> MCPJSONValue {
        switch value {
        case .string(let s):
            return .string(MCPExtensionValidator.interpolate(s, args: args))
        case .array(let items):
            return .array(items.map { interpolateJSONValue($0, args: args) })
        case .object(let dict):
            return .object(dict.mapValues { interpolateJSONValue($0, args: args) })
        case .null, .bool, .int, .double:
            return value
        }
    }

    private func captureRawTree(
        bundleID: String,
        pid: pid_t,
        sourceArg: String?,
        transient: Bool = false
    ) async throws -> RawUITreeSnapshot {
        try await captureRawTreeWithBridgeFlag(
            bundleID: bundleID,
            pid: pid,
            sourceArg: sourceArg,
            transient: transient
        ).snapshot
    }

    private func captureRawTreeWithBridgeFlag(
        bundleID: String,
        pid: pid_t,
        sourceArg: String?,
        transient: Bool = false
    ) async throws -> (snapshot: RawUITreeSnapshot, mutatedBridgeCache: Bool) {
        let preferred = sourceArg ?? "auto"
        let bridgeSession = bridgeHub.sessionInfo(for: bundleID)
        let hasBridge = bridgeSession != nil
        let targetVP: CGSize? = {
            if let bridgeSession,
               bridgeSession.hasLiveViewport,
               bridgeSession.logicalWidth > 0,
               bridgeSession.logicalHeight > 0 {
                return CGSize(width: bridgeSession.logicalWidth, height: bridgeSession.logicalHeight)
            }
            if let app = findApp(bundleID: bundleID) {
                let vp = resolvedViewport(for: app, bridgeSession: bridgeSession)
                if vp.width > 0 && vp.height > 0 {
                    return CGSize(width: vp.width, height: vp.height)
                }
            }
            return nil
        }()
        let axReady = refreshAXTrustStatus(prompt: false)

        func captureAX(viewport: CGSize?) async throws -> RawUITreeSnapshot {
            try await axEngine.captureTree(
                pid: pid,
                bundleID: bundleID,
                targetViewport: viewport,
                cacheElements: !transient
            )
        }

        if preferred == "bridge" {
            return (try await fetchBridgeTreeWithWebDOM(bundleID: bundleID), true)
        }
        if preferred == "ax" {
            return (try await captureAX(viewport: targetVP), false)
        }

        // Transparent multi-engine cascade for preferred == "auto":
        // 1. Guest CoverUseBridge UIKit + optional WKWebView DOM if bridge is connected (>100x faster)
        var bestNativeSnap: RawUITreeSnapshot?
        var bestFromBridge = false
        var mutatedBridgeCache = false
        if hasBridge, let bridgeSnap = try? await fetchBridgeTreeWithWebDOM(bundleID: bundleID) {
            mutatedBridgeCache = true
            bestNativeSnap = bridgeSnap
            bestFromBridge = true
            let bridgeCount = AXTreeCompactor.meaningfulInteractiveCount(in: bridgeSnap.root)
            if bridgeCount >= 2 && !bridgeSnap.isCanvasOnlyHint {
                return (bridgeSnap, true)
            }
        }

        // 2. Host AX if granted and rich enough
        if axReady, let axSnap = try? await captureAX(viewport: targetVP) {
            let axCount = AXTreeCompactor.meaningfulInteractiveCount(in: axSnap.root)
            if axCount >= 2 && !axSnap.isCanvasOnlyHint {
                return (axSnap, mutatedBridgeCache)
            }
            let currentBestCount = bestNativeSnap.map {
                AXTreeCompactor.meaningfulInteractiveCount(in: $0.root)
            } ?? -1
            if bestNativeSnap == nil || axCount > currentBestCount {
                bestNativeSnap = axSnap
                bestFromBridge = false
            }
        }

        // 3. Zero-vision-token local Vision OCR fallback for Metal / game / Flutter / sparse screens
        let ocrTargetVP: CGSize? = bestNativeSnap.map { CGSize(width: $0.width, height: $0.height) } ?? targetVP
        if let captured = try? await axEngine.captureWindowCGImage(pid: pid, targetViewport: ocrTargetVP),
           let ocrNodes = try? await MCPVisualPerceptionEngine.recognizeTextNodes(
               image: captured.image,
               logicalSize: captured.logicalSize
           ),
           !ocrNodes.isEmpty {
            let vpW = bestNativeSnap?.width ?? Double(captured.logicalSize.width)
            let vpH = bestNativeSnap?.height ?? Double(captured.logicalSize.height)
            let native = bestNativeSnap.flatMap {
                AXTreeCompactor.meaningfulInteractiveCount(in: $0.root) > 0 ? $0 : nil
            }
            let rootNode = native.map { $0.root.replacingChildren($0.root.children + ocrNodes) } ?? UITreeNode(
                id: "ocr-root",
                role: "win",
                label: bundleID,
                frame: UITreeRect(x: 0, y: 0, width: vpW, height: vpH),
                children: ocrNodes
            )
            let snap = RawUITreeSnapshot(
                bundleID: bundleID,
                pid: pid,
                width: vpW,
                height: vpH,
                source: native != nil ? .hybrid : .ocr,
                isCanvasOnlyHint: native?.isCanvasOnlyHint ?? false,
                root: rootNode
            )
            return (snap, mutatedBridgeCache || (native != nil && bestFromBridge))
        }

        if let bestNativeSnap {
            return (bestNativeSnap, mutatedBridgeCache)
        }
        if hasBridge {
            return (try await fetchBridgeTreeWithWebDOM(bundleID: bundleID), true)
        }
        if axReady {
            return (try await captureAX(viewport: nil), false)
        }
        throw AXBridgeError.permissionDenied
    }

    private func fetchBridgeTreeWithWebDOM(bundleID: String) async throws -> RawUITreeSnapshot {
        var snap = try await bridgeHub.sendRequestDecodableAsync(
            bundleID: bundleID,
            method: "get_ui_tree",
            as: RawUITreeSnapshot.self
        )
        if snap.width.isFinite, snap.height.isFinite, snap.width > 0, snap.height > 0 {
            let safeW = min(32_768.0, snap.width)
            let safeH = min(32_768.0, snap.height)
            bridgeHub.updateViewport(for: bundleID, width: safeW, height: safeH, isLive: true)
        }

        if Self.containsEmptyWebNode(snap.root),
           let webResp = try? await bridgeHub.sendRequestDecodableAsync(
               bundleID: bundleID,
               method: "get_web_dom",
               as: WebDOMNodesResponse.self
           ),
           let webNodes = webResp.nodes,
           !webNodes.isEmpty {
            let splicedRoot = Self.splicingWebNodes(webNodes, into: snap.root)
            snap = RawUITreeSnapshot(
                bundleID: snap.bundleID,
                pid: snap.pid,
                width: snap.width,
                height: snap.height,
                source: snap.source,
                isCanvasOnlyHint: snap.isCanvasOnlyHint && !webNodes.contains(where: \.isInteractive),
                root: splicedRoot
            )
        }
        return snap
    }

    private static func containsEmptyWebNode(_ node: UITreeNode) -> Bool {
        if AXTreeCompactor.normalizeRole(node.role) == "web"
            && AXTreeCompactor.meaningfulInteractiveCount(in: node) <= 1 {
            return true
        }
        return node.children.contains(where: containsEmptyWebNode)
    }

    private static func splicingWebNodes(_ webNodes: [UITreeNode], into node: UITreeNode) -> UITreeNode {
        if AXTreeCompactor.normalizeRole(node.role) == "web"
            && AXTreeCompactor.meaningfulInteractiveCount(in: node) <= 1 {
            return node.replacingChildren(node.children + webNodes)
        }
        return node.replacingChildren(node.children.map { splicingWebNodes(webNodes, into: $0) })
    }

    private func resolvedViewport(
        for app: PlayApp,
        bridgeSession: MCPBridgeHub.SessionInfo?
    ) -> LogicalViewport {
        if let bridgeSession,
           bridgeSession.hasLiveViewport,
           bridgeSession.logicalWidth > 0,
           bridgeSession.logicalHeight > 0 {
            return LogicalViewport(width: bridgeSession.logicalWidth, height: bridgeSession.logicalHeight)
        }
        if let latest = revisionStore.latestSnapshot(for: app.info.bundleIdentifier),
           latest.width > 0, latest.height > 0 {
            return LogicalViewport(width: latest.width, height: latest.height)
        }
        if let bridgeSession,
           bridgeSession.logicalWidth > 0,
           bridgeSession.logicalHeight > 0 {
            return LogicalViewport(width: bridgeSession.logicalWidth, height: bridgeSession.logicalHeight)
        }
        let configuredW = Double(app.settings.settings.effectiveWindowWidth)
        let configuredH = Double(app.settings.settings.effectiveWindowHeight)
        if configuredW > 0, configuredH > 0 {
            return LogicalViewport(width: configuredW, height: configuredH)
        }
        return LogicalViewport(width: 1280, height: 800)
    }

    private func normalizePatchedDisplaySettings(
        _ updated: inout AppSettingsData,
        patch: [String: MCPJSONValue]
    ) {
        let touchedResolution = patch["resolution"] != nil || patch["aspectRatio"] != nil
        let touchedCustomDims = patch["windowWidth"] != nil || patch["windowHeight"] != nil
        if touchedResolution && !(updated.resolution == 5 && touchedCustomDims) {
            let dims = AppSettingsData.computedDimensions(
                resolution: updated.resolution,
                aspectRatio: updated.aspectRatio,
                customWidth: updated.windowWidth,
                customHeight: updated.windowHeight
            )
            updated.windowWidth = dims.width
            updated.windowHeight = dims.height
        }
        if patch["resizableAspectRatioType"] != nil {
            switch updated.resizableAspectRatioType {
            case 0:
                updated.resizableAspectRatioWidth = 0
                updated.resizableAspectRatioHeight = 0
            case 1:
                updated.resizableAspectRatioWidth = max(1, updated.resizableAspectRatioWidth)
                updated.resizableAspectRatioHeight = max(1, updated.resizableAspectRatioHeight)
            case 2:
                updated.resizableAspectRatioWidth = 4
                updated.resizableAspectRatioHeight = 3
            case 3:
                updated.resizableAspectRatioWidth = 16
                updated.resizableAspectRatioHeight = 9
            case 4:
                updated.resizableAspectRatioWidth = 16
                updated.resizableAspectRatioHeight = 10
            default:
                updated.resizableAspectRatioWidth = 16
                updated.resizableAspectRatioHeight = 9
            }
        }
    }

    private func visiblePathString(_ rawPath: String, allowSensitiveHeaders: Bool) -> String {
        guard !allowSensitiveHeaders, let qIdx = rawPath.firstIndex(of: "?") else {
            return rawPath
        }
        let pathPart = String(rawPath[..<qIdx])
        let queryPart = String(rawPath[rawPath.index(after: qIdx)...])
        return "\(pathPart)?\(HeaderRedactor.redactKeyValueDelimitedString(queryPart, separator: "&"))"
    }

    private func cacheExpectedExecutablePaths() {
        guard let apps = dependencies?.appsVM.apps else { return }
        let signature = apps.map(\.executable.path)
        guard signature != lastAppsExecutableSignature else { return }
        lastAppsExecutableSignature = signature
        var map: [String: String] = [:]
        map.reserveCapacity(apps.count)
        for app in apps where !app.info.bundleIdentifier.isEmpty {
            map[app.info.bundleIdentifier] = app.executable.resolvingSymlinksInPath().path
        }
        expectedExecutablePaths.withLock { $0 = map }
    }

    private func findApp(bundleID: String) -> PlayApp? {
        if expectedExecutablePaths.withLock({ $0.isEmpty }) {
            cacheExpectedExecutablePaths()
        }
        return dependencies?.appsVM.apps.first(where: { $0.info.bundleIdentifier == bundleID })
    }

    private func resolvedRunningApp(for app: PlayApp) -> NSRunningApplication? {
        if let snap = app.snapshotRunningApplication(), !snap.isTerminated {
            return snap
        }
        return NSRunningApplication.runningApplications(withBundleIdentifier: app.info.bundleIdentifier)
            .first(where: { !$0.isTerminated })
    }

    private func resolvedPID(for app: PlayApp) -> pid_t? {
        guard let running = resolvedRunningApp(for: app), !running.isTerminated else {
            return nil
        }
        return running.processIdentifier
    }

    private func validateKeymapCoordinates(_ keymap: Keymap) -> [String] {
        var issues: [String] = []
        func check(_ label: String, transform: KeyModelTransform) {
            if !(0...100).contains(transform.xCoord) || !(0...100).contains(transform.yCoord) {
                issues.append("\(label): xCoord/yCoord (\(transform.xCoord), \(transform.yCoord)) outside 0...100")
            }
            if transform.size <= 0 || transform.size > 100 {
                issues.append("\(label): size \(transform.size) outside 1...100")
            }
        }
        func checkList<T>(_ prefix: String, items: [T], transform: (T) -> KeyModelTransform) {
            for (idx, item) in items.enumerated() {
                check("\(prefix)[\(idx)]", transform: transform(item))
            }
        }
        checkList("buttonModels", items: keymap.buttonModels, transform: \.transform)
        checkList("draggableButtonModels", items: keymap.draggableButtonModels, transform: \.transform)
        checkList("joystickModel", items: keymap.joystickModel, transform: \.transform)
        checkList("mouseAreaModel", items: keymap.mouseAreaModel, transform: \.transform)
        return issues
    }

    // MARK: - Container Runtime MCP Routing

    private struct ContainerTargetContext {
        let app: MCInstalledContainerAppRecord?
        let bundleID: String
        let container: MCContainerRecord
        let revisionKey: String
    }

    private enum MCPResolvedAppTarget {
        case native(PlayApp)
        case container(ContainerTargetContext)
    }

    private enum RunningAppTarget {
        case container(ContainerTargetContext)
        case native(app: PlayApp, bundleID: String, pid: pid_t)
        case failure(MCPToolCallResult)
    }

    private func resolveRunningTarget(_ args: [String: MCPJSONValue]) async -> RunningAppTarget {
        guard let rawBundleID = args.string("bundleID"),
              let target = await resolveAppTarget(bundleID: rawBundleID, containerID: args.string("containerID")) else {
            return .failure(.text("Unknown bundleID", isError: true))
        }
        switch target {
        case .container(let ctx):
            return .container(ctx)
        case .native(let app):
            let bundleID = app.info.bundleIdentifier
            guard let pid = resolvedPID(for: app), pid > 0 else {
                return .failure(.text("App '\(bundleID)' is not running", isError: true))
            }
            return .native(app: app, bundleID: bundleID, pid: pid)
        }
    }

    private func containerAppResult(
        _ bundleID: String,
        _ containerID: String,
        _ statusKey: String,
        _ value: Bool
    ) -> MCPToolCallResult {
        .json(.object([
            "bundleID": .string(bundleID),
            "runtime": .string("container"),
            "containerID": .string(containerID),
            statusKey: .bool(value)
        ]))
    }

    private func resolveAppTarget(
        bundleID rawBundleID: String,
        containerID: String?
    ) async -> MCPResolvedAppTarget? {
        guard let deps = dependencies else { return nil }
        let parsed = ContainerUITreeNormalizer.parseTargetSpecifier(
            bundleID: rawBundleID,
            explicitContainerID: containerID
        )
        let bundleID = parsed.bundleID
        guard !bundleID.isEmpty else { return nil }

        if let containerRef = parsed.containerID {
            let runtime = deps.containerRuntime
            runtime.reloadStoreSnapshots(reconcile: false)
            let matchedContainer = (try? runtime.manager.store.resolveContainer(containerRef))
                ?? runtime.containers.first(where: {
                    $0.id == containerRef || $0.shortID == containerRef || $0.name == containerRef
                })
            guard let container = matchedContainer else { return nil }
            let appRecord = runtime.installedApps.first(where: {
                $0.bundleIdentifier == bundleID && $0.containerID == container.id
            })
            return .container(ContainerTargetContext(
                app: appRecord,
                bundleID: bundleID,
                container: container,
                revisionKey: "\(bundleID)@\(container.id)"
            ))
        }

        if let nativeApp = findApp(bundleID: bundleID) {
            return .native(nativeApp)
        }

        let runtime = deps.containerRuntime
        runtime.reloadStoreSnapshots(reconcile: false)
        let matchingRecords = runtime.installedApps.filter { $0.bundleIdentifier == bundleID }
        guard !matchingRecords.isEmpty else { return nil }

        let ranked = matchingRecords.compactMap { record -> (MCInstalledContainerAppRecord, MCContainerRecord)? in
            guard let ctr = try? runtime.manager.store.resolveContainer(record.containerID) else { return nil }
            return (record, ctr)
        }
        let chosen = ranked.first(where: { $0.1.state == .running })
            ?? ranked.first(where: { $0.1.state == .booting || $0.1.state == .paused })
            ?? ranked.first
        guard let chosen else { return nil }
        return .container(ContainerTargetContext(
            app: chosen.0,
            bundleID: bundleID,
            container: chosen.1,
            revisionKey: "\(bundleID)@\(chosen.1.id)"
        ))
    }

    private func handleContainerAppsOp(
        op: String,
        target: ContainerTargetContext
    ) async -> MCPToolCallResult {
        guard let runtime = dependencies?.containerRuntime else {
            return .text("Container runtime unavailable", isError: true)
        }
        let bundleID = target.bundleID
        switch op {
        case "launch", "restart":
            do {
                var container = (try? runtime.manager.store.resolveContainer(target.container.id)) ?? target.container
                if op == "restart" {
                    try? await runtime.manager.appTerminate(containerRef: container.id, bundleID: bundleID)
                }
                if container.state == .paused {
                    container = try await runtime.manager.unpauseContainer(reference: container.id)
                } else if container.state != .running {
                    container = try await runtime.manager.startContainer(
                        reference: container.id,
                        mode: .gui
                    )
                }
                try await runtime.manager.appLaunch(containerRef: container.id, bundleID: bundleID)
                runtime.reloadStoreSnapshots(reconcile: false)
            } catch {
                runtime.reloadStoreSnapshots(reconcile: false)
                return .text(error.localizedDescription, isError: true)
            }
            return containerAppResult(bundleID, target.container.id, "running", true)

        case "stop":
            do {
                try await runtime.manager.appTerminate(containerRef: target.container.id, bundleID: bundleID)
                revisionStore.clear(bundleID: target.revisionKey)
                runtime.reloadStoreSnapshots(reconcile: false)
                return containerAppResult(bundleID, target.container.id, "stopped", true)
            } catch {
                return .text(error.localizedDescription, isError: true)
            }

        case "focus":
            return containerAppResult(bundleID, target.container.id, "focused", activateVPhoneHostWindow())

        default:
            return .text("Unsupported op '\(op)'", isError: true)
        }
    }

    private func activateVPhoneHostWindow() -> Bool {
        for app in NSWorkspace.shared.runningApplications where !app.isTerminated {
            let bid = app.bundleIdentifier?.lowercased() ?? ""
            let name = app.localizedName?.lowercased() ?? ""
            let execName = app.executableURL?.lastPathComponent.lowercased() ?? ""
            if bid.contains("vphone") || name.contains("vphone") || execName.contains("vphone") {
                return app.activate(options: [.activateAllWindows])
            }
        }
        return false
    }

    private func containerDaemon(for container: MCContainerRecord) throws -> any MCVPhoneDaemonControlling {
        guard let manager = dependencies?.containerRuntime.manager else {
            throw MCRuntimeError.daemonUnavailable("Container runtime manager unavailable.")
        }
        return try manager.daemonClient(for: container)
    }

    private func resolveContainerScreenSize(
        daemon: any MCVPhoneDaemonControlling
    ) async -> (width: Double, height: Double) {
        if let rawScreen = try? await daemon.deviceScreen(),
           let size = ContainerUITreeNormalizer.parseScreenPointSize(from: rawScreen) {
            return size
        }
        return (402, 874)
    }

    private func captureContainerRawTree(
        revisionKey: String,
        daemon: any MCVPhoneDaemonControlling
    ) async throws -> RawUITreeSnapshot {
        let size = await resolveContainerScreenSize(daemon: daemon)
        let treeValue = try await daemon.uiTree(nested: true, maxElements: 500)
        let normalized = ContainerUITreeNormalizer.normalizeUITree(
            bundleID: revisionKey,
            treePayload: treeValue,
            screenWidth: size.width,
            screenHeight: size.height
        )
        if AXTreeCompactor.meaningfulInteractiveCount(in: normalized.root) > 0 {
            return normalized
        }
        if let ocrValue = try? await daemon.uiOCR() {
            let ocrSnap = ContainerUITreeNormalizer.normalizeOCR(
                bundleID: revisionKey,
                ocrPayload: ocrValue,
                screenWidth: size.width,
                screenHeight: size.height
            )
            if !ocrSnap.root.children.isEmpty {
                return ocrSnap
            }
        }
        return normalized
    }

    private func handleContainerUISnapshotTool(
        args: [String: MCPJSONValue],
        target: ContainerTargetContext
    ) async -> MCPToolCallResult {
        let daemon: any MCVPhoneDaemonControlling
        do {
            daemon = try containerDaemon(for: target.container)
        } catch {
            return .text(error.localizedDescription, isError: true)
        }
        return await executeUISnapshot(args: args, bundleID: target.bundleID, revisionKey: target.revisionKey) {
            try await self.captureContainerRawTree(revisionKey: target.revisionKey, daemon: daemon)
        }
    }

    private func handleContainerActTool(
        args: [String: MCPJSONValue],
        target: ContainerTargetContext
    ) async -> MCPToolCallResult {
        let daemon: any MCVPhoneDaemonControlling
        do {
            daemon = try containerDaemon(for: target.container)
        } catch {
            return .text(error.localizedDescription, isError: true)
        }
        let screenSize = await resolveContainerScreenSize(daemon: daemon)
        let viewport = LogicalViewport(width: screenSize.width, height: screenSize.height)
        return await executeActSteps(
            args: args,
            runStep: { _, step, topLevelRev in
                try await self.executeContainerStep(
                    daemon: daemon,
                    revisionKey: target.revisionKey,
                    viewport: viewport,
                    step: step,
                    defaultRevision: topLevelRev
                )
            },
            observeTree: {
                try await self.captureContainerRawTree(revisionKey: target.revisionKey, daemon: daemon)
            }
        )
    }

    private func resolveContainerSemanticTarget(
        _ targetObj: MCPExtensionTarget,
        daemon: any MCVPhoneDaemonControlling,
        revisionKey: String,
        viewport: LogicalViewport
    ) async throws -> (point: LogicalPoint, label: String?) {
        if let asset = targetObj.asset?.trimmingCharacters(in: .whitespacesAndNewlines), !asset.isEmpty {
            if let fallback = targetObj.point {
                let pt = try CoordinateMapper.resolvePoint(
                    x: nil, y: nil, nx: fallback.x, ny: fallback.y, viewport: viewport
                )
                return (pt, targetObj.text)
            }
            throw AXBridgeError.actionFailed("Asset template targets ('\(asset)') are not supported for containers.")
        }
        if targetObj.text != nil || targetObj.near != nil || targetObj.role != nil {
            let raw = try await captureContainerRawTree(revisionKey: revisionKey, daemon: daemon)
            let compacted = AXTreeCompactor.compact(
                snapshot: raw,
                query: UISnapshotQuery(interactiveOnly: false, viewportOnly: true, maxNodes: 200),
                revision: 0
            )
            if let hit = extensionRunner.matchInNodes(
                compacted.nodes,
                viewport: viewport,
                target: targetObj,
                resolvedText: targetObj.text,
                resolvedNear: targetObj.near
            ) {
                return (hit.point, hit.label)
            }
        }
        if let point = targetObj.point {
            let pt = try CoordinateMapper.resolvePoint(x: nil, y: nil, nx: point.x, ny: point.y, viewport: viewport)
            return (pt, targetObj.text)
        }
        let summary = targetObj.text ?? targetObj.near ?? targetObj.role ?? "target"
        throw AXBridgeError.actionFailed("Could not locate container screen target '\(summary)'")
    }

    private func resolveContainerStartPoint(
        daemon: any MCVPhoneDaemonControlling,
        revisionKey: String,
        viewport: LogicalViewport,
        step: [String: MCPJSONValue],
        defaultRevision: Int?
    ) async throws -> (point: LogicalPoint, ref: String?, label: String?) {
        if let rawTarget = step["target"],
           let targetObj = decodeJSONValue(MCPExtensionTarget.self, from: rawTarget) {
            let hit = try await resolveContainerSemanticTarget(
                targetObj,
                daemon: daemon,
                revisionKey: revisionKey,
                viewport: viewport
            )
            return (hit.point, nil, hit.label)
        }
        if let ref = step.string("ref") {
            let expectedRev = step.int("rev") ?? defaultRevision
            let node = try resolveRefNode(bundleID: revisionKey, ref: ref, expectedRevision: expectedRev)
            let pt = try CoordinateMapper.centerPoint(of: node.frame, viewport: viewport)
            return (pt, node.ref, node.label)
        }
        let pt = try CoordinateMapper.resolvePoint(
            x: step.double("x"),
            y: step.double("y"),
            nx: step.double("nx"),
            ny: step.double("ny"),
            viewport: viewport
        )
        return (pt, nil, nil)
    }

    private func executeContainerStep(
        daemon: any MCVPhoneDaemonControlling,
        revisionKey: String,
        viewport: LogicalViewport,
        step: [String: MCPJSONValue],
        defaultRevision: Int?
    ) async throws -> String {
        guard let rawAction = step.string("action") else {
            throw AXBridgeError.actionFailed("Missing 'action' in container step")
        }
        let action = normalizeActionName(rawAction)

        if let handled = try await handleKeyOrClipboardAction(action, step: step, target: .container(daemon)) {
            return handled
        }

        let hasExplicitLocation = step.string("ref") != nil
            || step["target"] != nil
            || step.double("x") != nil
            || step.double("y") != nil
            || step.double("nx") != nil
            || step.double("ny") != nil

        switch action {
        case "tap":
            let resolved = try await resolveContainerStartPoint(
                daemon: daemon, revisionKey: revisionKey, viewport: viewport, step: step,
                defaultRevision: defaultRevision
            )
            _ = try await daemon.inputTap(x: resolved.point.x, y: resolved.point.y)
            return resolved.ref.map { "tap[\($0)]" }
                ?? "tap@(\(Int(resolved.point.x.rounded())),\(Int(resolved.point.y.rounded())))"

        case "long_press":
            let resolved = try await resolveContainerStartPoint(
                daemon: daemon, revisionKey: revisionKey, viewport: viewport, step: step,
                defaultRevision: defaultRevision
            )
            let durationSec = Double(max(200, min(10_000, step.int("durationMs") ?? 800))) / 1000.0
            _ = try await daemon.inputLongPress(x: resolved.point.x, y: resolved.point.y, durationSeconds: durationSec)
            return resolved.ref.map { "long_press[\($0)]" }
                ?? "long_press@(\(Int(resolved.point.x.rounded())),\(Int(resolved.point.y.rounded())))"

        case "input":
            var refLabel: String?
            if hasExplicitLocation {
                let resolved = try await resolveContainerStartPoint(
                    daemon: daemon, revisionKey: revisionKey, viewport: viewport, step: step,
                    defaultRevision: defaultRevision
                )
                refLabel = resolved.ref
                _ = try await daemon.inputTap(x: resolved.point.x, y: resolved.point.y)
                try? await Task.sleep(nanoseconds: 120_000_000)
            }
            if step.bool("clear") == true {
                let selectAll = ContainerUITreeNormalizer.buildKeyCommand(key: "a", modifiers: ["cmd"])
                _ = try await daemon.rpc(method: selectAll.method, params: selectAll.params)
                let delKey = ContainerUITreeNormalizer.buildKeyCommand(key: "backspace", modifiers: [])
                _ = try await daemon.rpc(method: delKey.method, params: delKey.params)
            }
            let text = step.string("text") ?? ""
            if !text.isEmpty {
                if ContainerUITreeNormalizer.shouldUsePaste(for: text) {
                    _ = try await daemon.inputPaste(text: text)
                } else {
                    _ = try await daemon.inputType(text: text)
                }
            }
            return refLabel.map { "input[\($0)]" } ?? "input(\(text.count) chars)"

        case "swipe", "drag":
            let resolved = try await resolveContainerStartPoint(
                daemon: daemon, revisionKey: revisionKey, viewport: viewport, step: step,
                defaultRevision: defaultRevision
            )
            let endPoint = try CoordinateMapper.resolvePoint(
                x: step.double("toX"),
                y: step.double("toY"),
                nx: step.double("toNx"),
                ny: step.double("toNy"),
                viewport: viewport
            )
            let durationSec = Double(max(100, min(10_000, step.int("durationMs") ?? 300))) / 1000.0
            _ = try await daemon.inputSwipe(
                from: (resolved.point.x, resolved.point.y),
                to: (endPoint.x, endPoint.y),
                seconds: durationSec
            )
            return "\(action)@(\(Int(resolved.point.x.rounded())),\(Int(resolved.point.y.rounded())))"

        default:
            throw AXBridgeError.actionFailed("Unsupported container action '\(action)'")
        }
    }

    private func handleContainerWaitTool(
        args: [String: MCPJSONValue],
        condition: String,
        target: ContainerTargetContext
    ) async -> MCPToolCallResult {
        if condition == "networkMatch" {
            return .text("networkMatch is currently supported only for native apps.", isError: true)
        }
        return await runWaitLoop(
            args: args,
            condition: condition,
            revisionKey: target.revisionKey
        ) { spec, observe, stability in
            let freshContainer = (try? self.dependencies?.containerRuntime.manager.store
                .resolveContainer(target.container.id)) ?? target.container
            guard let daemon = try? self.containerDaemon(for: freshContainer) else {
                return nil
            }
            if condition == "appReady" {
                let healthy = (try? await daemon.health()) ?? false
                if healthy {
                    let fg = try? await daemon.foregroundApp()
                    let fgObj = fg?.objectValue
                    let fgBid = fgObj?.string("bundle_id") ?? fgObj?.string("bundleIdentifier")
                    if fgBid == target.bundleID {
                        return .text("wait satisfied: appReady container=\(freshContainer.shortID)")
                    }
                }
                return nil
            }
            guard let raw = try? await self.captureContainerRawTree(
                revisionKey: target.revisionKey,
                daemon: daemon
            ) else {
                return nil
            }
            return self.evaluateRawTreeWait(raw: raw, spec: spec, observe: observe, stability: &stability)
        }
    }

    private func handleContainerScreenshotTool(
        args: [String: MCPJSONValue],
        target: ContainerTargetContext
    ) async -> MCPToolCallResult {
        let daemon: any MCVPhoneDaemonControlling
        do {
            daemon = try containerDaemon(for: target.container)
        } catch {
            return .text(error.localizedDescription, isError: true)
        }

        let screenSize = await resolveContainerScreenSize(daemon: daemon)
        let viewport = LogicalViewport(width: screenSize.width, height: screenSize.height)
        let parsedRequest: ParsedScreenshotRequest
        switch parseScreenshotRequest(
            args: args,
            revisionKey: target.revisionKey,
            clampQualityAndValidateFormat: true,
            viewportProvider: { viewport }
        ) {
        case .success(let req):
            parsedRequest = req
        case .failure(let msg):
            return .text(msg, isError: true)
        }

        let guestRegion: MCGuestScreenRegion? = parsedRequest.clipRect.flatMap { rect in
            ContainerUITreeNormalizer.clampRegion(rect, screenWidth: screenSize.width, screenHeight: screenSize.height)
                .map { MCGuestScreenRegion(x: $0.x, y: $0.y, width: $0.width, height: $0.height) }
        }

        do {
            let mcpShot = try await daemon.screenScreenshot(
                maxDimension: parsedRequest.maxDim,
                quality: parsedRequest.quality,
                region: guestRegion
            )
            guard let parsed = ContainerUITreeNormalizer.parseScreenshotPayload(mcpShot) else {
                return .text("Invalid container screenshot response", isError: true)
            }

            let scopedOverlays = Self.prepareContainerOverlayNodes(parsedRequest.overlayNodes, region: guestRegion)
            let guestIsPNG = parsed.mimeType.lowercased().contains("png")
            let formatMismatch = (parsedRequest.format == "png" && !guestIsPNG)
                || (parsedRequest.format == "jpeg" && guestIsPNG)
            let needsHostProcessing = parsedRequest.drawGrid || !scopedOverlays.isEmpty || formatMismatch
            if !needsHostProcessing {
                let meta = "screenshot container=\(target.container.shortID) "
                    + "px=\(parsed.pixelWidth)x\(parsed.pixelHeight)"
                return screenshotResult(meta: meta, base64Data: parsed.base64Data, mimeType: parsed.mimeType)
            }

            guard let rawData = Data(base64Encoded: parsed.base64Data) else {
                return .text("Malformed base64 screenshot payload", isError: true)
            }
            let logicalW: Double
            let logicalH: Double
            if let guestRegion {
                logicalW = guestRegion.width
                logicalH = guestRegion.height
            } else {
                logicalW = parsed.pointWidth > 0 ? parsed.pointWidth : screenSize.width
                logicalH = parsed.pointHeight > 0 ? parsed.pointHeight : screenSize.height
            }
            let options = ScreenshotCaptureOptions(
                clipRect: nil,
                maxDim: parsedRequest.maxDim,
                format: parsedRequest.format,
                quality: parsedRequest.quality,
                overlayNodes: scopedOverlays,
                drawGrid: parsedRequest.drawGrid,
                targetViewport: CGSize(width: logicalW, height: logicalH)
            )
            let encoded = try await AXAccessibilityEngine.annotateImageData(
                rawData,
                logicalSize: CGSize(width: logicalW, height: logicalH),
                options: options
            )
            let meta = "screenshot container=\(target.container.shortID) "
                + "px=\(encoded.pixelWidth)x\(encoded.pixelHeight)"
            return screenshotResult(meta: meta, base64Data: encoded.base64Data, mimeType: encoded.mimeType)
        } catch {
            return .text(error.localizedDescription, isError: true)
        }
    }

    private nonisolated static func prepareContainerOverlayNodes(
        _ nodes: [CompactedUINode],
        region: MCGuestScreenRegion?
    ) -> [CompactedUINode] {
        guard let region else { return nodes }
        let regionMaxX = region.x + region.width
        let regionMaxY = region.y + region.height
        return nodes.compactMap { node -> CompactedUINode? in
            let nodeMaxX = node.frame.x + node.frame.width
            let nodeMaxY = node.frame.y + node.frame.height
            guard nodeMaxX > region.x, node.frame.x < regionMaxX,
                  nodeMaxY > region.y, node.frame.y < regionMaxY else {
                return nil
            }
            let shifted = UITreeRect(
                x: max(0, node.frame.x - region.x),
                y: max(0, node.frame.y - region.y),
                width: min(region.width, nodeMaxX - region.x) - max(0, node.frame.x - region.x),
                height: min(region.height, nodeMaxY - region.y) - max(0, node.frame.y - region.y)
            )
            guard shifted.width >= 1, shifted.height >= 1 else { return nil }
            return CompactedUINode(
                ref: node.ref,
                rawID: node.rawID,
                role: node.role,
                label: node.label,
                value: node.value,
                identifier: node.identifier,
                enabled: node.enabled,
                selected: node.selected,
                focused: node.focused,
                frame: shifted,
                actions: node.actions,
                source: node.source,
                depth: node.depth,
                semanticKey: node.semanticKey,
                lineText: node.lineText
            )
        }
    }

    private func handleContainerDiagnosticsTool(
        args: [String: MCPJSONValue],
        target: ContainerTargetContext
    ) async -> MCPToolCallResult {
        let bundleID = target.bundleID
        let requested = Set(args.stringArray("sections") ?? ["runtime", "logs", "crash"])
        let freshContainer = (try? dependencies?.containerRuntime.manager.store
            .resolveContainer(target.container.id)) ?? target.container
        var payload: [String: MCPJSONValue] = [
            "bundleID": .string(bundleID),
            "engine": .string("vphone"),
            "containerID": .string(freshContainer.id)
        ]

        let daemon = try? containerDaemon(for: freshContainer)
        if requested.contains("runtime") {
            let healthy: Bool
            if let daemon {
                healthy = (try? await daemon.health()) ?? false
            } else {
                healthy = false
            }
            let foregroundApp: MCPJSONValue
            if let daemon, let fg = try? await daemon.foregroundApp() {
                foregroundApp = fg
            } else {
                foregroundApp = .null
            }
            payload["runtime"] = .object([
                "engine": .string("vphone"),
                "containerID": .string(freshContainer.id),
                "containerName": .string(freshContainer.name),
                "containerState": .string(freshContainer.state.rawValue),
                "mode": .string(freshContainer.mode.rawValue),
                "vphonedHealthy": .bool(healthy),
                "foregroundApp": foregroundApp
            ])
        }

        if requested.contains("logs"), let daemon {
            let limit = max(10, min(400, args.int("logLines") ?? 80))
            let filter = args.string("logFilter")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if let syslogText = try? await daemon.syslog(seconds: 10) {
                let redactedLines = Self.filterAndRedactContainerSyslog(
                    syslogText,
                    targetApp: (bundleID: bundleID, name: target.app?.name ?? bundleID),
                    userFilter: filter,
                    options: (allowSensitiveHeaders: preferences.allowSensitiveHeaders, limit: limit)
                )
                payload["logs"] = .array(redactedLines.map { .string($0) })
            }
        }

        if requested.contains("crash"), let daemon {
            if let crashes = try? await daemon.crashes(bundleID: bundleID) {
                payload["crash"] = Self.redactAndBoundContainerCrashes(
                    crashes,
                    allowSensitiveHeaders: preferences.allowSensitiveHeaders
                )
            }
        }

        return .json(.object(payload))
    }

    private nonisolated static func sanitizeLogLine(
        _ line: String,
        allowSensitiveHeaders: Bool,
        placeholder: String
    ) -> String {
        let safeLine = (!allowSensitiveHeaders && MCPDiagnosticsFilter.isRedactedLogLine(line))
            ? placeholder
            : line
        return safeLine.count <= 1_024 ? safeLine : String(safeLine.prefix(1_024))
    }

    private nonisolated static func filterAndRedactContainerSyslog(
        _ syslogText: String,
        targetApp: (bundleID: String, name: String),
        userFilter: String,
        options: (allowSensitiveHeaders: Bool, limit: Int)
    ) -> [String] {
        let matched = MCPDiagnosticsFilter.filterScopedLogLines(
            rawLog: syslogText,
            bundleID: targetApp.bundleID,
            appName: targetApp.name,
            userFilter: userFilter.isEmpty ? nil : userFilter,
            limit: options.limit
        )
        return matched.map {
            sanitizeLogLine(
                $0,
                allowSensitiveHeaders: options.allowSensitiveHeaders,
                placeholder: "[redacted sensitive log line]"
            )
        }
    }

    private nonisolated static func redactAndBoundContainerCrashes(
        _ rawCrashes: MCPJSONValue,
        allowSensitiveHeaders: Bool
    ) -> MCPJSONValue {
        func sanitizeValue(_ value: MCPJSONValue) -> MCPJSONValue {
            switch value {
            case let .string(text):
                let safeLines = text.split(separator: "\n", omittingEmptySubsequences: false).map {
                    sanitizeLogLine(
                        String($0),
                        allowSensitiveHeaders: allowSensitiveHeaders,
                        placeholder: "[redacted sensitive line]"
                    )
                }
                let joined = safeLines.joined(separator: "\n")
                return .string(joined.count <= 8_192 ? joined : String(joined.prefix(8_192)))
            case let .array(items):
                return .array(items.prefix(10).map { sanitizeValue($0) })
            case let .object(dict):
                return .object(dict.mapValues { sanitizeValue($0) })
            default:
                return value
            }
        }

        let sanitized = sanitizeValue(rawCrashes)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if let data = try? encoder.encode(sanitized), data.count > 65_536 {
            if case let .array(items) = sanitized {
                var bounded: [MCPJSONValue] = []
                var runningBytes = 2
                for item in items {
                    let itemBytes = (try? encoder.encode(item).count) ?? 4_096
                    if runningBytes + itemBytes + 1 > 65_536 { break }
                    bounded.append(item)
                    runningBytes += itemBytes + 1
                }
                return .array(bounded)
            }
            return .object(["truncated": .bool(true), "reason": .string("Crash payload exceeded 64 KiB budget")])
        }
        return sanitized
    }

    @concurrent
    private nonisolated static func buildHARDataOffMainActor(
        captureStore: TrafficCaptureStore?,
        fallbackEntries: [MITMCaptureEntry],
        redactSensitive: Bool
    ) async throws -> Data {
        if let captureStore {
            return try captureStore.exportHAR(redactSensitive: redactSensitive)
        }
        return try HARExporter.export(entries: fallbackEntries, redactSensitive: redactSensitive)
    }

    @concurrent
    private nonisolated static func buildNetworkDetailPayload(
        entry: MITMCaptureEntry,
        allowSecrets: Bool,
        maxBodyBytes: Int,
        jsonPath: String?,
        grep: String?
    ) async -> [String: MCPJSONValue] {
        let reqHeaders = HeaderRedactor.redact(headers: entry.requestHeaders, allowSensitiveHeaders: allowSecrets)
        let respHeaders = HeaderRedactor.redact(headers: entry.responseHeaders, allowSensitiveHeaders: allowSecrets)
        let safeURL = HeaderRedactor.redactURL(entry.urlString, allowSensitiveHeaders: allowSecrets)
        let reqBody = BodyExtractor.extract(
            rawData: entry.requestBody,
            headers: entry.requestHeaders,
            maxBodyBytes: maxBodyBytes,
            jsonPath: jsonPath,
            grep: grep,
            redactSensitive: !allowSecrets
        )
        let respBody = BodyExtractor.extract(
            rawData: entry.responseBody,
            headers: entry.responseHeaders,
            maxBodyBytes: maxBodyBytes,
            jsonPath: jsonPath,
            grep: grep,
            redactSensitive: !allowSecrets
        )
        let queryParams: [MCPJSONValue] = MITMQueryParser.queryItems(for: safeURL).map { item in
            .object(["name": .string(item.name), "value": .string(item.value)])
        }
        let appliedMutations: [MCPJSONValue] = entry.appliedMutations.map { mut in
            let safeSummary = allowSecrets
                ? mut.summary
                : HeaderRedactor.redactInlineTokens(
                    in: HeaderRedactor.redactURL(mut.summary, allowSensitiveHeaders: false)
                )
            let finalSummary = (!allowSecrets && mut.actionType == "replaceBody")
                ? "Body replace [redacted]"
                : safeSummary
            return .object([
                "ruleID": .string(mut.ruleID.uuidString),
                "ruleName": .string(mut.ruleName),
                "phase": .string(mut.phase),
                "actionType": .string(mut.actionType),
                "summary": .string(finalSummary)
            ])
        }
        let origReqHeaders: MCPJSONValue = entry.originalRequestHeaders.map { raw in
            .object(HeaderRedactor.redact(headers: raw, allowSensitiveHeaders: allowSecrets)
                .mapValues { .string($0) })
        } ?? .null
        let origRespHeaders: MCPJSONValue = entry.originalResponseHeaders.map { raw in
            .object(HeaderRedactor.redact(headers: raw, allowSensitiveHeaders: allowSecrets)
                .mapValues { .string($0) })
        } ?? .null
        return [
            "id": .string(entry.id.uuidString),
            "method": .string(entry.method),
            "url": .string(safeURL),
            "status": entry.statusCode.map { .int($0) } ?? .null,
            "disposition": .string(entry.disposition.rawValue),
            "durationMs": .double(entry.durationMs),
            "sensitiveRedacted": .bool(!allowSecrets),
            "matchedRule": entry.matchedRule.map { .string($0) } ?? .null,
            "matchedRuleIndex": entry.matchedRuleIndex.map { .int($0) } ?? .null,
            "isReplayed": .bool(entry.isReplayed),
            "isWebSocket": .bool(entry.isWebSocket),
            "queryParams": .array(queryParams),
            "appliedMutations": .array(appliedMutations),
            "requestHeaders": .object(reqHeaders.mapValues { .string($0) }),
            "responseHeaders": .object(respHeaders.mapValues { .string($0) }),
            "originalRequestHeaders": origReqHeaders,
            "originalResponseHeaders": origRespHeaders,
            "requestBody": reqBody.map { .string($0.text) } ?? .null,
            "responseBody": respBody.map { .string($0.text) } ?? .null,
            "error": entry.errorDescription.map { .string($0) } ?? .null
        ]
    }
}

private extension UITreeNode {
    func replacingChildren(_ newChildren: [UITreeNode]) -> UITreeNode {
        UITreeNode(
            id: id,
            role: role,
            subrole: subrole,
            label: label,
            value: value,
            hint: hint,
            identifier: identifier,
            enabled: enabled,
            selected: selected,
            focused: focused,
            hidden: hidden,
            alpha: alpha,
            frame: frame,
            actions: actions,
            isInteractive: isInteractive,
            isListContainer: isListContainer,
            isCanvas: isCanvas,
            children: newChildren
        )
    }
}
