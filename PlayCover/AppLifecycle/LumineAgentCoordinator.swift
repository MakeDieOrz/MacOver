//
//  LumineAgentCoordinator.swift
//  PlayCover
//
//  Host-side coordinator owning the Lumine 2 5 Hz visual observation,
//  policy enforcement, SHM synthetic input, takeover monitor, and lifecycle.
//

import AppKit
import CoreGraphics
import Foundation
import Observation
import PlayCoverCore
import PlayCoverKeymapping
import PlayCoverLumine
import PlayCoverMCP

nonisolated enum LumineSessionState: Equatable, Sendable {
    case idle
    case starting
    case running
    case paused(String)
    case stopping
    case error(String)

    var isRunning: Bool {
        switch self {
        case .starting, .running:
            return true
        case .idle, .paused, .stopping, .error:
            return false
        }
    }

    var slug: String {
        switch self {
        case .idle:
            return "idle"
        case .starting:
            return "starting"
        case .running:
            return "running"
        case .paused:
            return "paused"
        case .stopping:
            return "stopping"
        case .error:
            return "error"
        }
    }
}

nonisolated enum LumineCoordinatorError: Error, LocalizedError, Equatable, Sendable {
    case vphoneNotSupported(String)
    case appNotFound(String)
    case appNotRunning(String)
    case endpointNotFound(String)
    case alreadyRunning

    var errorDescription: String? {
        switch self {
        case .vphoneNotSupported(let id):
            return "Lumine 2 targets native Mac Catalyst applications only; vphone container '\(id)' is excluded."
        case .appNotFound(let id):
            return "No installed native application found with bundle identifier '\(id)'."
        case .appNotRunning(let id):
            return "Application '\(id)' must be running before starting Lumine 2."
        case .endpointNotFound(let id):
            return "Lumine inference endpoint '\(id)' was not found."
        case .alreadyRunning:
            return "A Lumine 2 session is already active."
        }
    }
}

nonisolated private final class LumineAbortGate: @unchecked Sendable {
    private let lock = NSLock()
    private var aborted = false
    private weak var shmClient: LuminePlayToolsSHMClient?

    var isAborted: Bool {
        lock.withLock { aborted }
    }

    func arm(shmClient: LuminePlayToolsSHMClient?) {
        lock.withLock {
            aborted = false
            self.shmClient = shmClient
        }
    }

    func tripAndReleaseImmediately() {
        let client: LuminePlayToolsSHMClient? = lock.withLock {
            aborted = true
            return shmClient
        }
        client?.releaseAllInputsSync()
    }

    func disarm() {
        lock.withLock {
            aborted = true
            shmClient = nil
        }
    }
}

@MainActor
@Observable
final class LumineAgentCoordinator {
    static let endpointsDefaultsKey = "lumine.endpoints.v1"
    static let selectedEndpointDefaultsKey = "lumine.selectedEndpointID.v1"
    static let selectedTemplateDefaultsKey = "lumine.selectedTemplateID.v1"
    static let runtimeChannelDefaultsKey = "Lumine.RuntimeChannel.v1"
    static let localRuntimeEndpointID = "local-mlx"

    @ObservationIgnored weak var dependencies: PlayCoverDependencies?
    @ObservationIgnored private let userDefaults: UserDefaults
    @ObservationIgnored private let secretStore: any LumineSecretStoring
    @ObservationIgnored private let consentStore: LuminePrivacyConsentStore
    @ObservationIgnored private let runtimeManager: LumineExternalRuntimeManager
    @ObservationIgnored private let restartTracker = LumineRestartBackoffTracker()
    @ObservationIgnored private let capture = LumineSCStreamCapture()
    @ObservationIgnored private let takeoverMonitor = LumineHumanTakeoverMonitor()
    @ObservationIgnored private let abortGate = LumineAbortGate()

    @ObservationIgnored private var loopTask: Task<Void, Never>?
    @ObservationIgnored private var heartbeatTask: Task<Void, Never>?
    @ObservationIgnored private var managedProcess: LumineManagedProcess?
    @ObservationIgnored private var activeSHMClient: LuminePlayToolsSHMClient?
    @ObservationIgnored private var activeWireClient: LumineWireClient?
    @ObservationIgnored private var activeEvalRecorder: LumineEvalRecorder?
    @ObservationIgnored private var lastObservedGuardGeneration: UInt64 = 0

    private(set) var sessionState: LumineSessionState = .idle
    private(set) var endpoints: [LumineEndpoint] = []
    var selectedEndpointID: String {
        didSet {
            userDefaults.set(selectedEndpointID, forKey: Self.selectedEndpointDefaultsKey)
        }
    }
    var selectedTemplateID: String {
        didSet {
            userDefaults.set(selectedTemplateID, forKey: Self.selectedTemplateDefaultsKey)
        }
    }
    var currentInstruction: String = ""
    var evalRecordingEnabled: Bool = false

    private(set) var activeBundleID: String?
    private(set) var activePID: pid_t = 0
    private(set) var guestMode: LumineControlMode = .off
    private(set) var paymentGuardAlert: String?
    private(set) var turnCount: Int = 0
    private(set) var lastLatencyMs: Double?
    private(set) var lastFrameDelta: Double = 0
    private(set) var lastThought: String?
    private(set) var lastSlicesSummary: String = ""
    private(set) var lastEvalDirectory: URL?
    private(set) var screenRecordingGranted: Bool = false
    private(set) var inputMonitoringGranted: Bool = false
    private(set) var runtimeInstallInfo: LumineRuntimeInstallInfo?
    private(set) var isInstallingRuntime: Bool = false
    private(set) var runtimeInstallMessage: String?
    var selectedRuntimeChannel: LumineRuntimeChannel {
        didSet {
            userDefaults.set(selectedRuntimeChannel.rawValue, forKey: Self.runtimeChannelDefaultsKey)
        }
    }
    private(set) var recentEvents: [String] = []

    var runtimeTrustStore: LuminePinnedTrustStore {
        runtimeManager.trustStore
    }

    var isRunning: Bool {
        sessionState.isRunning
    }

    init(
        userDefaults: UserDefaults = .standard,
        secretStore: any LumineSecretStoring = LumineKeychainStore(),
        consentStore: LuminePrivacyConsentStore? = nil,
        runtimeRootURL: URL? = nil,
        modelsRootURL: URL? = nil
    ) {
        self.userDefaults = userDefaults
        self.secretStore = secretStore
        self.consentStore = consentStore ?? LuminePrivacyConsentStore(userDefaults: userDefaults)
        self.runtimeManager = LumineExternalRuntimeManager(
            runtimeRootURL: runtimeRootURL,
            modelsRootURL: modelsRootURL,
            trustStore: .production
        )

        let rawChannel = userDefaults.string(forKey: Self.runtimeChannelDefaultsKey) ?? ""
        self.selectedRuntimeChannel = LumineRuntimeChannel(rawValue: rawChannel) ?? .stable
        self.selectedEndpointID = userDefaults.string(forKey: Self.selectedEndpointDefaultsKey)
            ?? Self.localRuntimeEndpointID
        self.selectedTemplateID = userDefaults.string(forKey: Self.selectedTemplateDefaultsKey)
            ?? "generic-action-rpg"

        loadPersistedEndpoints()
        if !endpoints.contains(where: { $0.id == selectedEndpointID }) {
            self.selectedEndpointID = endpoints.first?.id ?? Self.localRuntimeEndpointID
        }
        refreshEnvironmentStatus()
    }

    @discardableResult
    func installLocalRuntime(
        channel: LumineRuntimeChannel? = nil,
        customIndexURL: URL? = nil
    ) async throws -> LumineRuntimeInstallInfo {
        guard !isInstallingRuntime else {
            throw LumineRuntimeInstallError.runtimeCheckFailed("Lumine runtime installation already in progress.")
        }
        let targetChannel = channel ?? selectedRuntimeChannel
        isInstallingRuntime = true
        runtimeInstallMessage = nil
        defer { isInstallingRuntime = false }
        do {
            let options = LumineExternalRuntimeManager.SignedIndexInstallOptions(
                channel: targetChannel,
                indexURL: customIndexURL
            )
            let installed = try await runtimeManager.installFromSignedIndex(options: options)
            runtimeInstallInfo = installed
            runtimeInstallMessage = "Installed Lumine \(installed.version)"
            appendEvent("Installed verified Lumine runtime \(installed.version) (\(targetChannel.rawValue))")
            return installed
        } catch {
            runtimeInstallMessage = error.localizedDescription
            appendEvent("Runtime install failed: \(error.localizedDescription)")
            throw error
        }
    }

    nonisolated static func isVPhoneBundleIdentifier(_ bundleID: String) -> Bool {
        let lower = bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower.contains("vphone")
    }

    nonisolated static func takeoverMonitorMode(usesSHMExecutor: Bool) -> LumineTakeoverMonitorMode {
        usesSHMExecutor ? .emergencyStopOnly : .fullHumanTakeover
    }

    var selectedEndpoint: LumineEndpoint? {
        endpoints.first(where: { $0.id == selectedEndpointID })
    }

    func refreshEnvironmentStatus() {
        screenRecordingGranted = LumineSCStreamCapture.hasScreenRecordingPermission()
        inputMonitoringGranted = LumineHumanTakeoverMonitor.hasInputMonitoringPermission()
        runtimeInstallInfo = try? runtimeManager.resolveCurrentRuntime()
    }

    func requestScreenRecordingPermission() {
        screenRecordingGranted = LumineSCStreamCapture.requestScreenRecordingPermission()
    }

    func requestInputMonitoringPermission() {
        inputMonitoringGranted = LumineHumanTakeoverMonitor.requestInputMonitoringPermission()
    }

    func hasRemoteConsent(for endpoint: LumineEndpoint) -> Bool {
        consentStore.hasConsent(for: endpoint)
    }

    func setRemoteConsent(_ granted: Bool, for endpoint: LumineEndpoint) {
        if granted {
            consentStore.grantConsent(for: endpoint)
        } else {
            consentStore.revokeConsent(for: endpoint)
        }
        appendEvent("Remote consent \(granted ? "granted" : "revoked") for \(endpoint.displayName)")
    }

    func saveEndpoint(_ endpoint: LumineEndpoint, bearerToken: String?) throws {
        try LumineEndpointSecurityPolicy.validate(endpoint: endpoint)
        var updated = endpoints.filter { $0.id != endpoint.id }
        updated.append(endpoint)
        endpoints = updated
        persistEndpoints()
        selectedEndpointID = endpoint.id
        if let token = bearerToken?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty {
            try secretStore.saveToken(token, forAccount: endpoint.fingerprint)
        }
        appendEvent("Saved endpoint '\(endpoint.displayName)'")
    }

    func removeEndpoint(id: String) {
        guard id != Self.localRuntimeEndpointID else { return }
        if let existing = endpoints.first(where: { $0.id == id }) {
            try? secretStore.deleteToken(forAccount: existing.fingerprint)
            consentStore.revokeConsent(for: existing)
        }
        endpoints.removeAll { $0.id == id }
        persistEndpoints()
        if selectedEndpointID == id {
            selectedEndpointID = endpoints.first?.id ?? Self.localRuntimeEndpointID
        }
    }

    func hasStoredToken(for endpoint: LumineEndpoint) -> Bool {
        guard let token = try? secretStore.loadToken(forAccount: endpoint.fingerprint) else {
            return false
        }
        return !token.isEmpty
    }

    func startSession(
        bundleID: String,
        endpointID: String? = nil,
        templateID: String? = nil,
        instruction: String? = nil
    ) async throws {
        guard !sessionState.isRunning else {
            throw LumineCoordinatorError.alreadyRunning
        }

        let trimmedBundleID = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        if Self.isVPhoneBundleIdentifier(trimmedBundleID) {
            throw LumineCoordinatorError.vphoneNotSupported(trimmedBundleID)
        }
        if let containerRuntime = dependencies?.containerRuntime,
           containerRuntime.installedApps.contains(where: { $0.bundleIdentifier == trimmedBundleID }),
           dependencies?.appsVM.apps.contains(where: { $0.info.bundleIdentifier == trimmedBundleID }) != true {
            throw LumineCoordinatorError.vphoneNotSupported(trimmedBundleID)
        }

        let chosenEndpointID = endpointID ?? selectedEndpointID
        guard let configuredEndpoint = endpoints.first(where: { $0.id == chosenEndpointID }) else {
            throw LumineCoordinatorError.endpointNotFound(chosenEndpointID)
        }

        try LumineEndpointSecurityPolicy.validate(endpoint: configuredEndpoint)
        if consentStore.requiresConsent(for: configuredEndpoint) {
            throw LumineWireError.privacyConsentRequired(configuredEndpoint.fingerprint)
        }

        guard let app = dependencies?.appsVM.apps.first(where: { $0.info.bundleIdentifier == trimmedBundleID }) else {
            throw LumineCoordinatorError.appNotFound(trimmedBundleID)
        }
        guard let pid = resolvedRunningPID(for: app), pid > 0 else {
            throw LumineCoordinatorError.appNotRunning(trimmedBundleID)
        }

        let chosenTemplateID = templateID ?? selectedTemplateID
        let template = LuminePromptCatalog.template(withID: chosenTemplateID)
        let effectiveInstruction = instruction ?? currentInstruction
        let keymap = loadActiveKeymap(for: app)
        let renderedPrompt = LuminePromptCatalog.renderSystemPrompt(
            template: template,
            keymap: keymap,
            instruction: effectiveInstruction
        )

        sessionState = .starting
        paymentGuardAlert = nil
        lastThought = nil
        lastSlicesSummary = ""
        turnCount = 0
        lastLatencyMs = nil
        lastObservedGuardGeneration = 0
        activeBundleID = trimmedBundleID
        activePID = pid

        do {
            let resolvedClientAndProcess = try await prepareWireClient(for: configuredEndpoint)
            let wireClient = resolvedClientAndProcess.client
            managedProcess = resolvedClientAndProcess.process

            let shmClient = LuminePlayToolsSHMClient(bundleID: trimmedBundleID)
            try shmClient.openAndInitialize()
            try shmClient.setAgentActive(true)
            activeSHMClient = shmClient
            activeWireClient = wireClient

            _ = try await wireClient.reset()
            let promptSession = LumineSystemPromptSession()
            promptSession.startOrVerifySession(renderedPrompt: renderedPrompt)

            try await capture.start(pid: pid)
            abortGate.arm(shmClient: shmClient)

            heartbeatTask?.cancel()
            heartbeatTask = Task.detached(priority: .userInitiated) { [abortGate] in
                while !Task.isCancelled && !abortGate.isAborted {
                    _ = shmClient.sendHeartbeat()
                    try? await Task.sleep(for: .milliseconds(200))
                }
            }

            let monitorMode = Self.takeoverMonitorMode(usesSHMExecutor: true)
            try takeoverMonitor.start(mode: monitorMode) { [weak self] reason in
                // Triggered directly on background CGEventTap thread for < 1 ms SHM release.
                self?.abortGate.tripAndReleaseImmediately()
                Task { @MainActor [weak self] in
                    self?.handleTakeover(reason: reason)
                }
            }

            if evalRecordingEnabled {
                let evalDir = makeEvalSessionDirectory(bundleID: trimmedBundleID)
                activeEvalRecorder = try LumineEvalRecorder(
                    sessionDirectory: evalDir,
                    bundleID: trimmedBundleID,
                    templateID: template.id
                )
                lastEvalDirectory = evalDir
            } else {
                activeEvalRecorder = nil
            }

            sessionState = .running
            appendEvent("Started Lumine 2 on \(trimmedBundleID) via \(configuredEndpoint.displayName)")

            let framePreset: LumineFramePreset = configuredEndpoint.isRemoteNetworkEndpoint
                ? .remote720p
                : .local544p

            loopTask = Task { [weak self] in
                await self?.runControlLoop(ControlLoopConfig(
                    wireClient: wireClient,
                    shmClient: shmClient,
                    renderedPrompt: renderedPrompt,
                    modelName: configuredEndpoint.modelName,
                    framePreset: framePreset,
                    promptSession: promptSession
                ))
            }
        } catch {
            await cleanupActiveSession(finalState: .error(error.localizedDescription))
            appendEvent("Start failed: \(error.localizedDescription)")
            throw error
        }
    }

    func pauseSession(reason: String) async {
        guard sessionState.isRunning else { return }
        await cleanupActiveSession(finalState: .paused(reason))
        appendEvent("Paused: \(reason)")
    }

    func stopSession(reason: String = "Stopped by user") async {
        guard sessionState != .idle else { return }
        await cleanupActiveSession(finalState: .idle)
        appendEvent("Stopped: \(reason)")
    }

    func prepareForHostTermination() {
        abortGate.tripAndReleaseImmediately()
        takeoverMonitor.stop()
        heartbeatTask?.cancel()
        heartbeatTask = nil
        loopTask?.cancel()
        loopTask = nil
        activeSHMClient?.releaseAllInputsSync()
        _ = managedProcess?.stopGracefully(waitSeconds: 1.5)
        managedProcess = nil
        activeSHMClient = nil
        activeWireClient = nil
        sessionState = .idle
    }

    func statusSnapshot() -> [String: MCPJSONValue] {
        var obj: [String: MCPJSONValue] = [
            "state": .string(sessionState.slug),
            "running": .bool(sessionState.isRunning),
            "selectedEndpointID": .string(selectedEndpointID),
            "selectedTemplateID": .string(selectedTemplateID),
            "guestMode": .string(guestMode.label),
            "turnCount": .int(turnCount),
            "lastFrameDelta": .double(lastFrameDelta),
            "screenRecordingGranted": .bool(screenRecordingGranted),
            "inputMonitoringGranted": .bool(inputMonitoringGranted)
        ]
        if case .paused(let reason) = sessionState {
            obj["reason"] = .string(reason)
        } else if case .error(let message) = sessionState {
            obj["error"] = .string(message)
        }
        if let activeBundleID {
            obj["bundleID"] = .string(activeBundleID)
        }
        if activePID > 0 {
            obj["pid"] = .int(Int(activePID))
        }
        if let lastLatencyMs {
            obj["lastLatencyMs"] = .double(lastLatencyMs)
        }
        if let paymentGuardAlert {
            obj["paymentGuardAlert"] = .string(paymentGuardAlert)
        }
        return obj
    }

    // MARK: - Private Control Loop & Helpers

    private func handleTakeover(reason: LumineTakeoverReason) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            switch reason {
            case .humanInput:
                await self.pauseSession(reason: "Human input detected (instant takeover)")
            case .emergencyStop:
                await self.stopSession(reason: "Emergency stop shortcut Cmd+Shift+.")
            }
        }
    }

    private func prepareWireClient(
        for endpoint: LumineEndpoint
    ) async throws -> (client: LumineWireClient, process: LumineManagedProcess?) {
        switch endpoint.kind {
        case .local:
            let installInfo = try runtimeManager.resolveCurrentRuntime()
            runtimeInstallInfo = installInfo
            try LumineExternalRuntimeManager.validateLocalMLXMemory(
                runtimeVersion: installInfo.version
            )
            if ProcessInfo.processInfo.physicalMemory < LumineExternalRuntimeManager.minimumLocalMLXMemoryBytes {
                appendEvent("Exempted 24 GB memory gate for pre-release host/runtime (\(installInfo.version))")
            }
            let process = try LumineSubprocessLauncher.launch(
                options: LumineSubprocessLauncher.LaunchOptions(
                    runtimeInfo: installInfo,
                    runtimeRootURL: runtimeManager.runtimeRootURL
                ),
                onStderrEvent: { [weak self] event in
                    Task { @MainActor [weak self] in
                        self?.appendEvent("[\(event.event)] \(event.message ?? "")")
                    }
                }
            )
            let client = LumineWireClient(
                endpoint: process.endpoint,
                secretStore: secretStore,
                consentStore: consentStore,
                overrideBearerToken: process.bearerToken
            )
            return (client, process)

        case .remote, .dev:
            let client = LumineWireClient(
                endpoint: endpoint,
                secretStore: secretStore,
                consentStore: consentStore
            )
            _ = try await client.health()
            return (client, nil)
        }
    }

    private struct ControlLoopConfig {
        let wireClient: LumineWireClient
        let shmClient: LuminePlayToolsSHMClient
        let renderedPrompt: String
        let modelName: String
        let framePreset: LumineFramePreset
        let promptSession: LumineSystemPromptSession
    }

    private func runControlLoop(_ config: ControlLoopConfig) async {
        let wireClient = config.wireClient
        let shmClient = config.shmClient
        let renderedPrompt = config.renderedPrompt
        let modelName = config.modelName
        let framePreset = config.framePreset
        let promptSession = config.promptSession
        let safetyGuard = LumineSafetyGuard()
        let frameAnalyzer = LumineFrameAnalyzer()
        let continuity = LumineActionContinuity()
        var useActionOnly = true

        while !Task.isCancelled && !abortGate.isAborted {
            let tickStartNs = DispatchTime.now().uptimeNanoseconds

            if let feedback = await shmClient.pollFeedback() {
                guestMode = feedback.actualMode
                if feedback.guardTripReason != .none,
                   feedback.guardTripGeneration > lastObservedGuardGeneration {
                    lastObservedGuardGeneration = feedback.guardTripGeneration
                    abortGate.tripAndReleaseImmediately()
                    let detail = feedback.guardTripDetail.isEmpty
                        ? feedback.guardTripReason.descriptionText
                        : "\(feedback.guardTripReason.descriptionText): \(feedback.guardTripDetail)"
                    paymentGuardAlert = detail
                    await pauseSession(reason: "Payment or Auth Guard tripped")
                    return
                }
                if feedback.actualMode == .textInput {
                    try? await Task.sleep(for: .milliseconds(100))
                    continue
                }
            }

            if let streamErr = capture.consumeStreamError() {
                await cleanupActiveSession(finalState: .error(streamErr.localizedDescription))
                return
            }

            guard let captured = capture.latestFrame() else {
                try? await Task.sleep(for: .milliseconds(50))
                continue
            }

            let analysis = frameAnalyzer.analyze(image: captured.image)
            lastFrameDelta = analysis.meanAbsoluteDelta
            if analysis.isLoadingScreen {
                continuity.update(from: nil, hasThought: false, frameAnalysis: analysis)
                await shmClient.releaseAllInputs()
                try? await Task.sleep(for: .milliseconds(200))
                continue
            }

            guard promptSession.startOrVerifySession(renderedPrompt: renderedPrompt) else {
                _ = try? await wireClient.reset()
                promptSession.reset()
                promptSession.startOrVerifySession(renderedPrompt: renderedPrompt)
                continue
            }

            do {
                let drawCursor = (safetyGuard.currentDesiredMode == .arbitraryClick)
                let frame = try LumineVirtualCursorCompositor.renderFrame(
                    from: captured.image,
                    preset: framePreset,
                    drawCursor: drawCursor,
                    cursorNormX: safetyGuard.virtualCursorNormX,
                    cursorNormY: safetyGuard.virtualCursorNormY
                )

                if let contSlice = continuity.continuationSlice(), !abortGate.isAborted {
                    try? await shmClient.applySlice(contSlice)
                }

                let response = try await wireClient.chatCompletions(
                    systemPrompt: renderedPrompt,
                    imageDataURI: frame.dataURI,
                    options: LumineChatCompletionOptions(
                        model: modelName,
                        actionOnly: useActionOnly
                    )
                )

                if abortGate.isAborted || Task.isCancelled { break }

                let content = response.choices.first?.message.content ?? ""
                let parsed = try LumineActionParser.parse(content)
                let slices = safetyGuard.sanitizeTurn(parsed, cursorReferenceSize: frame.pixelSize)
                continuity.update(from: slices.last, hasThought: parsed.hasThought, frameAnalysis: analysis)

                turnCount += 1
                lastLatencyMs = response.latencyMs
                lastThought = parsed.thought
                lastSlicesSummary = parsed.slices.map { $0.tokens.joined(separator: "+") }.joined(separator: " | ")
                guestMode = safetyGuard.currentDesiredMode

                if let recorder = activeEvalRecorder {
                    _ = try? recorder.record(
                        jpegData: frame.jpegData,
                        latencyMs: response.latencyMs ?? 0,
                        controlMode: safetyGuard.currentDesiredMode.label,
                        meanAbsoluteDelta: analysis.meanAbsoluteDelta,
                        parsedTurn: parsed
                    )
                }

                _ = try await LumineSliceScheduler.executeSlices(
                    slices,
                    executor: shmClient,
                    shouldAbort: { [abortGate] in abortGate.isAborted || Task.isCancelled }
                )
            } catch LumineWireError.slotBusy {
                try? await Task.sleep(for: .milliseconds(50))
            } catch LumineWireError.actionOnlyViolation {
                useActionOnly = false
                appendEvent("Disabled action_only after server 409 violation; retrying cleanly")
            } catch {
                await cleanupActiveSession(finalState: .error(error.localizedDescription))
                appendEvent("Control loop stopped: \(error.localizedDescription)")
                return
            }

            let elapsedNs = DispatchTime.now().uptimeNanoseconds &- tickStartNs
            let targetPeriodNs: UInt64 = 200_000_000
            if elapsedNs < targetPeriodNs {
                let remainingMs = (targetPeriodNs - elapsedNs) / 1_000_000
                if remainingMs > 0 {
                    try? await Task.sleep(for: .milliseconds(Int(remainingMs)))
                }
            }
        }
    }

    private func cleanupActiveSession(finalState: LumineSessionState) async {
        sessionState = .stopping
        abortGate.tripAndReleaseImmediately()
        takeoverMonitor.stop()

        let currentHeartbeat = heartbeatTask
        heartbeatTask = nil
        currentHeartbeat?.cancel()

        let currentTask = loopTask
        loopTask = nil
        currentTask?.cancel()

        await capture.stop()
        if let shm = activeSHMClient {
            await shm.releaseAllInputs()
        }
        activeSHMClient = nil
        activeWireClient = nil
        activeEvalRecorder = nil
        abortGate.disarm()

        if let proc = managedProcess {
            _ = proc.stopGracefully(waitSeconds: 2.0)
            managedProcess = nil
        }
        restartTracker.reset()
        guestMode = .off
        sessionState = finalState
    }

    private func resolvedRunningPID(for app: PlayApp) -> pid_t? {
        if let snap = app.snapshotRunningApplication(), !snap.isTerminated {
            return snap.processIdentifier
        }
        return NSRunningApplication.runningApplications(withBundleIdentifier: app.info.bundleIdentifier)
            .first(where: { !$0.isTerminated })?.processIdentifier
    }

    private func loadActiveKeymap(for app: PlayApp) -> Keymap? {
        let kmName = app.keymapping.keymapConfig.defaultKm.deletingPathExtension().lastPathComponent
        let safeName = Keymapping.isValidKeymapName(kmName) ? kmName : "default"
        return app.keymapping.getKeymap(name: safeName)
    }

    private func makeEvalSessionDirectory(bundleID: String) -> URL {
        let root = PlayTools.playCoverContainer
            .appendingPathComponent("LumineEval", isDirectory: true)
            .appendingPathComponent("\(bundleID)-\(Int(Date().timeIntervalSince1970))", isDirectory: true)
        return root
    }

    private func loadPersistedEndpoints() {
        var loaded: [LumineEndpoint] = []
        if let data = userDefaults.data(forKey: Self.endpointsDefaultsKey),
           let decoded = try? JSONDecoder().decode([LumineEndpoint].self, from: data) {
            loaded = decoded
        }
        if !loaded.contains(where: { $0.id == Self.localRuntimeEndpointID }) {
            let localDefault = LumineEndpoint(
                id: Self.localRuntimeEndpointID,
                displayName: "Local MLX Runtime",
                kind: .local,
                transport: .unixSocket("local-mlx.sock"),
                allowInsecureLANHTTP: false,
                modelName: "lumine-2"
            )
            loaded.insert(localDefault, at: 0)
        }
        endpoints = loaded
    }

    private func persistEndpoints() {
        if let data = try? JSONEncoder().encode(endpoints) {
            userDefaults.set(data, forKey: Self.endpointsDefaultsKey)
        }
    }

    private func appendEvent(_ message: String) {
        recentEvents.insert(message, at: 0)
        if recentEvents.count > 25 {
            recentEvents.removeLast(recentEvents.count - 25)
        }
    }
}
