import AppKit
import Carbon.HIToolbox
import Darwin
import Foundation
import PlayCoverLumine
import PlayCoverMCP
import Testing
@testable import PlayCover

private final class InMemoryLumineSecretStore: LumineSecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: String] = [:]

    func saveToken(_ token: String, forAccount account: String) throws {
        lock.withLock { storage[account] = token }
    }

    func loadToken(forAccount account: String) throws -> String? {
        lock.withLock { storage[account] }
    }

    func deleteToken(forAccount account: String) throws {
        _ = lock.withLock { storage.removeValue(forKey: account) }
    }
}

@Suite
struct LumineHostIntegrationTests {
    @MainActor
    @Test
    func studioRegistryIncludesLumineAndPreservesRoadmap() {
        let registry = MCWorkspaceModuleRegistry.standard()
        #expect(registry.module(id: "agent.lumine")?.availability == .available)
        #expect(StudioRoadmapModules.plannedIDs == ["automation.bridge", "plugin.hub", "keymap.studio"])
        for planned in StudioRoadmapModules.plannedIDs {
            #expect(registry.module(id: planned)?.availability == .planned)
        }
    }

    @MainActor
    @Test
    func coordinatorRejectsVPhoneTargetsAndEnforcesRemoteConsentAndKeychainIsolation() async throws {
        let suiteName = "app.makedie.MacOver.lumine.test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let secretStore = InMemoryLumineSecretStore()
        let consentStore = LuminePrivacyConsentStore(userDefaults: defaults)
        let coordinator = LumineAgentCoordinator(
            userDefaults: defaults,
            secretStore: secretStore,
            consentStore: consentStore
        )

        await #expect(throws: LumineCoordinatorError.vphoneNotSupported("com.makedie.vphone.container")) {
            try await coordinator.startSession(bundleID: "com.makedie.vphone.container")
        }

        let remoteURL = try #require(URL(string: "https://lumine.example.com:443/v1"))
        let remoteEndpoint = LumineEndpoint(
            id: "remote-gpu",
            displayName: "Remote Inference",
            kind: .remote,
            transport: .http(remoteURL),
            allowInsecureLANHTTP: false,
            modelName: "lumine-2"
        )
        let secretValue = "sk-lumine-secret-token-never-in-defaults"
        try coordinator.saveEndpoint(remoteEndpoint, bearerToken: secretValue)

        let rawDefaultsData = try #require(defaults.data(forKey: LumineAgentCoordinator.endpointsDefaultsKey))
        let rawDefaultsText = String(bytes: rawDefaultsData, encoding: .utf8) ?? ""
        #expect(!rawDefaultsText.contains(secretValue))
        #expect(coordinator.hasStoredToken(for: remoteEndpoint))

        await #expect(throws: LumineWireError.privacyConsentRequired(remoteEndpoint.fingerprint)) {
            try await coordinator.startSession(bundleID: "com.example.game", endpointID: remoteEndpoint.id)
        }

        coordinator.setRemoteConsent(true, for: remoteEndpoint)
        #expect(coordinator.hasRemoteConsent(for: remoteEndpoint))
    }

    @MainActor
    @Test
    func coordinatorUsesProductionPinnedTrustStoreAndPersistsChannel() throws {
        let suiteName = "app.makedie.MacOver.lumine.channel.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let secretStore = InMemoryLumineSecretStore()
        let consentStore = LuminePrivacyConsentStore(userDefaults: defaults)
        let coordinator = LumineAgentCoordinator(
            userDefaults: defaults,
            secretStore: secretStore,
            consentStore: consentStore
        )

        #expect(coordinator.runtimeTrustStore == .production)
        #expect(coordinator.runtimeTrustStore.keysByID["key-2026-01"] != nil)
        #expect(coordinator.runtimeTrustStore.keysByID["key-2026-02"] != nil)
        #expect(coordinator.selectedRuntimeChannel == .stable)

        coordinator.selectedRuntimeChannel = .preview

        let reloaded = LumineAgentCoordinator(
            userDefaults: defaults,
            secretStore: secretStore,
            consentStore: consentStore
        )
        #expect(reloaded.selectedRuntimeChannel == .preview)
    }

    @MainActor
    @Test
    func mcpThinToolsHandleConfirmationStatusVPhoneAndStop() async throws {
        let suiteName = "app.makedie.MacOver.lumine.mcp.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let deps = PlayCoverDependencies(
            userDefaults: defaults,
            loadInitialData: false,
            configureDiagnostics: false
        )

        let statusRes = await deps.mcpCoordinator.handleToolCall(name: "lumine_status", arguments: [:])
        #expect(statusRes.isError != true)
        if case .text(let json) = statusRes.content.first {
            #expect(json.contains("\"state\":\"idle\""))
        } else {
            Issue.record("Expected JSON status from lumine_status")
        }

        let unconfirmed = await deps.mcpCoordinator.handleToolCall(
            name: "lumine_start",
            arguments: ["bundleID": .string("com.example.native")]
        )
        #expect(unconfirmed.isError == true)

        let vphoneBlocked = await deps.mcpCoordinator.handleToolCall(
            name: "lumine_start",
            arguments: [
                "bundleID": .string("com.makedie.vphone.vm1"),
                "confirmed": .bool(true)
            ]
        )
        #expect(vphoneBlocked.isError == true)

        let stopRes = await deps.mcpCoordinator.handleToolCall(
            name: "lumine_stop",
            arguments: ["reason": .string("Test stop")]
        )
        #expect(stopRes.isError != true)
    }

    @Test
    func takeoverMonitorIgnoresSyntheticTagAndDetectsEmergencyStop() {
        #expect(LumineHumanTakeoverMonitor.syntheticEventTag == 0x4D434C55)

        let ignored = LumineHumanTakeoverMonitor.shouldTriggerTakeover(
            userData: LumineHumanTakeoverMonitor.syntheticEventTag,
            eventType: .keyDown,
            keyCode: Int64(kVK_ANSI_W),
            flags: [],
            deltaFromPrevious: 0
        )
        #expect(ignored == nil)

        let humanKey = LumineHumanTakeoverMonitor.shouldTriggerTakeover(
            userData: 0,
            eventType: .keyDown,
            keyCode: Int64(kVK_ANSI_W),
            flags: [],
            deltaFromPrevious: 0
        )
        #expect(humanKey == .humanInput)

        let smallJitter = LumineHumanTakeoverMonitor.shouldTriggerTakeover(
            userData: 0,
            eventType: .mouseMoved,
            keyCode: 0,
            flags: [],
            deltaFromPrevious: 2.0
        )
        #expect(smallJitter == nil)

        let stopChord = LumineHumanTakeoverMonitor.shouldTriggerTakeover(
            userData: 0,
            eventType: .keyDown,
            keyCode: Int64(kVK_ANSI_Period),
            flags: [.maskCommand, .maskShift],
            deltaFromPrevious: 0
        )
        #expect(stopChord == .emergencyStop)

        #expect(LumineAgentCoordinator.takeoverMonitorMode(usesSHMExecutor: true) == .emergencyStopOnly)
        #expect(LumineAgentCoordinator.takeoverMonitorMode(usesSHMExecutor: false) == .fullHumanTakeover)

        // In SHM background mode (.emergencyStopOnly), global mouse/keyboard events do NOT stop the agent.
        let bgKey = LumineHumanTakeoverMonitor.evaluateTakeover(
            .init(userData: 0, eventType: .keyDown, keyCode: Int64(kVK_ANSI_W), flags: [], deltaFromPrevious: 0),
            mode: .emergencyStopOnly
        )
        let bgLeftClick = LumineHumanTakeoverMonitor.evaluateTakeover(
            .init(userData: 0, eventType: .leftMouseDown, keyCode: 0, flags: [], deltaFromPrevious: 0),
            mode: .emergencyStopOnly
        )
        let bgMouseMove = LumineHumanTakeoverMonitor.evaluateTakeover(
            .init(userData: 0, eventType: .mouseMoved, keyCode: 0, flags: [], deltaFromPrevious: 50.0),
            mode: .emergencyStopOnly
        )
        let bgScroll = LumineHumanTakeoverMonitor.evaluateTakeover(
            .init(userData: 0, eventType: .scrollWheel, keyCode: 0, flags: [], deltaFromPrevious: 0),
            mode: .emergencyStopOnly
        )
        let bgEmergencyStop = LumineHumanTakeoverMonitor.evaluateTakeover(
            .init(
                userData: 0,
                eventType: .keyDown,
                keyCode: Int64(kVK_ANSI_Period),
                flags: [.maskCommand, .maskShift],
                deltaFromPrevious: 0
            ),
            mode: .emergencyStopOnly
        )
        #expect(bgKey == nil)
        #expect(bgLeftClick == nil)
        #expect(bgMouseMove == nil)
        #expect(bgScroll == nil)
        #expect(bgEmergencyStop == .emergencyStop)
    }

    @Test
    func lumineSHMClientLazilyCreates8192ByteRegularFileAndRejectsSymlinks() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacOverSynthSHM-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let bundleID = "com.example.luminegame"
        let shmURL = tmpDir.appendingPathComponent("\(bundleID).shm")
        // Confirm symlink decoys are rejected before any open/create occurs.
        try FileManager.default.createSymbolicLink(
            at: shmURL,
            withDestinationURL: tmpDir.appendingPathComponent("decoy")
        )
        let decoyClient = LuminePlayToolsSHMClient(bundleID: bundleID, baseDirectoryURL: tmpDir)
        #expect(throws: LumineSHMError.symlinkRejected(shmURL.path)) {
            try decoyClient.openAndInitialize()
        }

        try FileManager.default.removeItem(at: shmURL)
        let client = LuminePlayToolsSHMClient(bundleID: bundleID, baseDirectoryURL: tmpDir)
        try client.openAndInitialize()

        var st = Darwin.stat()
        #expect(Darwin.lstat(shmURL.path, &st) == 0)
        #expect((st.st_mode & S_IFMT) == S_IFREG)
        #expect((st.st_mode & 0o777) == 0o600)
        #expect(st.st_size >= 8192)
    }

    @MainActor
    @Test
    func coordinatorPersistsBetaChannelQuantAndDiscoversConvertedLocalModels() throws {
        let suiteName = "app.makedie.MacOver.lumine.mo0009.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("LumineHostModelTest-\(UUID().uuidString)", isDirectory: true)
        let runtimeRoot = tempRoot.appendingPathComponent("runtime", isDirectory: true)
        let modelsRoot = tempRoot.appendingPathComponent("models", isDirectory: true)
        let convertedDir = modelsRoot.appendingPathComponent("Lumine2-64536d01-q6", isDirectory: true)
        try FileManager.default.createDirectory(at: convertedDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        try Data("{\"lumine_quant_profile\":\"q6\",\"lumine_source_model\":\"LumineResearch/Lumine2\"}".utf8)
            .write(to: convertedDir.appendingPathComponent("config.json"))
        try Data("{}".utf8).write(to: convertedDir.appendingPathComponent("tokenizer.json"))
        try Data("DFA".utf8).write(to: convertedDir.appendingPathComponent("action_dfa.bin"))
        try Data("SHA".utf8).write(to: convertedDir.appendingPathComponent("weights.sha256"))
        try Data("TENSORS".utf8).write(to: convertedDir.appendingPathComponent("model-00001-of-00001.safetensors"))

        let secretStore = InMemoryLumineSecretStore()
        let consentStore = LuminePrivacyConsentStore(userDefaults: defaults)
        let coordinator = LumineAgentCoordinator(
            userDefaults: defaults,
            secretStore: secretStore,
            consentStore: consentStore,
            runtimeRootURL: runtimeRoot,
            modelsRootURL: modelsRoot
        )

        coordinator.selectedRuntimeChannel = .beta
        coordinator.selectedQuantProfile = .q6
        coordinator.hfEndpointOverride = "https://hf-mirror.com"
        #expect(coordinator.installedLocalModels.count == 1)
        #expect(coordinator.selectedLocalModelPath == convertedDir.path)

        let reloaded = LumineAgentCoordinator(
            userDefaults: defaults,
            secretStore: secretStore,
            consentStore: consentStore,
            runtimeRootURL: runtimeRoot,
            modelsRootURL: modelsRoot
        )
        #expect(reloaded.selectedRuntimeChannel == .beta)
        #expect(reloaded.selectedQuantProfile == .q6)
        #expect(reloaded.hfEndpointOverride == "https://hf-mirror.com")
        #expect(reloaded.installedLocalModels.first?.modelId == "LumineResearch/Lumine2")

        let betaRuntime = LumineRuntimeInstallInfo(
            version: "0.3.0-beta.2",
            directoryURL: runtimeRoot,
            executableURL: runtimeRoot.appendingPathComponent("bin/macover-lumine-server"),
            cdhashHex: String(repeating: "a", count: 40),
            metallibSha256: nil,
            isDebugOverride: false
        )
        let mockRuntime = LumineRuntimeInstallInfo(
            version: "0.2.0-mock.1",
            directoryURL: runtimeRoot,
            executableURL: runtimeRoot.appendingPathComponent("bin/macover-lumine-mock"),
            cdhashHex: String(repeating: "b", count: 40),
            metallibSha256: nil,
            isDebugOverride: false
        )

        #expect(throws: LumineCoordinatorError.localModelNotReady) {
            _ = try LumineAgentCoordinator.buildLocalLaunchConfiguration(
                runtimeInfo: betaRuntime,
                selectedModelDir: nil
            )
        }

        let launch32G = try LumineAgentCoordinator.buildLocalLaunchConfiguration(
            runtimeInfo: betaRuntime,
            selectedModelDir: convertedDir.path,
            physicalMemoryBytes: 32 * 1024 * 1024 * 1024
        )
        #expect(launch32G.additionalArguments == ["--model-dir", convertedDir.path])
        #expect(launch32G.handshakeTimeoutSeconds == 180.0)

        let launch16G = try LumineAgentCoordinator.buildLocalLaunchConfiguration(
            runtimeInfo: betaRuntime,
            selectedModelDir: convertedDir.path,
            physicalMemoryBytes: 16 * 1024 * 1024 * 1024
        )
        #expect(launch16G.additionalArguments == ["--model-dir", convertedDir.path, "--allow-low-memory"])

        let launchMock = try LumineAgentCoordinator.buildLocalLaunchConfiguration(
            runtimeInfo: mockRuntime,
            selectedModelDir: nil
        )
        #expect(launchMock.additionalArguments.isEmpty)
        #expect(launchMock.handshakeTimeoutSeconds == 10.0)
    }

    @MainActor
    @Test
    func coordinatorImportsSchemaPromptTemplateAndPersistsKeymapSemantics() throws {
        let suiteName = "app.makedie.MacOver.lumine.mo0006.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LuminePromptSchemaTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let promptBody = "Endfield custom test.\nBattle Skill: {{KEY_SKILL}}\n{{INSTRUCTION_FOOTER}}"
        let promptSHA = LumineSystemPromptSession.sha256Hex(promptBody)
        let schemaObj: [String: Any] = [
            "schemaVersion": "1.0",
            "id": "endfield-custom-test",
            "name": "Endfield Custom Test",
            "genre": "tactical-rpg",
            "license": "Apache-2.0",
            "canonicalSystemPrompt": promptBody,
            "immutability": [
                "canonicalSystemPromptSha256": promptSHA,
                "encoding": "utf-8",
                "newlineNormalization": "lf",
                "sessionFreezePolicy": "render_once_at_session_start_and_freeze_bytes_until_explicit_reset",
                "mutationConsequence": "Reset required",
                "forbiddenDynamicInjections": ["mode", "ocr"]
            ],
            "keymapSlots": [
                [
                    "slot": "battle_skill",
                    "placeholder": "{{KEY_SKILL}}",
                    "semanticRole": "Squad Battle Skill",
                    "defaultKey": "1"
                ]
            ],
            "instructionFooter": [
                "placeholder": "{{INSTRUCTION_FOOTER}}",
                "tagName": "instruction",
                "placement": "end_of_system_message",
                "format": "<instruction>{{TASK_INSTRUCTION}}</instruction>",
                "exampleInstruction": "Complete combat encounter",
                "forbidInUserMessage": true
            ]
        ]
        let fileURL = tempDir.appendingPathComponent("endfield-custom.json")
        try JSONSerialization.data(withJSONObject: schemaObj).write(to: fileURL)

        let secretStore = InMemoryLumineSecretStore()
        let consentStore = LuminePrivacyConsentStore(userDefaults: defaults)
        let coordinator = LumineAgentCoordinator(
            userDefaults: defaults,
            secretStore: secretStore,
            consentStore: consentStore
        )

        #expect(coordinator.availablePromptTemplates.contains(where: { $0.id == "arknights-endfield" }))
        #expect(coordinator.availablePromptTemplates.contains(where: { $0.id == "wuthering-waves" }))

        let imported = try coordinator.importSchemaPromptTemplate(from: fileURL)
        #expect(imported.id == "endfield-custom-test")
        #expect(coordinator.selectedTemplateID == "endfield-custom-test")
        #expect(coordinator.availablePromptTemplates.contains(where: { $0.id == "endfield-custom-test" }))

        let reloaded = LumineAgentCoordinator(
            userDefaults: defaults,
            secretStore: secretStore,
            consentStore: consentStore
        )
        #expect(reloaded.selectedTemplateID == "endfield-custom-test")
        #expect(reloaded.customPromptTemplates.first?.id == "endfield-custom-test")

        reloaded.removeCustomPromptTemplate(id: "endfield-custom-test")
        #expect(reloaded.customPromptTemplates.isEmpty)
        #expect(reloaded.selectedTemplateID == "generic-action-rpg")
    }

    @Test
    func adaptiveReasoningAndSessionSafetyBudgetEvaluateCorrectly() {
        typealias ARInput = LumineAgentCoordinator.AdaptiveReasoningInput

        // Server forbids action-only -> always request thought
        #expect(
            LumineAgentCoordinator.shouldUseActionOnly(
                ARInput(
                    enableAdaptiveReasoning: true,
                    serverAllowsActionOnly: false,
                    turnIndex: 5,
                    isSceneCut: false,
                    consecutiveNoProgressTurns: 0,
                    turnsSinceLastThought: 1,
                    forceThinkingSteps: 10
                )
            ) == false
        )

        // Turn 0, scene cut, >= 3 no-progress turns, and cadence hit trigger thought; normal mid-turn stays action-only
        #expect(
            LumineAgentCoordinator.shouldUseActionOnly(
                ARInput(
                    enableAdaptiveReasoning: true,
                    serverAllowsActionOnly: true,
                    turnIndex: 0,
                    isSceneCut: false,
                    consecutiveNoProgressTurns: 0,
                    turnsSinceLastThought: 0,
                    forceThinkingSteps: 10
                )
            ) == false
        )
        #expect(
            LumineAgentCoordinator.shouldUseActionOnly(
                ARInput(
                    enableAdaptiveReasoning: true,
                    serverAllowsActionOnly: true,
                    turnIndex: 4,
                    isSceneCut: true,
                    consecutiveNoProgressTurns: 0,
                    turnsSinceLastThought: 2,
                    forceThinkingSteps: 10
                )
            ) == false
        )
        #expect(
            LumineAgentCoordinator.shouldUseActionOnly(
                ARInput(
                    enableAdaptiveReasoning: true,
                    serverAllowsActionOnly: true,
                    turnIndex: 4,
                    isSceneCut: false,
                    consecutiveNoProgressTurns: 3,
                    turnsSinceLastThought: 2,
                    forceThinkingSteps: 10
                )
            ) == false
        )
        #expect(
            LumineAgentCoordinator.shouldUseActionOnly(
                ARInput(
                    enableAdaptiveReasoning: true,
                    serverAllowsActionOnly: true,
                    turnIndex: 4,
                    isSceneCut: false,
                    consecutiveNoProgressTurns: 0,
                    turnsSinceLastThought: 10,
                    forceThinkingSteps: 10
                )
            ) == false
        )
        #expect(
            LumineAgentCoordinator.shouldUseActionOnly(
                ARInput(
                    enableAdaptiveReasoning: true,
                    serverAllowsActionOnly: true,
                    turnIndex: 4,
                    isSceneCut: false,
                    consecutiveNoProgressTurns: 1,
                    turnsSinceLastThought: 3,
                    forceThinkingSteps: 10
                )
            ) == true
        )

        // Session safety budget enforcement (0 = unlimited)
        #expect(
            LumineAgentCoordinator.evaluateSessionSafetyLimits(
                turnCount: 3000,
                elapsedSeconds: 10,
                maxTurns: 3000,
                maxDurationMinutes: 30
            ) != nil
        )
        #expect(
            LumineAgentCoordinator.evaluateSessionSafetyLimits(
                turnCount: 100,
                elapsedSeconds: 1800,
                maxTurns: 3000,
                maxDurationMinutes: 30
            ) != nil
        )
        #expect(
            LumineAgentCoordinator.evaluateSessionSafetyLimits(
                turnCount: 99999,
                elapsedSeconds: 99999,
                maxTurns: 0,
                maxDurationMinutes: 0
            ) == nil
        )
    }
}
