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
    func playAppPreCreates8192ByteSyntheticInputShmFileWithSafePermissions() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacOverSynthSHM-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let bundleID = "com.example.luminegame"
        let shmURL = tmpDir.appendingPathComponent("\(bundleID).shm")
        // Place a symlink decoy to confirm prepareSyntheticInputShmFile unlinks non-regular files.
        try FileManager.default.createSymbolicLink(
            at: shmURL,
            withDestinationURL: tmpDir.appendingPathComponent("decoy")
        )

        PlayApp.prepareSyntheticInputShmFile(bundleID: bundleID, in: tmpDir)

        var st = Darwin.stat()
        #expect(Darwin.lstat(shmURL.path, &st) == 0)
        #expect((st.st_mode & S_IFMT) == S_IFREG)
        #expect((st.st_mode & 0o777) == 0o600)
        #expect(st.st_size == 8192)
    }
}
