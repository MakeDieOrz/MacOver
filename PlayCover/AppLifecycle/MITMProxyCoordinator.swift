import Foundation
import Observation
import PlayCoverCore
import PlayCoverMachO
import PlayCoverNetwork
import SwiftUI

@MainActor
@Observable
final class MITMProxyCoordinator {
    let certificateStore: PerAppCertificateStore

    private(set) var activePorts: [String: UInt16] = [:]
    private(set) var capturedEntries: [String: [MITMCaptureEntry]] = [:]
    private(set) var captureRevisions: [String: UInt64] = [:]
    private(set) var certificateRevisions: [String: Int] = [:]

    @ObservationIgnored private var servers: [String: LocalMITMProxyServer] = [:]
    @ObservationIgnored private var captureStores: [String: TrafficCaptureStore] = [:]
    @ObservationIgnored private var observerTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var launchGenerations: [String: UInt64] = [:]
    @ObservationIgnored private var activeClientPIDs: [String: Set<pid_t>] = [:]
    @ObservationIgnored private var lastAppliedServerConfig: [String: MITMServerConfiguration] = [:]
    @ObservationIgnored private var lastSyncedCertInjectState: [String: Bool] = [:]
    @ObservationIgnored private var lastAppliedCertRevision: [String: Int] = [:]
    @ObservationIgnored private var liveConfigVersions: [String: UInt64] = [:]
    @ObservationIgnored private var pendingCertSyncTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var cachedDryRunEngine: (patterns: [String], engine: CanonicalNetworkRuleEngine)?

    init(
        certificatesBaseURL: URL = PlayTools.playCoverContainer.appendingPathComponent("Certificates"),
        appSettingsBaseURL: URL = PlayTools.playCoverContainer.appendingPathComponent("App Settings")
    ) {
        self.certificateStore = PerAppCertificateStore(
            certificatesBaseURL: certificatesBaseURL,
            appSettingsBaseURL: appSettingsBaseURL
        )
    }

    func bumpCertificateRevision(for bundleID: String) {
        certificateRevisions[bundleID, default: 0] += 1
    }

    func existingCaptureStore(for bundleID: String) -> TrafficCaptureStore? {
        captureStores[bundleID]
    }

    func captureStore(for bundleID: String) -> TrafficCaptureStore {
        if let existing = captureStores[bundleID] {
            return existing
        }
        let store = TrafficCaptureStore(bundleID: bundleID)
        captureStores[bundleID] = store
        return store
    }

    func entries(for bundleID: String) -> [MITMCaptureEntry] {
        capturedEntries[bundleID] ?? []
    }

    func entry(id: UUID, for bundleID: String) -> MITMCaptureEntry? {
        captureStores[bundleID]?.entry(id: id)
            ?? capturedEntries[bundleID]?.first(where: { $0.id == id })
    }

    func clearCaptures(for bundleID: String) {
        let store = captureStore(for: bundleID)
        store.clear()
        let snap = store.snapshot()
        capturedEntries[bundleID] = snap.entries
        captureRevisions[bundleID] = snap.revision
    }

    func appendPreviewEntry(_ entry: MITMCaptureEntry) {
        let store = captureStore(for: entry.bundleID)
        store.append(entry)
        let snap = store.snapshot()
        capturedEntries[entry.bundleID] = snap.entries
        captureRevisions[entry.bundleID] = snap.revision
    }

    func exportHAR(for bundleID: String, redactSensitive: Bool = true) throws -> Data {
        try captureStore(for: bundleID).exportHAR(redactSensitive: redactSensitive)
    }

    func webSocketFrames(for bundleID: String, entryID: UUID) -> [MITMWebSocketFrame] {
        existingCaptureStore(for: bundleID)?.webSocketFrames(for: entryID) ?? []
    }

    func statsSnapshot(for bundleID: String) -> MITMNetworkStatsSnapshot? {
        existingCaptureStore(for: bundleID)?.statsSnapshot()
    }

    func dryRunRules(method: String, urlString: String, settings: AppSettingsData) -> NetworkRuleDryRunResult {
        let engine: CanonicalNetworkRuleEngine
        if let cached = cachedDryRunEngine, cached.patterns == settings.blockedURLPatterns {
            engine = cached.engine
        } else {
            let compiled = CanonicalNetworkRuleEngine(rawPatterns: settings.blockedURLPatterns)
            cachedDryRunEngine = (settings.blockedURLPatterns, compiled)
            engine = compiled
        }
        return engine.dryRun(
            method: method,
            urlString: urlString,
            enableNetworkRules: settings.enableNetworkRules,
            networkBlockMock200: settings.networkBlockMock200,
            mitmAllHosts: settings.mitmAllHosts,
            mitmHostPatterns: settings.mitmHostPatterns,
            rewriteRules: settings.networkRewriteRules
        )
    }

    func replay(
        entryID: UUID,
        for bundleID: String,
        overrides: MITMReplayOverrides = MITMReplayOverrides(),
        allowSensitiveHeaders: Bool = false,
        blockLoopbackTargets: Bool = true
    ) async throws -> MITMCaptureEntry {
        let store = captureStore(for: bundleID)
        let cachedEntry = capturedEntries[bundleID]?.first(where: { $0.id == entryID })
        guard let targetEntry = store.entry(id: entryID) ?? cachedEntry else {
            throw NetworkReplayError.invalidURL("Entry not found: \(entryID.uuidString)")
        }
        let customAnchors = certificateStore.enabledCustomAnchorDERs(for: bundleID)
        let replayed = try await NetworkReplayClient.replay(
            entry: targetEntry,
            overrides: overrides,
            upstreamCustomAnchorDERs: customAnchors,
            captureStore: store,
            allowSensitiveHeaders: allowSensitiveHeaders,
            blockLoopbackTargets: blockLoopbackTargets
        )
        if observerTasks[bundleID] == nil {
            let snap = store.snapshot()
            capturedEntries[bundleID] = snap.entries
            captureRevisions[bundleID] = snap.revision
        }
        return replayed
    }

    func syncCertificates(for bundleID: String, settings: AppSettingsData) {
        let shouldInject = settings.enableCustomCertificates || settings.networkProxyMode == "builtInMITM"
        do {
            try certificateStore.syncRuntimeCertificates(for: bundleID, enabled: shouldInject)
            lastSyncedCertInjectState[bundleID] = shouldInject
            bumpCertificateRevision(for: bundleID)
            if servers[bundleID] != nil {
                Task { [weak self] in
                    await self?.reloadRootCAIfNeeded(for: bundleID)
                }
            }
        } catch {
            PlayCoverDiagnostics.log(
                "Failed to sync runtime certificates for \(bundleID): \(error.localizedDescription)",
                isError: true
            )
        }
    }

    func updateAllowedClientPID(_ pid: pid_t?, for bundleID: String) async {
        guard !bundleID.isEmpty else { return }
        if let pid, pid > 0 {
            let pids: Set<pid_t> = [pid]
            activeClientPIDs[bundleID] = pids
            if let server = servers[bundleID] {
                await server.updateAllowedClientPIDs(pids)
            }
        } else {
            activeClientPIDs.removeValue(forKey: bundleID)
            if let server = servers[bundleID] {
                await server.updateAllowedClientPIDs(nil)
            }
        }
    }

    private func bumpLaunchGeneration(for bundleID: String) -> UInt64 {
        let next = (launchGenerations[bundleID] ?? 0) &+ 1
        launchGenerations[bundleID] = next
        return next
    }

    func prepareForLaunch(app: PlayApp, safeModeOneShot: Bool) async throws {
        let bundleID = app.info.bundleIdentifier
        guard !bundleID.isEmpty else { return }
        let generation = bumpLaunchGeneration(for: bundleID)

        if safeModeOneShot {
            await stopServer(for: bundleID)
            guard launchGenerations[bundleID] == generation else { return }
            try? certificateStore.syncRuntimeCertificates(for: bundleID, enabled: false)
            lastSyncedCertInjectState[bundleID] = false
            if app.settings.settings.mitmRuntimePort != 0 {
                app.settings.update { $0.mitmRuntimePort = 0 }
                _ = app.settings.flush()
            }
            return
        }

        let currentSettings = app.settings.settings
        if currentSettings.networkProxyMode != "builtInMITM" {
            if !currentSettings.enableCustomCertificates,
               servers[bundleID] == nil,
               lastSyncedCertInjectState[bundleID] == false,
               currentSettings.mitmRuntimePort == 0 {
                _ = ensureFlowObserver(for: bundleID)
                return
            }
            await stopServer(for: bundleID)
            guard launchGenerations[bundleID] == generation else { return }
            _ = ensureFlowObserver(for: bundleID)
            try? certificateStore.syncRuntimeCertificates(
                for: bundleID,
                enabled: currentSettings.enableCustomCertificates
            )
            lastSyncedCertInjectState[bundleID] = currentSettings.enableCustomCertificates
            if currentSettings.mitmRuntimePort != 0 {
                app.settings.update { $0.mitmRuntimePort = 0 }
                _ = app.settings.flush()
            }
            return
        }

        await stopServer(for: bundleID)
        guard launchGenerations[bundleID] == generation else { return }

        let rootCA = try certificateStore.ensureBuiltInRootCA(for: bundleID)
        try certificateStore.syncRuntimeCertificates(for: bundleID, enabled: true)
        lastSyncedCertInjectState[bundleID] = true
        bumpCertificateRevision(for: bundleID)

        let store = captureStore(for: bundleID)
        let serverConfig = makeServerConfiguration(bundleID: bundleID, settings: currentSettings)
        let customAnchors = certificateStore.enabledCustomAnchorDERs(for: bundleID)
        let server = try LocalMITMProxyServer(
            rootCertificateDER: rootCA.certificateDER,
            rootPrivateKeyDER: rootCA.privateKeyDER,
            configuration: serverConfig,
            captureStore: store,
            upstreamCustomAnchorDERs: customAnchors,
            allowedClientPIDs: activeClientPIDs[bundleID],
            allowedClientAppBundleURL: app.url
        )

        let boundPort = try await server.start()
        guard launchGenerations[bundleID] == generation else {
            await server.stop()
            return
        }
        servers[bundleID] = server
        lastAppliedServerConfig[bundleID] = serverConfig
        lastAppliedCertRevision[bundleID] = certificateRevisions[bundleID] ?? 0
        activePorts[bundleID] = boundPort
        attachCaptureObserver(for: bundleID, store: store)

        app.settings.update { $0.mitmRuntimePort = Int(boundPort) }
        _ = app.settings.flush()
    }

    func handleAppTermination(bundleID: String, settings: AppSettings) async {
        _ = bumpLaunchGeneration(for: bundleID)
        activeClientPIDs.removeValue(forKey: bundleID)
        await stopServer(for: bundleID)
        if settings.settings.mitmRuntimePort != 0 {
            settings.update { $0.mitmRuntimePort = 0 }
            _ = settings.flush()
        }
    }

    func stopAllServers(apps: [PlayApp]) async {
        let bundleIDs = Set(Array(servers.keys) + Array(launchGenerations.keys) + apps.map(\.info.bundleIdentifier))
        for bundleID in bundleIDs where !bundleID.isEmpty {
            _ = bumpLaunchGeneration(for: bundleID)
            activeClientPIDs.removeValue(forKey: bundleID)
            await stopServer(for: bundleID)
        }
        for app in apps where app.settings.settings.mitmRuntimePort != 0 {
            app.settings.update { $0.mitmRuntimePort = 0 }
            _ = app.settings.flush()
        }
    }

    func prepareForHostTermination(apps: [PlayApp]) {
        for bundleID in launchGenerations.keys {
            _ = bumpLaunchGeneration(for: bundleID)
            liveConfigVersions[bundleID, default: 0] &+= 1
        }
        activeClientPIDs.removeAll()
        for app in apps where app.settings.settings.mitmRuntimePort != 0 {
            app.settings.update { $0.mitmRuntimePort = 0 }
            _ = app.settings.flush()
        }
        let runningServers = Array(servers.values)
        for task in observerTasks.values {
            task.cancel()
        }
        observerTasks.removeAll()
        servers.removeAll()
        activePorts.removeAll()
        lastAppliedServerConfig.removeAll()
        lastAppliedCertRevision.removeAll()
        for server in runningServers {
            server.stopImmediately()
        }
    }

    func updateLiveConfiguration(for bundleID: String, settings: AppSettingsData) async {
        let version = (liveConfigVersions[bundleID] ?? 0) &+ 1
        liveConfigVersions[bundleID] = version

        while let priorCertSync = pendingCertSyncTasks[bundleID] {
            await priorCertSync.value
            guard liveConfigVersions[bundleID] == version else { return }
        }

        let shouldInject = settings.enableCustomCertificates || settings.networkProxyMode == "builtInMITM"
        if lastSyncedCertInjectState[bundleID] != shouldInject {
            let store = certificateStore
            let syncTask = Task { @MainActor [weak self] in
                let syncSucceeded = await Task.detached(priority: .userInitiated) {
                    do {
                        try store.syncRuntimeCertificates(for: bundleID, enabled: shouldInject)
                        return true
                    } catch {
                        PlayCoverDiagnostics.log(
                            "Failed to sync runtime certificates for \(bundleID): \(error.localizedDescription)",
                            isError: true
                        )
                        return false
                    }
                }.value
                if syncSucceeded {
                    self?.lastSyncedCertInjectState[bundleID] = shouldInject
                    self?.bumpCertificateRevision(for: bundleID)
                }
                self?.pendingCertSyncTasks.removeValue(forKey: bundleID)
            }
            pendingCertSyncTasks[bundleID] = syncTask
            await syncTask.value
            guard liveConfigVersions[bundleID] == version else { return }
        }

        guard let server = servers[bundleID] else { return }
        let serverConfig = makeServerConfiguration(bundleID: bundleID, settings: settings)
        if lastAppliedServerConfig[bundleID] != serverConfig {
            lastAppliedServerConfig[bundleID] = serverConfig
            await server.updateConfiguration(serverConfig)
            guard liveConfigVersions[bundleID] == version else { return }
        }
        let currentRev = certificateRevisions[bundleID] ?? 0
        if lastAppliedCertRevision[bundleID] != currentRev {
            lastAppliedCertRevision[bundleID] = currentRev
            await reloadRootCAIfNeeded(for: bundleID)
        }
    }

    private func reloadRootCAIfNeeded(for bundleID: String) async {
        guard let server = servers[bundleID] else {
            return
        }
        lastAppliedCertRevision[bundleID] = certificateRevisions[bundleID] ?? 0
        let customAnchors = certificateStore.enabledCustomAnchorDERs(for: bundleID)
        await server.updateUpstreamCustomAnchors(customAnchors)

        let material: (record: AppCertificateRecord, certificateDER: Data, privateKeyDER: Data)
        if let existing = certificateStore.builtInRootCAMaterial(for: bundleID) {
            material = existing
        } else {
            do {
                material = try certificateStore.ensureBuiltInRootCA(for: bundleID)
                try certificateStore.syncRuntimeCertificates(for: bundleID, enabled: true)
                bumpCertificateRevision(for: bundleID)
            } catch {
                PlayCoverDiagnostics.log(
                    "Failed to regenerate deleted MITM Root CA for \(bundleID): \(error.localizedDescription)",
                    isError: true
                )
                return
            }
        }
        do {
            try await server.updateRootCA(
                certificateDER: material.certificateDER,
                privateKeyDER: material.privateKeyDER
            )
        } catch {
            PlayCoverDiagnostics.log(
                "Failed to reload MITM Root CA for \(bundleID): \(error.localizedDescription)",
                isError: true
            )
        }
    }

    private func stopServer(for bundleID: String) async {
        liveConfigVersions[bundleID, default: 0] &+= 1
        observerTasks[bundleID]?.cancel()
        observerTasks.removeValue(forKey: bundleID)
        if let server = servers.removeValue(forKey: bundleID) {
            await server.stop()
        }
        lastAppliedServerConfig.removeValue(forKey: bundleID)
        lastAppliedCertRevision.removeValue(forKey: bundleID)
        activePorts.removeValue(forKey: bundleID)
    }

    @discardableResult
    func ensureFlowObserver(for bundleID: String) -> TrafficCaptureStore {
        let store = captureStore(for: bundleID)
        if observerTasks[bundleID] == nil {
            attachCaptureObserver(for: bundleID, store: store)
        }
        return store
    }

    private func attachCaptureObserver(for bundleID: String, store: TrafficCaptureStore) {
        observerTasks[bundleID]?.cancel()
        observerTasks[bundleID] = Task { [weak self] in
            let stream = store.snapshotUpdates()
            for await snapshot in stream {
                if Task.isCancelled { break }
                guard let self else { break }
                self.capturedEntries[bundleID] = snapshot.entries
                self.captureRevisions[bundleID] = snapshot.revision
            }
        }
    }

    private func makeServerConfiguration(bundleID: String, settings: AppSettingsData) -> MITMServerConfiguration {
        let clampedPort = max(0, min(65_535, settings.mitmPort))
        return MITMServerConfiguration(
            bundleID: bundleID,
            listenPort: UInt16(clampedPort),
            mitmAllHosts: settings.mitmAllHosts,
            mitmHostPatterns: settings.mitmHostPatterns,
            enableNetworkRules: settings.enableNetworkRules,
            networkBlockMock200: settings.networkBlockMock200,
            blockedURLPatterns: settings.blockedURLPatterns,
            rewriteRules: settings.networkRewriteRules,
            captureBodies: settings.mitmCaptureBodies,
            blockLoopbackTargets: !settings.mitmAllowLoopbackMapRemote
        )
    }
}
