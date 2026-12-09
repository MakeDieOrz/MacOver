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
    case localModelNotReady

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
        case .localModelNotReady:
            return "No verified local Lumine model found. Download and convert a model in Studio -> Lumine first."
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
    static let customPromptTemplatesDefaultsKey = "lumine.customPromptTemplates.v1"
    static let runtimeChannelDefaultsKey = "Lumine.RuntimeChannel.v1"
    static let selectedLocalModelPathDefaultsKey = "lumine.selectedLocalModelPath.v1"
    static let selectedQuantProfileDefaultsKey = "lumine.selectedQuantProfile.v1"
    static let hfEndpointOverrideDefaultsKey = "lumine.hfEndpointOverride.v1"
    static let localRuntimeEndpointID = "local-mlx"

    @ObservationIgnored weak var dependencies: PlayCoverDependencies?
    @ObservationIgnored private let userDefaults: UserDefaults
    @ObservationIgnored private let secretStore: any LumineSecretStoring
    @ObservationIgnored private let consentStore: LuminePrivacyConsentStore
    @ObservationIgnored private let runtimeManager: LumineExternalRuntimeManager
    @ObservationIgnored private let weightManager: LumineModelWeightManager
    @ObservationIgnored private let restartTracker = LumineRestartBackoffTracker()
    @ObservationIgnored private let capture = LumineSCStreamCapture()
    @ObservationIgnored private let takeoverMonitor = LumineHumanTakeoverMonitor()
    @ObservationIgnored private let abortGate = LumineAbortGate()

    @ObservationIgnored private var loopTask: Task<Void, Never>?
    @ObservationIgnored private var heartbeatTask: Task<Void, Never>?
    @ObservationIgnored private var modelPreparationTask: Task<Void, Never>?
    @ObservationIgnored private var managedProcess: LumineManagedProcess?
    @ObservationIgnored private var activeSHMClient: LuminePlayToolsSHMClient?
    @ObservationIgnored private var activeWireClient: LumineWireClient?
    @ObservationIgnored private var activeEvalRecorder: LumineEvalRecorder?
    @ObservationIgnored private var lastObservedGuardGeneration: UInt64 = 0
    @ObservationIgnored private var activeModelName: String = "lumine-2"
    @ObservationIgnored private var activeFramePreset: LumineFramePreset = .local544p

    private(set) var sessionState: LumineSessionState = .idle
    private(set) var endpoints: [LumineEndpoint] = []
    private(set) var customPromptTemplates: [LumineGamePromptTemplate] = []
    private(set) var activeSessionPromptSHA256: String?
    private(set) var activeSessionInstruction: String?
    private(set) var activeSessionTemplateID: String?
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
    private(set) var availableWeightManifests: [LumineWeightManifest] = []
    private(set) var verifiedIndexURL: URL?
    private(set) var installedLocalModels: [LumineLocalModelRecord] = []
    private(set) var quantRecommendation: LumineQuantRecommendation?
    private(set) var modelPreparationProgress: LumineModelPreparationProgress?
    private(set) var isPreparingModel: Bool = false
    private(set) var modelPreparationMessage: String?
    private(set) var modelPreparationError: String?
    var selectedLocalModelPath: String? {
        didSet {
            if let selectedLocalModelPath, !selectedLocalModelPath.isEmpty {
                userDefaults.set(selectedLocalModelPath, forKey: Self.selectedLocalModelPathDefaultsKey)
            } else {
                userDefaults.removeObject(forKey: Self.selectedLocalModelPathDefaultsKey)
            }
        }
    }
    var selectedQuantProfile: LumineQuantProfile {
        didSet {
            userDefaults.set(selectedQuantProfile.rawValue, forKey: Self.selectedQuantProfileDefaultsKey)
        }
    }
    var hfEndpointOverride: String {
        didSet {
            let trimmed = hfEndpointOverride.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                userDefaults.removeObject(forKey: Self.hfEndpointOverrideDefaultsKey)
            } else {
                userDefaults.set(trimmed, forKey: Self.hfEndpointOverrideDefaultsKey)
            }
        }
    }
    private(set) var recentEvents: [String] = []

    var runtimeTrustStore: LuminePinnedTrustStore {
        runtimeManager.trustStore
    }

    var isRunning: Bool {
        sessionState.isRunning
    }

    var availablePromptTemplates: [LumineGamePromptTemplate] {
        LuminePromptCatalog.builtInTemplates + customPromptTemplates
    }

    var hasPendingPromptChangeWhileRunning: Bool {
        guard isRunning else { return false }
        let curInstr = currentInstruction.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeInstr = (activeSessionInstruction ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return curInstr != activeInstr || selectedTemplateID != activeSessionTemplateID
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
        let resolvedModelsRoot = modelsRootURL ?? LumineExternalRuntimeManager.defaultModelsRootURL()
        self.runtimeManager = LumineExternalRuntimeManager(
            runtimeRootURL: runtimeRootURL,
            modelsRootURL: resolvedModelsRoot,
            trustStore: .production
        )
        self.weightManager = LumineModelWeightManager(modelsRootURL: resolvedModelsRoot)

        let rawChannel = userDefaults.string(forKey: Self.runtimeChannelDefaultsKey) ?? ""
        self.selectedRuntimeChannel = LumineRuntimeChannel(rawValue: rawChannel) ?? .stable
        self.selectedEndpointID = userDefaults.string(forKey: Self.selectedEndpointDefaultsKey)
            ?? Self.localRuntimeEndpointID
        self.selectedTemplateID = userDefaults.string(forKey: Self.selectedTemplateDefaultsKey)
            ?? "generic-action-rpg"
        self.selectedLocalModelPath = userDefaults.string(forKey: Self.selectedLocalModelPathDefaultsKey)
        let rawQuant = userDefaults.string(forKey: Self.selectedQuantProfileDefaultsKey) ?? ""
        self.selectedQuantProfile = LumineQuantProfile(rawValue: rawQuant) ?? .auto
        self.hfEndpointOverride = userDefaults.string(forKey: Self.hfEndpointOverrideDefaultsKey) ?? ""

        loadPersistedCustomPromptTemplates()
        loadPersistedEndpoints()
        if !endpoints.contains(where: { $0.id == selectedEndpointID }) {
            self.selectedEndpointID = endpoints.first?.id ?? Self.localRuntimeEndpointID
        }
        refreshEnvironmentStatus()
    }

    @discardableResult
    func importSchemaPromptTemplate(from fileURL: URL) throws -> LumineGamePromptTemplate {
        let data = try Data(contentsOf: fileURL)
        let imported = try LuminePromptCatalog.loadSchemaTemplate(from: data)
        var updated = customPromptTemplates.filter { $0.id != imported.id }
        updated.append(imported)
        customPromptTemplates = updated
        persistCustomPromptTemplates()
        selectedTemplateID = imported.id
        appendEvent("Imported prompt template '\(imported.displayName)' (\(imported.id))")
        return imported
    }

    func removeCustomPromptTemplate(id: String) {
        customPromptTemplates.removeAll { $0.id == id }
        persistCustomPromptTemplates()
        if selectedTemplateID == id {
            selectedTemplateID = "generic-action-rpg"
        }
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
            reloadCachedWeightCatalogAndModels()
            await refreshQuantRecommendation()
            return installed
        } catch {
            runtimeInstallMessage = error.localizedDescription
            appendEvent("Runtime install failed: \(error.localizedDescription)")
            throw error
        }
    }

    func refreshWeightCatalog(
        channel: LumineRuntimeChannel? = nil,
        customIndexURL: URL? = nil
    ) async throws {
        let targetChannel = channel ?? selectedRuntimeChannel
        let options = LumineExternalRuntimeManager.SignedIndexInstallOptions(
            channel: targetChannel,
            indexURL: customIndexURL
        )
        let fetched = try await runtimeManager.fetchVerifiedIndex(options: options)
        verifiedIndexURL = fetched.indexURL
        availableWeightManifests = fetched.index.weights ?? []
        appendEvent("Refreshed signed weights catalog (\(availableWeightManifests.count) model(s))")
    }

    func refreshQuantRecommendation() async {
        guard let info = runtimeInstallInfo,
              !info.version.lowercased().contains("mock") else {
            quantRecommendation = nil
            return
        }
        if let recommendation = try? await LumineSubprocessLauncher.recommendQuant(runtimeInfo: info) {
            quantRecommendation = recommendation
        }
    }

    func startModelPreparation(modelId: String) {
        guard !isPreparingModel else { return }
        modelPreparationError = nil
        modelPreparationMessage = nil

        modelPreparationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            self.isPreparingModel = true
            defer {
                self.isPreparingModel = false
                self.modelPreparationTask = nil
            }

            do {
                let runtime = try self.runtimeManager.resolveCurrentRuntime()
                self.runtimeInstallInfo = runtime
                if runtime.version.lowercased().contains("mock") {
                    throw LumineRuntimeInstallError.runtimeCheckFailed(
                        "Switch runtime channel to Beta or Stable to convert real weights."
                    )
                }

                if self.verifiedIndexURL == nil || self.availableWeightManifests.isEmpty {
                    try await self.refreshWeightCatalog()
                }
                guard let indexURL = self.verifiedIndexURL,
                      let manifest = self.availableWeightManifests.first(where: { $0.modelId == modelId }) else {
                    throw LumineWeightManagerError.invalidModelManifest(
                        "Model '\(modelId)' not found in signed index.json"
                    )
                }

                let endpointTrimmed = self.hfEndpointOverride.trimmingCharacters(in: .whitespacesAndNewlines)
                let prepReq = LumineModelPreparationRequest(
                    manifest: manifest,
                    verifiedIndexURL: indexURL,
                    runtimeInfo: runtime,
                    quantProfile: self.selectedQuantProfile,
                    hfEndpoint: endpointTrimmed.isEmpty ? nil : endpointTrimmed
                )
                self.appendEvent("Preparing weights for \(manifest.modelId) (\(self.selectedQuantProfile.rawValue))")
                let summary = try await self.weightManager.prepareModel(request: prepReq) { progress in
                    Task { @MainActor [weak self] in
                        self?.modelPreparationProgress = progress
                    }
                }
                self.reloadCachedWeightCatalogAndModels()
                self.selectedLocalModelPath = summary.outputDir
                self.modelPreparationMessage = "Ready: \(summary.quant) (\(summary.verifiedFileCount) files verified)"
                self.appendEvent("Converted \(manifest.modelId) -> \(summary.quant)")
            } catch is CancellationError {
                self.modelPreparationError = nil
                self.modelPreparationMessage = "Download paused; partial shards preserved for resume."
                if let current = self.modelPreparationProgress {
                    self.modelPreparationProgress = LumineModelPreparationProgress(
                        phase: .cancelled,
                        modelId: current.modelId,
                        currentFile: current.currentFile,
                        completedFiles: current.completedFiles,
                        totalFiles: current.totalFiles,
                        downloadedBytes: current.downloadedBytes,
                        totalBytes: current.totalBytes,
                        fractionCompleted: current.fractionCompleted,
                        detail: "Paused"
                    )
                }
                self.appendEvent("Paused weight preparation (partial files preserved)")
            } catch {
                self.modelPreparationError = error.localizedDescription
                self.appendEvent("Weight preparation failed: \(error.localizedDescription)")
            }
        }
    }

    func cancelModelPreparation() {
        modelPreparationTask?.cancel()
    }

    func deleteLocalModel(_ record: LumineLocalModelRecord) {
        modelPreparationError = nil
        do {
            try weightManager.deleteLocalModel(at: record.directoryURL)
            if selectedLocalModelPath == record.directoryPath {
                selectedLocalModelPath = nil
            }
            reloadCachedWeightCatalogAndModels()
            appendEvent("Removed local model \(record.id)")
        } catch {
            modelPreparationError = error.localizedDescription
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
        reloadCachedWeightCatalogAndModels()
        if !ProcessInfo.isRunningUnitTests,
           let info = runtimeInstallInfo,
           !info.version.lowercased().contains("mock"),
           quantRecommendation == nil {
            Task { @MainActor [weak self] in
                await self?.refreshQuantRecommendation()
            }
        }
    }

    private func reloadCachedWeightCatalogAndModels() {
        if let cached = try? runtimeManager.loadCachedVerifiedIndex() {
            verifiedIndexURL = cached.indexURL
            availableWeightManifests = cached.index.weights ?? []
        } else {
            verifiedIndexURL = nil
            availableWeightManifests = []
        }
        installedLocalModels = weightManager.scanInstalledModels()
        if let selectedLocalModelPath,
           installedLocalModels.contains(where: { $0.directoryPath == selectedLocalModelPath }) {
            return
        }
        selectedLocalModelPath = installedLocalModels.first?.directoryPath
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
        let template = LuminePromptCatalog.template(
            withID: chosenTemplateID,
            customTemplates: customPromptTemplates
        )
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
            activeSessionPromptSHA256 = promptSession.activeSHA256
            activeSessionInstruction = effectiveInstruction
            activeSessionTemplateID = chosenTemplateID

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
            activeModelName = configuredEndpoint.modelName
            activeFramePreset = framePreset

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

    func applyPromptChangeWithReset() async throws {
        guard isRunning,
              let wireClient = activeWireClient,
              let shmClient = activeSHMClient,
              let bundleID = activeBundleID,
              let app = dependencies?.appsVM.apps.first(where: { $0.info.bundleIdentifier == bundleID }) else {
            return
        }

        let currentTask = loopTask
        loopTask = nil
        currentTask?.cancel()
        await shmClient.releaseAllInputs()
        _ = try await wireClient.reset()

        let template = LuminePromptCatalog.template(
            withID: selectedTemplateID,
            customTemplates: customPromptTemplates
        )
        let effectiveInstruction = currentInstruction
        let renderedPrompt = LuminePromptCatalog.renderSystemPrompt(
            template: template,
            keymap: loadActiveKeymap(for: app),
            instruction: effectiveInstruction
        )
        let promptSession = LumineSystemPromptSession()
        promptSession.startOrVerifySession(renderedPrompt: renderedPrompt)

        activeSessionPromptSHA256 = promptSession.activeSHA256
        activeSessionInstruction = effectiveInstruction
        activeSessionTemplateID = selectedTemplateID
        appendEvent("Applied updated prompt after explicit POST /reset")

        let modelName = activeModelName
        let preset = activeFramePreset
        loopTask = Task { [weak self] in
            await self?.runControlLoop(ControlLoopConfig(
                wireClient: wireClient,
                shmClient: shmClient,
                renderedPrompt: renderedPrompt,
                modelName: modelName,
                framePreset: preset,
                promptSession: promptSession
            ))
        }
    }

    func prepareForHostTermination() {
        abortGate.tripAndReleaseImmediately()
        takeoverMonitor.stop()
        heartbeatTask?.cancel()
        heartbeatTask = nil
        modelPreparationTask?.cancel()
        modelPreparationTask = nil
        loopTask?.cancel()
        loopTask = nil
        activeSHMClient?.releaseAllInputsSync()
        _ = managedProcess?.stopGracefully(waitSeconds: 1.5)
        managedProcess = nil
        activeSHMClient = nil
        activeWireClient = nil
        activeSessionPromptSHA256 = nil
        activeSessionInstruction = nil
        activeSessionTemplateID = nil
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

    nonisolated static func buildLocalLaunchConfiguration(
        runtimeInfo: LumineRuntimeInstallInfo,
        selectedModelDir: String?,
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) throws -> (additionalArguments: [String], handshakeTimeoutSeconds: TimeInterval) {
        if runtimeInfo.version.lowercased().contains("mock") {
            return ([], 10.0)
        }
        guard let trimmedModel = selectedModelDir?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmedModel.isEmpty else {
            throw LumineCoordinatorError.localModelNotReady
        }
        var args = ["--model-dir", trimmedModel]
        if physicalMemoryBytes < LumineExternalRuntimeManager.minimumLocalMLXMemoryBytes {
            args.append("--allow-low-memory")
        }
        return (args, 180.0)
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
            let launchConfig = try Self.buildLocalLaunchConfiguration(
                runtimeInfo: installInfo,
                selectedModelDir: selectedLocalModelPath
            )
            let runtimeRoot = runtimeManager.runtimeRootURL
            let process = try await Task.detached(priority: .userInitiated) {
                try LumineSubprocessLauncher.launch(
                    options: LumineSubprocessLauncher.LaunchOptions(
                        runtimeInfo: installInfo,
                        runtimeRootURL: runtimeRoot,
                        additionalArguments: launchConfig.additionalArguments,
                        handshakeTimeoutSeconds: launchConfig.handshakeTimeoutSeconds
                    ),
                    onStderrEvent: { [weak self] event in
                        let summary = event.detail ?? event.message ?? ""
                        Task { @MainActor [weak self] in
                            self?.appendEvent("[\(event.event)] \(summary)")
                        }
                    }
                )
            }.value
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
        activeSessionPromptSHA256 = nil
        activeSessionInstruction = nil
        activeSessionTemplateID = nil
        sessionState = finalState
    }

    func activeKeymapName(for app: PlayApp) -> String {
        let kmName = app.keymapping.keymapConfig.defaultKm.deletingPathExtension().lastPathComponent
        return Keymapping.isValidKeymapName(kmName) ? kmName : "default"
    }

    private func resolvedRunningPID(for app: PlayApp) -> pid_t? {
        if let snap = app.snapshotRunningApplication(), !snap.isTerminated {
            return snap.processIdentifier
        }
        return NSRunningApplication.runningApplications(withBundleIdentifier: app.info.bundleIdentifier)
            .first(where: { !$0.isTerminated })?.processIdentifier
    }

    private func loadActiveKeymap(for app: PlayApp) -> Keymap? {
        app.keymapping.getKeymap(name: activeKeymapName(for: app))
    }

    private func loadPersistedCustomPromptTemplates() {
        guard let data = userDefaults.data(forKey: Self.customPromptTemplatesDefaultsKey),
              let decoded = try? JSONDecoder().decode([LumineGamePromptTemplate].self, from: data) else {
            customPromptTemplates = []
            return
        }
        customPromptTemplates = decoded
    }

    private func persistCustomPromptTemplates() {
        if let data = try? JSONEncoder().encode(customPromptTemplates) {
            userDefaults.set(data, forKey: Self.customPromptTemplatesDefaultsKey)
        }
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
