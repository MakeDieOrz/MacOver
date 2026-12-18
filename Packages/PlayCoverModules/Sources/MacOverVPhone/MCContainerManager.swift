//
//  MCContainerManager.swift
//  MacOverVPhone
//

import CryptoKit
import Darwin
import Foundation
import Security
import Synchronization

public final class MCContainerManager: Sendable {
    public let toolchain: MCVPhoneToolchainManager
    public let store: MCContainerStore
    public let driver: any MCContainerBackendDriver
    public let preflightService: MCHostPreflightService
    private let builder: MCCoverfileBuilder
    private let allocatePort: @Sendable () throws -> UInt16
    private let generateToken: @Sendable () throws -> String
    private let activeBootingIDs = Mutex<Set<String>>([])

    public convenience init(
        toolchain: MCVPhoneToolchainManager = MCVPhoneToolchainManager(),
        executor: any MCVPhoneCommandExecuting = MCProcessVPhoneCLIExecutor(),
        socketClient: any MCVPhoneSocketControlling = MCVPhoneSocketClient(),
        probe: MCHostSystemProbe = .live
    ) {
        let store = MCContainerStore(runtimeRootURL: toolchain.config.runtimeRootURL)
        let driver = MCVPhoneBackendDriver(
            toolchain: toolchain,
            executor: executor,
            socketClient: socketClient
        )
        let preflight = MCHostPreflightService(
            toolchain: toolchain,
            executor: executor,
            probe: probe
        )
        self.init(
            toolchain: toolchain,
            store: store,
            driver: driver,
            preflightService: preflight
        )
    }

    public init(
        toolchain: MCVPhoneToolchainManager,
        store: MCContainerStore,
        driver: any MCContainerBackendDriver,
        preflightService: MCHostPreflightService,
        allocatePort: @escaping @Sendable () throws -> UInt16 = MCContainerManager.allocateEphemeralLoopbackPort,
        generateToken: @escaping @Sendable () throws -> String = MCContainerManager.generateRandomHexToken
    ) {
        self.toolchain = toolchain
        self.store = store
        self.driver = driver
        self.preflightService = preflightService
        self.allocatePort = allocatePort
        self.generateToken = generateToken
        self.builder = MCCoverfileBuilder(
            store: store,
            driver: driver,
            allocatePort: allocatePort,
            generateToken: generateToken
        )
    }

    // MARK: - Host & Bundles

    public func hostPreflight(runCLIPreflight: Bool = true) async -> MCHostPreflightReport {
        await preflightService.check(runCLIPreflight: runCLIPreflight)
    }

    public func listBundles() -> [MCVPhoneBundleInfo] {
        toolchain.listBundles()
    }

    public func useBundle(at pathOrVersion: String) throws -> MCVPhoneBundleInfo {
        try toolchain.useBundle(at: pathOrVersion)
    }

    public func verifyBundle(at path: String? = nil) throws -> MCVPhoneBundleInfo {
        try toolchain.verifyBundle(at: path)
    }

    // MARK: - Images

    public func pullImage(
        spec: String,
        tag: String? = nil,
        deviceModel: String = "iPhone17,3",
        cpu: Int = 6,
        memoryMB: Int = 6144,
        diskGB: Int = 64
    ) async throws -> MCImageRecord {
        let resolvedRef = MCContainerStore.normalizedImageReference(tag ?? spec)
        let imageID = Self.sha256Hex("base|\(spec)|\(deviceModel)|\(cpu)|\(memoryMB)|\(diskGB)")
        let vmDirName = "img-\(String(imageID.prefix(12)))"

        try await driver.prepareBaseVM(
            MCPrepareBaseVMRequest(
                vmName: vmDirName,
                spec: spec,
                deviceModel: deviceModel,
                cpu: cpu,
                memoryMB: memoryMB,
                diskGB: diskGB,
                noTemplate: false
            )
        )

        let record = MCImageRecord(
            id: imageID,
            references: [resolvedRef],
            baseSpec: spec,
            deviceModel: deviceModel,
            vmDirName: vmDirName,
            parentImageID: nil,
            layerDigest: imageID,
            labels: ["org.macover.base": spec],
            entrypointApp: nil,
            defaultCPU: cpu,
            defaultMemoryMB: memoryMB,
            defaultDiskGB: diskGB,
            createdAt: Date()
        )
        try store.saveImage(record)
        return record
    }

    public func buildImage(
        coverfileURL: URL,
        contextDirectory: URL,
        tag: String,
        noCache: Bool = false,
        onProgress: (@Sendable (MCBuildProgressEvent) -> Void)? = nil
    ) async throws -> MCImageRecord {
        try await builder.build(
            coverfileURL: coverfileURL,
            contextDirectory: contextDirectory,
            tag: tag,
            noCache: noCache,
            onProgress: onProgress
        )
    }

    public func listImages() throws -> [MCImageRecord] {
        try store.listImages()
    }

    public func loadAllStoreSnapshots() throws -> (
        images: [MCImageRecord],
        containers: [MCContainerRecord],
        installedApps: [MCInstalledContainerAppRecord]
    ) {
        let snap = try store.loadAllSnapshots()
        return (snap.images, snap.containers, snap.containerApps)
    }

    public func tagImage(source: String, target: String) throws -> MCImageRecord {
        let image = try store.resolveImage(source)
        return try store.tagImage(id: image.id, addReference: target)
    }

    public func removeImage(reference: String, force: Bool = false) async throws {
        let image = try store.resolveImage(reference)
        let containers = try store.listContainers()
        let referencing = containers.filter { $0.imageID == image.id }
        if !referencing.isEmpty && !force {
            throw MCRuntimeError.imageInUse(image.shortID)
        }
        if force {
            for container in referencing {
                try await removeContainer(reference: container.id, force: true)
            }
        }
        try? await driver.deleteVM(vmName: image.vmDirName)
        try store.deleteImage(id: image.id)
    }

    public func saveImage(
        reference: String,
        outputURL: URL,
        maxCompression: Bool = false
    ) async throws {
        let image = try store.resolveImage(reference)
        try await driver.exportVM(
            vmName: image.vmDirName,
            outputArchiveURL: outputURL,
            maxCompression: maxCompression
        )
    }

    public func loadImage(archiveURL: URL, tag: String) async throws -> MCImageRecord {
        let normalizedTag = MCContainerStore.normalizedImageReference(tag)
        let rawImport = "import|\(archiveURL.path)|\(Date().timeIntervalSince1970)|\(UUID().uuidString)"
        let archiveHash = Self.sha256Hex(rawImport)
        let vmDirName = "img-\(String(archiveHash.prefix(12)))"
        try await driver.importVM(archiveURL: archiveURL, targetVMName: vmDirName)

        let record = MCImageRecord(
            id: archiveHash,
            references: [normalizedTag],
            baseSpec: "imported",
            deviceModel: "iPhone17,3",
            vmDirName: vmDirName,
            parentImageID: nil,
            layerDigest: archiveHash,
            labels: ["org.macover.imported": archiveURL.lastPathComponent],
            createdAt: Date()
        )
        try store.saveImage(record)
        return record
    }

    public func pruneImages() async throws -> [String] {
        let images = try store.listImages()
        let containers = try store.listContainers()
        let activeImageIDs = Set(containers.map(\.imageID))
        var removed: [String] = []
        for image in images where image.references.isEmpty && !activeImageIDs.contains(image.id) {
            try? await driver.deleteVM(vmName: image.vmDirName)
            try store.deleteImage(id: image.id)
            removed.append(image.shortID)
        }
        return removed
    }

    // MARK: - Containers

    public func createContainer(options: MCContainerCreateOptions) async throws -> MCContainerRecord {
        let image = try store.resolveImage(options.imageReference)
        let containerID = Self.sha256Hex("ctr|\(image.id)|\(UUID().uuidString)")
        let shortID = String(containerID.prefix(12))
        let containerName = options.name?.trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfEmpty ?? "mc-\(shortID)"
        let vmName = "ctr-\(shortID)"

        let existing = try store.listContainers()
        if existing.contains(where: { $0.name == containerName }) {
            throw MCRuntimeError.duplicateName(containerName)
        }

        let cpu = options.cpu ?? image.defaultCPU
        let memoryMB = options.memoryMB ?? image.defaultMemoryMB
        let diskGB = options.diskGB ?? image.defaultDiskGB

        if options.isolatedKeys {
            try await driver.prepareBaseVM(
                MCPrepareBaseVMRequest(
                    vmName: vmName,
                    spec: image.baseSpec,
                    deviceModel: image.deviceModel,
                    cpu: cpu,
                    memoryMB: memoryMB,
                    diskGB: diskGB,
                    noTemplate: true
                )
            )
        } else {
            try await driver.cloneVM(
                sourceVMName: image.vmDirName,
                targetVMName: vmName,
                newIdentity: true
            )
        }

        var mergedLabels = image.labels
        for (k, v) in options.labels {
            mergedLabels[k] = v
        }

        let record = MCContainerRecord(
            id: containerID,
            name: containerName,
            imageID: image.id,
            imageReference: options.imageReference,
            vmName: vmName,
            state: .created,
            mode: options.mode,
            cpu: cpu,
            memoryMB: memoryMB,
            diskGB: diskGB,
            isolatedKeys: options.isolatedKeys,
            autoRemove: options.autoRemove,
            apiPort: nil,
            socketPath: driver.socketPath(forVMNamed: vmName),
            labels: mergedLabels,
            entrypointApp: image.entrypointApp,
            createdAt: Date()
        )
        do {
            try store.saveContainer(record)
        } catch {
            let drv = driver
            await Task.detached(priority: .utility) {
                try? await drv.deleteVM(vmName: vmName)
            }.value
            throw error
        }
        return record
    }

    public func startContainer(
        reference: String,
        mode: MCContainerExecutionMode? = nil
    ) async throws -> MCContainerRecord {
        var container = try await ensureFreshContainerState(try store.resolveContainer(reference))
        guard container.state == .created || container.state == .stopped || container.state == .failed else {
            throw MCRuntimeError.invalidStateTransition(
                current: container.state,
                expected: "created, stopped, or failed"
            )
        }

        let inserted = activeBootingIDs.withLock { $0.insert(container.id).inserted }
        guard inserted else {
            throw MCRuntimeError.invalidStateTransition(
                current: .booting,
                expected: "created, stopped, or failed"
            )
        }
        defer { _ = activeBootingIDs.withLock { $0.remove(container.id) } }

        let effectiveMode = mode ?? container.mode
        let port = try allocatePort()
        let token = try generateToken()
        try store.writeRuntimeToken(token, forContainerID: container.id)

        container.state = .booting
        container.mode = effectiveMode
        container.apiPort = port
        try store.saveContainer(container)

        let launchRequest = MCVMLaunchRequest(
            vmName: container.vmName,
            mode: effectiveMode,
            cpu: container.cpu,
            memoryMB: container.memoryMB,
            apiPort: port,
            apiToken: token
        )

        do {
            do {
                try await driver.launchVM(launchRequest)
            } catch let MCRuntimeError.commandFailed(_, _, stderr)
                where stderr.localizedCaseInsensitiveContains("already running") {
                try? await driver.stopVM(vmName: container.vmName)
                try await driver.launchVM(launchRequest)
            }

            let daemon = try driver.daemonClient(port: port, token: token)
            guard await waitForDaemonReady(daemon, timeoutSeconds: 45) else {
                throw MCRuntimeError.daemonUnavailable(
                    "Timed out waiting for guest vphoned readiness on \(container.name) (127.0.0.1:\(port))."
                )
            }

            container.state = .running
            container.startedAt = Date()
            try store.saveContainer(container)
            return container
        } catch {
            let drv = driver
            let vmName = container.vmName
            let ctrID = container.id
            let st = store
            await Task.detached(priority: .utility) {
                try? await drv.stopVM(vmName: vmName)
                _ = try? st.updateContainerIfStateMatches(id: ctrID, expectedState: .booting) { rec in
                    rec.state = .failed
                    rec.apiPort = nil
                }
                st.removeRuntimeToken(forContainerID: ctrID)
            }.value
            throw error
        }
    }

    public func runContainer(options: MCContainerRunOptions) async throws -> MCContainerRecord {
        let created = try await createContainer(options: options.createOptions)
        let running = try await startContainer(reference: created.id, mode: options.createOptions.mode)
        let daemon = try daemonClient(for: running)

        if let ipaPath = options.ipaPath {
            let ipaURL = URL(fileURLWithPath: (ipaPath as NSString).expandingTildeInPath)
            _ = try await appInstall(containerRef: running.id, ipaURL: ipaURL)
        }
        if options.launchEntrypoint, let entryApp = running.entrypointApp, !entryApp.isEmpty {
            try await daemon.appLaunch(bundleID: entryApp)
        }
        return running
    }

    public func stopContainer(reference: String) async throws -> MCContainerRecord {
        var container = try await ensureFreshContainerState(try store.resolveContainer(reference))
        if container.state == .stopped {
            if container.autoRemove {
                return try await finalizeAutoRemovedContainer(container)
            }
            return container
        }
        guard container.state == .running
            || container.state == .paused
            || container.state == .booting
            || container.state == .stopping else {
            throw MCRuntimeError.invalidStateTransition(
                current: container.state,
                expected: "running, paused, booting, or stopping"
            )
        }

        let previousState = container.state
        container.state = .stopping
        try store.saveContainer(container)

        do {
            try await driver.stopVM(vmName: container.vmName)
        } catch {
            if await isContainerReachable(container) {
                container.state = previousState
                try? store.saveContainer(container)
                throw error
            }
        }
        store.removeRuntimeToken(forContainerID: container.id)

        if container.autoRemove {
            return try await finalizeAutoRemovedContainer(container)
        }

        container.state = .stopped
        container.apiPort = nil
        container.stoppedAt = Date()
        try store.saveContainer(container)
        return container
    }

    private func finalizeAutoRemovedContainer(_ container: MCContainerRecord) async throws -> MCContainerRecord {
        var updated = container
        try? await driver.deleteVM(vmName: updated.vmName)
        try store.deleteContainer(id: updated.id)
        updated.state = .stopped
        updated.apiPort = nil
        updated.stoppedAt = Date()
        return updated
    }

    public func pauseContainer(reference: String) async throws -> MCContainerRecord {
        var container = try store.resolveContainer(reference)
        guard container.state == .running else {
            throw MCRuntimeError.invalidStateTransition(current: container.state, expected: "running")
        }
        try await driver.pauseVM(vmName: container.vmName)
        container.state = .paused
        try store.saveContainer(container)
        return container
    }

    public func unpauseContainer(reference: String) async throws -> MCContainerRecord {
        var container = try store.resolveContainer(reference)
        guard container.state == .paused else {
            throw MCRuntimeError.invalidStateTransition(current: container.state, expected: "paused")
        }
        try await driver.resumeVM(vmName: container.vmName)
        container.state = .running
        try store.saveContainer(container)
        return container
    }

    public func removeContainer(reference: String, force: Bool = false) async throws {
        let container = try store.resolveContainer(reference)
        if container.state == .running
            || container.state == .paused
            || container.state == .booting
            || container.state == .stopping {
            guard force else {
                throw MCRuntimeError.invalidStateTransition(
                    current: container.state,
                    expected: "stopped, created, or failed (or pass --force)"
                )
            }
            try? await driver.stopVM(vmName: container.vmName)
        }
        try? await driver.deleteVM(vmName: container.vmName)
        try store.removeAllContainerApps(forContainerID: container.id)
        try store.deleteContainer(id: container.id)
    }

    public func listContainers(all: Bool = true) throws -> [MCContainerRecord] {
        let containers = try store.listContainers()
        if all { return containers }
        return containers.filter {
            $0.state == .running || $0.state == .paused || $0.state == .booting || $0.state == .stopping
        }
    }

    /// Probes active containers via `vphone.sock` (and fallback `/v1/health`), marking unreachable ones stopped.
    public func reconcileContainers() async throws -> [MCContainerRecord] {
        let existing = try store.listContainers()
        guard !existing.isEmpty else { return [] }

        let hasPaused = existing.contains { $0.state == .paused }
        let preloadedVMs: [MCVPhoneVMInfo]? = hasPaused ? (try? await driver.listVMs()) : nil

        return try await withThrowingTaskGroup(of: (Int, MCContainerRecord).self) { group in
            for (index, container) in existing.enumerated() {
                group.addTask {
                    let fresh = try await self.ensureFreshContainerState(container, preloadedVMs: preloadedVMs)
                    return (index, fresh)
                }
            }
            var ordered: [MCContainerRecord?] = Array(repeating: nil, count: existing.count)
            for try await (index, record) in group {
                ordered[index] = record
            }
            return ordered.compactMap { $0 }
        }
    }

    /// Stops all currently running, paused, booting, or stopping containers on a best-effort basis.
    @discardableResult
    public func stopAllRunningContainers() async -> [String] {
        let current = (try? await reconcileContainers()) ?? (try? store.listContainers()) ?? []
        let active = current.filter {
            $0.state == .running || $0.state == .paused || $0.state == .booting || $0.state == .stopping
        }
        return await withTaskGroup(of: String?.self, returning: [String].self) { group in
            for container in active {
                group.addTask {
                    guard (try? await self.stopContainer(reference: container.id)) != nil else {
                        return nil
                    }
                    return container.id
                }
            }
            var stoppedIDs: [String] = []
            for await stoppedID in group {
                if let stoppedID {
                    stoppedIDs.append(stoppedID)
                }
            }
            return stoppedIDs
        }
    }

    private func isContainerReachable(_ container: MCContainerRecord) async -> Bool {
        let socketClient = driver.socketClient()
        let socketPath = container.socketPath
        let socketPingOK = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let ok = (try? socketClient.ping(socketPath: socketPath)) == true
                continuation.resume(returning: ok)
            }
        }
        if socketPingOK {
            return true
        }
        if let daemon = try? daemonClient(for: container),
           (try? await daemon.health()) == true {
            return true
        }
        return false
    }

    private func ensureFreshContainerState(
        _ container: MCContainerRecord,
        preloadedVMs: [MCVPhoneVMInfo]? = nil
    ) async throws -> MCContainerRecord {
        let needsProbe = container.state == .running
            || container.state == .booting
            || container.state == .paused
            || container.state == .stopping
        guard needsProbe else {
            return container
        }
        if container.state == .booting && activeBootingIDs.withLock({ $0.contains(container.id) }) {
            return container
        }
        if container.state == .paused {
            let vms: [MCVPhoneVMInfo]?
            if let preloadedVMs {
                vms = preloadedVMs
            } else {
                vms = try? await driver.listVMs()
            }
            if let vms,
               let vmInfo = vms.first(where: { $0.name == container.vmName }) {
                if vmInfo.state?.lowercased() != "stopped" {
                    return container
                }
            } else {
                return container
            }
        }
        guard !(await isContainerReachable(container)) else {
            return container
        }
        guard !activeBootingIDs.withLock({ $0.contains(container.id) }) else {
            return container
        }
        let stoppedAt = Date()
        if let updated = try store.updateContainerIfStateMatches(
            id: container.id,
            expectedState: container.state,
            mutate: { rec in
                rec.state = .stopped
                rec.apiPort = nil
                rec.stoppedAt = stoppedAt
            }
        ) {
            store.removeRuntimeToken(forContainerID: updated.id)
            return updated
        }
        return (try? store.resolveContainer(container.id)) ?? container
    }

    private func waitForDaemonReady(
        _ daemon: any MCVPhoneDaemonControlling,
        timeoutSeconds: TimeInterval = 45
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        let backoffNs: [UInt64] = [100_000_000, 150_000_000, 250_000_000, 500_000_000]
        var attempt = 0
        while !Task.isCancelled && Date() < deadline {
            if (try? await daemon.health()) == true,
               (try? await daemon.methodsList()) != nil {
                return true
            }
            if Task.isCancelled || Date() >= deadline {
                break
            }
            let sleepNs = backoffNs[min(attempt, backoffNs.count - 1)]
            attempt += 1
            do {
                try await Task.sleep(nanoseconds: sleepNs)
            } catch is CancellationError {
                break
            } catch {
                break
            }
        }
        return false
    }

    public func inspectContainer(reference: String) throws -> MCContainerRecord {
        try store.resolveContainer(reference)
    }

    public func commitContainer(reference: String, newTag: String) async throws -> MCImageRecord {
        let container = try await ensureFreshContainerState(try store.resolveContainer(reference))
        guard container.state == .stopped else {
            throw MCRuntimeError.invalidStateTransition(current: container.state, expected: "stopped")
        }

        let normalizedTag = MCContainerStore.normalizedImageReference(newTag)
        let imageID = Self.sha256Hex("commit|\(container.id)|\(Date().timeIntervalSince1970)|\(UUID().uuidString)")
        let vmDirName = "img-\(String(imageID.prefix(12)))"

        try await driver.cloneVM(
            sourceVMName: container.vmName,
            targetVMName: vmDirName,
            newIdentity: false
        )

        let sourceImage = try? store.resolveImage(container.imageID)
        let committed = MCImageRecord(
            id: imageID,
            references: [normalizedTag],
            baseSpec: sourceImage?.baseSpec ?? "committed",
            deviceModel: sourceImage?.deviceModel ?? "iPhone17,3",
            vmDirName: vmDirName,
            parentImageID: container.imageID,
            layerDigest: imageID,
            labels: container.labels,
            entrypointApp: container.entrypointApp,
            defaultCPU: container.cpu,
            defaultMemoryMB: container.memoryMB,
            defaultDiskGB: container.diskGB,
            createdAt: Date()
        )
        try store.saveImage(committed)
        return committed
    }

    // MARK: - Checkpoints

    public func checkpointCreate(containerRef: String, name: String) async throws {
        let container = try await ensureFreshContainerState(try store.resolveContainer(containerRef))
        guard container.state == .stopped || container.state == .created else {
            throw MCRuntimeError.invalidStateTransition(
                current: container.state,
                expected: "created or stopped"
            )
        }
        try await driver.snapshotCreate(vmName: container.vmName, snapshotName: name)
    }

    public func checkpointList(containerRef: String) async throws -> [MCContainerSnapshotRecord] {
        let container = try store.resolveContainer(containerRef)
        return try await driver.snapshotList(vmName: container.vmName)
    }

    public func checkpointRestore(containerRef: String, name: String) async throws {
        let container = try await ensureFreshContainerState(try store.resolveContainer(containerRef))
        guard container.state == .stopped || container.state == .created else {
            throw MCRuntimeError.invalidStateTransition(
                current: container.state,
                expected: "created or stopped"
            )
        }
        try await driver.snapshotRevert(vmName: container.vmName, snapshotName: name)
    }

    public func checkpointRemove(containerRef: String, name: String) async throws {
        let container = try store.resolveContainer(containerRef)
        try await driver.snapshotDelete(vmName: container.vmName, snapshotName: name)
    }

    // MARK: - Guest Interactions (via vphoned)

    public func exec(containerRef: String, command: [String]) async throws -> MCJSONValue {
        let container = try store.resolveContainer(containerRef)
        let daemon = try daemonClient(for: container)
        return try await MCGuestCommandRouter.runArguments(
            command,
            socketPath: container.socketPath,
            socketClient: driver.socketClient(),
            daemon: daemon
        )
    }

    public func copyToContainer(localURL: URL, containerRef: String, guestPath: String) async throws {
        let container = try store.resolveContainer(containerRef)
        let daemon = try daemonClient(for: container)
        try await daemon.uploadFile(localURL: localURL, guestPath: guestPath)
    }

    public func copyFromContainer(containerRef: String, guestPath: String, localURL: URL) async throws {
        let container = try store.resolveContainer(containerRef)
        let daemon = try daemonClient(for: container)
        try await daemon.downloadFile(guestPath: guestPath, localURL: localURL)
    }

    public func logs(containerRef: String, crashesOnly: Bool = false, seconds: Int = 5) async throws -> String {
        let container = try store.resolveContainer(containerRef)
        let daemon = try daemonClient(for: container)
        if crashesOnly {
            let crashResult = try await daemon.crashes(bundleID: nil)
            let data = try JSONEncoder().encode(crashResult)
            return String(data: data, encoding: .utf8) ?? ""
        }
        return try await daemon.syslog(seconds: seconds)
    }

    public func appList(containerRef: String) async throws -> [MCGuestAppInfo] {
        let container = try store.resolveContainer(containerRef)
        let daemon = try daemonClient(for: container)
        let apps = try await daemon.appsList()
        _ = try? store.syncUserApps(apps, for: container)
        return apps
    }

    public func appRefresh(containerRef: String, directory: String? = nil) async throws -> MCJSONValue {
        let container = try store.resolveContainer(containerRef)
        let daemon = try daemonClient(for: container)
        return try await daemon.appsRefresh(directory: directory)
    }

    private static let ipaWorkQueue = DispatchQueue(
        label: "app.makedie.MacOver.MCContainerManager.ipa",
        qos: .userInitiated,
        attributes: .concurrent
    )

    public func appInstall(containerRef: String, ipaURL: URL) async throws -> MCJSONValue {
        try validateReadableIPA(at: ipaURL)
        let (prepared, metadata): (MCPreparedIPA, MCIPAMetadata?) = try await withCheckedThrowingContinuation { cont in
            Self.ipaWorkQueue.async {
                do {
                    let meta = MCIPAInspector.inspect(ipaURL: ipaURL)
                    let prep = try MCIPASliceNormalizer.prepareInstallableIPA(from: ipaURL)
                    cont.resume(returning: (prep, meta))
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
        defer { prepared.cleanup() }
        return try await appInstallPrepared(
            containerRef: containerRef,
            preparedIPAURL: prepared.url,
            metadata: metadata
        )
    }

    private func appInstallPrepared(
        containerRef: String,
        preparedIPAURL: URL,
        metadata: MCIPAMetadata?
    ) async throws -> MCJSONValue {
        let container = try store.resolveContainer(containerRef)
        let daemon = try daemonClient(for: container)
        let result = try await daemon.appInstall(localIPAURL: preparedIPAURL)
        let liveApps = (try? await daemon.appsList()) ?? []

        let installedBundleID = result.objectValue?["bundle_id"]?.stringValue
            ?? result.objectValue?["bundleIdentifier"]?.stringValue
            ?? metadata?.bundleIdentifier
            ?? liveApps.first(where: { $0.appType?.lowercased() == "user" })?.bundleIdentifier
        if let bundleID = installedBundleID, !bundleID.isEmpty {
            let liveMatch = liveApps.first(where: { $0.bundleIdentifier == bundleID })
            let existing = (try? store.listContainerApps(containerID: container.id))?
                .first(where: { $0.bundleIdentifier == bundleID })
            var iconFileName = existing?.iconFileName
            if let pngData = metadata?.iconPNGData {
                iconFileName = try? store.saveAppIcon(pngData, forBundleID: bundleID)
            }
            let record = MCInstalledContainerAppRecord(
                bundleIdentifier: bundleID,
                name: liveMatch?.name ?? metadata?.displayName ?? bundleID,
                version: liveMatch?.version ?? metadata?.version ?? existing?.version,
                containerID: container.id,
                containerName: container.name,
                isDedicatedContainer: container.labels["org.macover.role"] == "dedicated",
                iconFileName: iconFileName,
                installedAt: existing?.installedAt ?? Date()
            )
            _ = try? store.syncAndUpsertContainerApps(liveApps, upsert: record, for: container)
        } else {
            _ = try? store.syncUserApps(liveApps, for: container)
        }
        return result
    }

    public func appLaunch(containerRef: String, bundleID: String) async throws {
        let container = try store.resolveContainer(containerRef)
        let daemon = try daemonClient(for: container)
        if container.mode == .gui {
            await prepareGuestForInteractiveLaunch(container: container, daemon: daemon)
        }
        try await launchAndVerifyForeground(bundleID: bundleID, container: container, daemon: daemon)
    }

    public func appTerminate(containerRef: String, bundleID: String) async throws {
        let container = try store.resolveContainer(containerRef)
        let daemon = try daemonClient(for: container)
        try await daemon.appTerminate(bundleID: bundleID)
    }

    public func appUninstall(containerRef: String, bundleID: String) async throws -> MCJSONValue {
        let container = try store.resolveContainer(containerRef)
        let daemon = try daemonClient(for: container)
        let result = try await daemon.appUninstall(bundleID: bundleID)
        try? store.removeContainerApp(containerID: container.id, bundleIdentifier: bundleID)
        return result
    }

    // MARK: - Library App Catalog Integration

    public func listInstalledContainerApps() throws -> [MCInstalledContainerAppRecord] {
        try store.listContainerApps()
    }

    public func appIconURL(for record: MCInstalledContainerAppRecord) -> URL? {
        guard let iconFileName = record.iconFileName, !iconFileName.isEmpty else {
            return nil
        }
        let url = store.iconURL(fileName: iconFileName)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    public func installAppIntoContainer(
        ipaURL: URL,
        targetContainerRef: String? = nil,
        isolatedContainer: Bool = false,
        baseImageRef: String? = nil,
        onProgress: (@Sendable (MCContainerInstallStage) -> Void)? = nil
    ) async throws -> MCInstalledContainerAppRecord {
        onProgress?(.validatingIPA)
        try validateReadableIPA(at: ipaURL)

        let metadata = MCIPAInspector.inspect(ipaURL: ipaURL)
        onProgress?(.optimizingIPA)
        let analyzed = try MCIPASliceNormalizer.analyze(ipaURL: ipaURL)
        let prepareTask = analyzed.needsNormalization
            ? Task.detached(priority: .userInitiated) {
                try MCIPASliceNormalizer.materialize(from: analyzed)
            }
            : nil

        var prepared: MCPreparedIPA?
        let releaseAbandonedPrepareTask = {
            if let prepareTask, prepared == nil {
                prepareTask.cancel()
                Task.detached(priority: .utility) {
                    if let stale = try? await prepareTask.value {
                        stale.cleanup()
                    }
                }
            }
        }

        var target: MCContainerRecord
        do {
            onProgress?(.preparingContainer)
            target = try await resolveOrCreateInstallTarget(
                metadata: metadata,
                targetContainerRef: targetContainerRef,
                isolatedContainer: isolatedContainer,
                baseImageRef: baseImageRef
            )
            target = try await ensureFreshContainerState(target)
        } catch {
            releaseAbandonedPrepareTask()
            throw error
        }

        let wasAlreadyRunning = target.state == .running
        let startedTargetID = target.id
        let startedState = target.state
        let installResult: MCJSONValue
        do {
            if !wasAlreadyRunning {
                onProgress?(.startingContainer)
                if startedState == .paused {
                    _ = try await unpauseContainer(reference: startedTargetID)
                } else {
                    _ = try await startContainer(reference: startedTargetID, mode: .headless)
                }
            }
            let readyPrepared: MCPreparedIPA
            if let prepareTask {
                readyPrepared = try await prepareTask.value
            } else {
                readyPrepared = try MCIPASliceNormalizer.materialize(from: analyzed)
            }
            prepared = readyPrepared
            onProgress?(.installingApp)
            installResult = try await appInstallPrepared(
                containerRef: target.id,
                preparedIPAURL: readyPrepared.url,
                metadata: metadata
            )
            prepared?.cleanup()
            prepared = nil
            _ = try? await appRefresh(containerRef: target.id)
        } catch {
            releaseAbandonedPrepareTask()
            prepared?.cleanup()
            prepared = nil
            if isolatedContainer {
                try? await removeContainer(reference: target.id, force: true)
            } else if !wasAlreadyRunning {
                _ = try? await stopContainer(reference: target.id)
            }
            throw error
        }

        if !wasAlreadyRunning {
            onProgress?(.stoppingContainer)
            _ = try await stopContainer(reference: target.id)
        }

        let catalog = try store.listContainerApps(containerID: target.id)
        let resultBundleID = installResult.objectValue?["bundle_id"]?.stringValue
            ?? installResult.objectValue?["bundleIdentifier"]?.stringValue
            ?? metadata?.bundleIdentifier
        if let resultBundleID,
           let matched = catalog.first(where: { $0.bundleIdentifier == resultBundleID }) {
            return matched
        }
        if let latest = catalog.first {
            return latest
        }
        let fallbackID = resultBundleID ?? ipaURL.deletingPathExtension().lastPathComponent
        let fallback = MCInstalledContainerAppRecord(
            bundleIdentifier: fallbackID,
            name: metadata?.displayName ?? fallbackID,
            version: metadata?.version,
            containerID: target.id,
            containerName: target.name,
            isDedicatedContainer: isolatedContainer
        )
        try store.saveContainerApp(fallback)
        return fallback
    }

    public func launchContainerApp(
        containerID: String,
        bundleID: String,
        preferredMode: MCContainerExecutionMode = .gui
    ) async throws -> MCContainerRecord {
        var container = try await ensureFreshContainerState(try store.resolveContainer(containerID))
        if container.state == .running && preferredMode == .gui && container.mode == .headless {
            _ = try await stopContainer(reference: container.id)
            container = try await startContainer(reference: container.id, mode: .gui)
        } else if container.state == .paused {
            if preferredMode == .gui && container.mode == .headless {
                _ = try await stopContainer(reference: container.id)
                container = try await startContainer(reference: container.id, mode: .gui)
            } else {
                container = try await unpauseContainer(reference: container.id)
            }
        } else if container.state != .running {
            container = try await startContainer(reference: container.id, mode: preferredMode)
        }
        let daemon = try daemonClient(for: container)
        if preferredMode == .gui || container.mode == .gui {
            await prepareGuestForInteractiveLaunch(container: container, daemon: daemon)
        }
        try await launchAndVerifyForeground(bundleID: bundleID, container: container, daemon: daemon)
        return try store.resolveContainer(container.id)
    }

    private func prepareGuestForInteractiveLaunch(
        container: MCContainerRecord,
        daemon: any MCVPhoneDaemonControlling
    ) async {
        if let setupStatus = try? await daemon.rpc(method: "setup.status", params: nil).objectValue {
            let pending = setupStatus["pending"]?.boolValue == true
            let running = setupStatus["running"]?.boolValue == true
            let setupDone = setupStatus["setup_done"]?.boolValue
            if pending || running || setupDone == false {
                _ = try? await daemon.rpc(method: "setup.skip", params: ["force": .bool(true)])
                try? await Task.sleep(nanoseconds: 1_500_000_000)
            }
        }
        await unlockGuestScreenIfNeeded(container: container, daemon: daemon)
        _ = try? await daemon.rpc(
            method: "display.auto_lock.set",
            params: ["seconds": .integer(0)]
        )
    }

    private func unlockGuestScreenIfNeeded(
        container: MCContainerRecord,
        daemon: any MCVPhoneDaemonControlling
    ) async {
        let unlockResult = try? await daemon.rpc(
            method: "screen.unlock",
            params: ["timeout_ms": .integer(10_000)]
        ).objectValue
        let stillLocked = unlockResult?["locked"]?.boolValue == true
        let screenOff = unlockResult?["screen_off"]?.boolValue == true
        guard unlockResult == nil || stillLocked || screenOff else {
            return
        }
        let homeKeyPayload: [String: MCJSONValue] = [
            "t": .string("key"),
            "name": .string("home"),
            "screen": .bool(false)
        ]
        let sockClient = driver.socketClient()
        let sockPath = container.socketPath
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            Self.ipaWorkQueue.async {
                _ = try? sockClient.sendRequest(
                    socketPath: sockPath,
                    payload: homeKeyPayload,
                    timeoutSeconds: 5
                )
                cont.resume()
            }
        }
        try? await Task.sleep(nanoseconds: 300_000_000)
        _ = try? await daemon.rpc(
            method: "screen.unlock",
            params: ["timeout_ms": .integer(10_000)]
        )
    }

    private func launchAndVerifyForeground(
        bundleID: String,
        container: MCContainerRecord,
        daemon: any MCVPhoneDaemonControlling
    ) async throws {
        try await daemon.appLaunch(bundleID: bundleID)
        for attempt in 0..<4 {
            let foreground = try? await daemon.foregroundApp().objectValue
            guard let verified = foreground?["verified"]?.boolValue else {
                return
            }
            let activeBundle = foreground?["bundle_id"]?.stringValue
            if verified && activeBundle == bundleID {
                return
            }
            guard attempt < 3 else {
                return
            }
            if container.mode == .gui && !verified {
                await unlockGuestScreenIfNeeded(container: container, daemon: daemon)
            }
            try? await Task.sleep(nanoseconds: 800_000_000)
            try await daemon.appLaunch(bundleID: bundleID)
        }
    }

    public func uninstallContainerApp(
        containerID: String,
        bundleID: String,
        removeDedicatedContainer: Bool = false
    ) async throws {
        let container = try await ensureFreshContainerState(try store.resolveContainer(containerID))
        if removeDedicatedContainer && container.labels["org.macover.role"] == "dedicated" {
            try await removeContainer(reference: container.id, force: true)
            return
        }
        let wasAlreadyRunning = container.state == .running
        if container.state == .paused {
            _ = try await unpauseContainer(reference: container.id)
        } else if !wasAlreadyRunning {
            _ = try await startContainer(reference: container.id, mode: .headless)
        }
        do {
            _ = try await appUninstall(containerRef: container.id, bundleID: bundleID)
        } catch {
            if !wasAlreadyRunning {
                _ = try? await stopContainer(reference: container.id)
            }
            throw error
        }
        if !wasAlreadyRunning {
            _ = try await stopContainer(reference: container.id)
        }
    }

    private func validateReadableIPA(at ipaURL: URL) throws {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: ipaURL.path, isDirectory: &isDir), !isDir.boolValue else {
            throw MCRuntimeError.invalidArguments("IPA file not found or is a directory: \(ipaURL.path)")
        }
        let attrs = try FileManager.default.attributesOfItem(atPath: ipaURL.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 0 else {
            throw MCRuntimeError.invalidArguments("IPA file is empty: \(ipaURL.lastPathComponent)")
        }
    }

    private func resolveOrCreateInstallTarget(
        metadata: MCIPAMetadata?,
        targetContainerRef: String?,
        isolatedContainer: Bool,
        baseImageRef: String?
    ) async throws -> MCContainerRecord {
        if isolatedContainer {
            let imageRef = try resolveInstallBaseImageReference(preferred: baseImageRef)
            let baseSlug = metadata?.displayName
                ?? metadata?.bundleIdentifier
                ?? "app"
            let containerName = try generateUniqueContainerName(prefix: "app-\(baseSlug)")
            return try await createContainer(
                options: MCContainerCreateOptions(
                    imageReference: imageRef,
                    name: containerName,
                    mode: .gui,
                    labels: [
                        "org.macover.role": "dedicated",
                        "org.macover.app": metadata?.bundleIdentifier ?? baseSlug
                    ]
                )
            )
        }

        if let targetContainerRef, !targetContainerRef.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return try store.resolveContainer(targetContainerRef)
        }

        let existing = try store.listContainers()
        let shared = existing.filter { $0.labels["org.macover.role"] != "dedicated" }
        var reconciledShared: [MCContainerRecord] = []
        reconciledShared.reserveCapacity(shared.count)
        for item in shared {
            reconciledShared.append(try await ensureFreshContainerState(item))
        }

        if let runningPrimary = reconciledShared.first(where: {
            $0.state == .running && $0.labels["org.macover.role"] == "primary"
        }) {
            return runningPrimary
        }
        if let runningShared = reconciledShared.first(where: { $0.state == .running }) {
            return runningShared
        }
        if let primary = reconciledShared.first(where: { $0.labels["org.macover.role"] == "primary" }) {
            return primary
        }
        if let anyShared = reconciledShared.first {
            return anyShared
        }

        let imageRef = try resolveInstallBaseImageReference(preferred: baseImageRef)
        let containerName = try generateUniqueContainerName(prefix: "macover-primary")
        return try await createContainer(
            options: MCContainerCreateOptions(
                imageReference: imageRef,
                name: containerName,
                mode: .gui,
                labels: ["org.macover.role": "primary"]
            )
        )
    }

    private func resolveInstallBaseImageReference(preferred: String?) throws -> String {
        if let preferred, !preferred.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return preferred
        }
        let images = try store.listImages()
        if let base = images.first(where: { $0.references.contains("ios:base") }) {
            return base.references.first ?? base.id
        }
        if let first = images.first {
            return first.references.first ?? first.id
        }
        throw MCRuntimeError.imageNotFound("ios:base")
    }

    private func generateUniqueContainerName(prefix: String) throws -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-"))
        let cleaned = String(prefix.lowercased().unicodeScalars.map {
            allowed.contains($0) ? Character($0) : "-"
        })
        let collapsed = cleaned
            .split(separator: "-", omittingEmptySubsequences: true)
            .joined(separator: "-")
        let base = collapsed.isEmpty ? "macover-app" : String(collapsed.prefix(36))
        let existingNames = Set(try store.listContainers().map(\.name))
        if !existingNames.contains(base) {
            return base
        }
        var suffix = 2
        while existingNames.contains("\(base)-\(suffix)") {
            suffix += 1
        }
        return "\(base)-\(suffix)"
    }

    public func daemonClient(for container: MCContainerRecord) throws -> any MCVPhoneDaemonControlling {
        guard container.state == .running || container.state == .booting else {
            throw MCRuntimeError.invalidStateTransition(current: container.state, expected: "running")
        }
        guard let port = container.apiPort,
              let token = store.readRuntimeToken(forContainerID: container.id) else {
            throw MCRuntimeError.daemonUnavailable("Missing API port or ephemeral runtime token for \(container.name).")
        }
        return try driver.daemonClient(port: port, token: token)
    }

    // MARK: - Helpers

    public static func allocateEphemeralLoopbackPort() throws -> UInt16 {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw MCRuntimeError.daemonUnavailable("Failed to create socket for port allocation (errno \(errno)).")
        }
        defer { Darwin.close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            throw MCRuntimeError.daemonUnavailable("Failed to bind ephemeral loopback port (errno \(errno)).")
        }

        var boundAddr = sockaddr_in()
        var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.getsockname(fd, sockPtr, &addrLen)
            }
        }
        guard nameResult == 0 else {
            throw MCRuntimeError.daemonUnavailable("getsockname failed (errno \(errno)).")
        }
        return UInt16(bigEndian: boundAddr.sin_port)
    }

    public static func generateRandomHexToken() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else {
            throw MCRuntimeError.daemonUnavailable("SecRandomCopyBytes failed with status \(status).")
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func sha256Hex(_ input: String) -> String {
        let digest = SHA256.hash(data: Data(input.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
