//
//  MCContainerRuntimeCoordinator.swift
//  PlayCover
//

import AppKit
import Darwin
import Foundation
import MacOverVPhone
import Observation
import Synchronization

nonisolated private final class ContainerStopTimeoutGate: Sendable {
    private struct State {
        var didResume = false
        var tasks: [Task<Void, Never>] = []
    }

    private let state = Mutex(State())

    func register(_ task: Task<Void, Never>) {
        let shouldCancel = state.withLock { current -> Bool in
            if current.didResume { return true }
            current.tasks.append(task)
            return false
        }
        if shouldCancel {
            task.cancel()
        }
    }

    func cancelAll() {
        let tasks = state.withLock { current -> [Task<Void, Never>] in
            current.didResume = true
            let list = current.tasks
            current.tasks.removeAll()
            return list
        }
        for task in tasks {
            task.cancel()
        }
    }

    func finish(continuation: CheckedContinuation<Void, Never>) {
        let outcome: (Bool, [Task<Void, Never>]) = state.withLock { current in
            guard !current.didResume else { return (false, []) }
            current.didResume = true
            let tasks = current.tasks
            current.tasks.removeAll()
            return (true, tasks)
        }
        guard outcome.0 else { return }
        for task in outcome.1 {
            task.cancel()
        }
        continuation.resume()
    }
}

struct MCImagePullInput: Sendable {
    var spec: String
    var tag: String?
    var deviceModel: String = "iPhone17,3"
    var cpu: Int = 6
    var memoryMB: Int = 6144
    var diskGB: Int = 64
}

@MainActor
@Observable
final class MCContainerRuntimeCoordinator {
    let manager: MCContainerManager

    private(set) var preflightReport: MCHostPreflightReport?
    private(set) var bundles: [MCVPhoneBundleInfo] = []
    private(set) var activeBundle: MCVPhoneBundleInfo?
    private(set) var images: [MCImageRecord] = []
    private(set) var containers: [MCContainerRecord] = []
    private(set) var installedApps: [MCInstalledContainerAppRecord] = []
    private(set) var snapshotsByContainerID: [String: [MCContainerSnapshotRecord]] = [:]
    private(set) var guestAppsByContainerID: [String: [MCGuestAppInfo]] = [:]
    var selectedContainerID: String?
    private(set) var selectedLogs: String = ""
    private(set) var execOutput: String = ""
    private(set) var buildEvents: [MCBuildProgressEvent] = []
    private(set) var isLoading = false
    private(set) var isBusy = false
    private(set) var busyAction: String?
    private(set) var activeAppOperationIDs: Set<String> = []
    @ObservationIgnored private var activeAppOperationCounts: [String: Int] = [:]
    @ObservationIgnored private var reconcileTask: Task<Void, Never>?
    @ObservationIgnored private var reconcileGeneration: Int = 0
    @ObservationIgnored private var preflightTask: Task<MCHostPreflightReport, Never>?
    @ObservationIgnored private var preflightGeneration: UInt64 = 0
    @ObservationIgnored private var iconCache: [String: NSImage] = [:]
    @ObservationIgnored private var missingIconKeys: Set<String> = []
    var lastError: String?
    var lastNotice: String?

    init(
        manager: MCContainerManager = MCContainerManager(),
        autoLoad: Bool = !ProcessInfo.isRunningUnitTests
    ) {
        self.manager = manager
        if autoLoad {
            self.bundles = manager.listBundles()
            self.activeBundle = try? manager.toolchain.resolveActiveBundle()
            if let snap = try? manager.loadAllStoreSnapshots() {
                self.images = snap.images
                self.containers = snap.containers
                self.installedApps = snap.installedApps
            }
            Task { [weak self] in
                await self?.refreshAll(runCLIPreflight: false, reconcile: true)
            }
        }
    }

    var isVPhoneInstalled: Bool {
        activeBundle != nil || !bundles.isEmpty
    }

    var activeContainers: [MCContainerRecord] {
        containers.filter {
            $0.state == .running || $0.state == .booting || $0.state == .paused || $0.state == .stopping
        }
    }

    var runningContainerCount: Int {
        activeContainers.count
    }

    var bundledCLIBinaryURL: URL {
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/macover-cli")
        if FileManager.default.isExecutableFile(atPath: bundled.path) {
            return bundled
        }
        return URL(fileURLWithPath: "/Applications/MacOver.app/Contents/MacOS/macover-cli")
    }

    var cliSymlinkCommand: String {
        "sudo ln -sf \(Shell.posixSingleQuoted(bundledCLIBinaryURL.path)) /usr/local/bin/macover"
    }

    var isCLISymlinkInstalled: Bool {
        let fileManager = FileManager.default
        return fileManager.isExecutableFile(atPath: "/usr/local/bin/macover")
            || fileManager.isExecutableFile(atPath: "/opt/homebrew/bin/macover")
    }

    // MARK: - Refresh & Toolchain

    func refreshPreflightIfNeeded(force: Bool = false) async {
        if !force, preflightReport != nil {
            return
        }
        if !force, let existing = preflightTask {
            let expectedGen = preflightGeneration
            let report = await existing.value
            if preflightGeneration == expectedGen {
                preflightReport = report
                activeBundle = report.bundle
            }
            return
        }
        preflightTask?.cancel()
        preflightGeneration &+= 1
        let expectedGen = preflightGeneration
        let managerRef = manager
        let task = Task.detached(priority: .utility) {
            await managerRef.hostPreflight(runCLIPreflight: false)
        }
        preflightTask = task
        let report = await task.value
        guard preflightGeneration == expectedGen else { return }
        preflightTask = nil
        preflightReport = report
        activeBundle = report.bundle
    }

    func refreshAll(runCLIPreflight: Bool = false, reconcile: Bool = true) async {
        isLoading = true
        defer { isLoading = false }

        let loaded = await Self.loadToolchainReportOffMain(
            manager: manager,
            runCLIPreflight: runCLIPreflight
        )
        preflightGeneration &+= 1
        preflightTask?.cancel()
        preflightTask = nil
        preflightReport = loaded.report
        bundles = loaded.bundles
        activeBundle = loaded.report.bundle
        if let snap = loaded.snapshots {
            images = snap.images
            containers = snap.containers
            installedApps = snap.installedApps
        }
        if let loadError = loaded.snapshotError {
            lastError = loadError
        }
        invalidateIconCaches()
        if reconcile {
            reloadStoreSnapshots(reconcile: true, refreshLocalFromDisk: false)
        }
    }

    @concurrent
    private static func loadToolchainReportOffMain(
        manager: MCContainerManager,
        runCLIPreflight: Bool
    ) async -> (
        report: MCHostPreflightReport,
        bundles: [MCVPhoneBundleInfo],
        snapshots: (
            images: [MCImageRecord],
            containers: [MCContainerRecord],
            installedApps: [MCInstalledContainerAppRecord]
        )?,
        snapshotError: String?
    ) {
        let report = await manager.hostPreflight(runCLIPreflight: runCLIPreflight)
        let bundles = manager.listBundles()
        do {
            let snapshots = try manager.loadAllStoreSnapshots()
            return (report, bundles, snapshots, nil)
        } catch {
            return (report, bundles, nil, error.localizedDescription)
        }
    }

    func reloadStoreSnapshots(reconcile: Bool = false, refreshLocalFromDisk: Bool = true) {
        reconcileTask?.cancel()
        reconcileGeneration &+= 1
        if refreshLocalFromDisk {
            do {
                let snap = try manager.loadAllStoreSnapshots()
                images = snap.images
                containers = snap.containers
                installedApps = snap.installedApps
            } catch {
                lastError = error.localizedDescription
            }
            invalidateIconCaches()
        }
        guard reconcile else { return }
        let generation = reconcileGeneration
        let managerRef = manager
        reconcileTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let outcome = await Self.reconcileOffMain(manager: managerRef)
            guard !Task.isCancelled, self.reconcileGeneration == generation else { return }
            if let reconciled = outcome.containers {
                self.containers = reconciled
                self.pruneDerivedMaps(validContainers: reconciled)
            }
            for (containerID, apps) in outcome.guestApps {
                self.guestAppsByContainerID[containerID] = apps
            }
            if let apps = outcome.installedApps {
                self.installedApps = apps
            }
        }
    }

    @concurrent
    private static func reconcileOffMain(
        manager: MCContainerManager
    ) async -> (
        containers: [MCContainerRecord]?,
        guestApps: [String: [MCGuestAppInfo]],
        installedApps: [MCInstalledContainerAppRecord]?
    ) {
        guard let reconciled = try? await manager.reconcileContainers() else {
            return (nil, [:], nil)
        }
        var guestApps: [String: [MCGuestAppInfo]] = [:]
        for container in reconciled where container.state == .running {
            if Task.isCancelled { break }
            if let liveApps = try? await manager.appList(containerRef: container.id) {
                guestApps[container.id] = liveApps
            }
        }
        let installedApps = try? manager.listInstalledContainerApps()
        return (reconciled, guestApps, installedApps)
    }

    private func invalidatePendingReconcile() {
        reconcileTask?.cancel()
        reconcileTask = nil
        reconcileGeneration &+= 1
    }

    private func pruneDerivedMaps(validContainers: [MCContainerRecord]) {
        let validIDs = Set(validContainers.map(\.id))
        snapshotsByContainerID = snapshotsByContainerID.filter { validIDs.contains($0.key) }
        guestAppsByContainerID = guestAppsByContainerID.filter { validIDs.contains($0.key) }
        iconCache = iconCache.filter { key, _ in
            guard let slashIdx = key.firstIndex(of: "/") else { return false }
            return validIDs.contains(String(key[..<slashIdx]))
        }
        missingIconKeys = missingIconKeys.filter { key in
            guard let slashIdx = key.firstIndex(of: "/") else { return false }
            return validIDs.contains(String(key[..<slashIdx]))
        }
        if let selected = selectedContainerID, !validIDs.contains(selected) {
            selectedContainerID = nil
        }
    }

    private func invalidateIconCaches(forContainerID containerID: String? = nil) {
        guard let containerID else {
            missingIconKeys.removeAll(keepingCapacity: true)
            iconCache.removeAll(keepingCapacity: true)
            return
        }
        let prefix = "\(containerID)/"
        missingIconKeys = missingIconKeys.filter { !$0.hasPrefix(prefix) }
        iconCache = iconCache.filter { !$0.key.hasPrefix(prefix) }
    }

    func selectBundle(at url: URL) async {
        await runOperation("Selecting VPhone.bundle") { [self] in
            let info = try await Self.useBundleOffMain(manager: manager, path: url.path)
            activeBundle = info
            lastNotice = info.bundlePath
            let loaded = await Self.loadToolchainReportOffMain(
                manager: manager,
                runCLIPreflight: true
            )
            preflightReport = loaded.report
            bundles = loaded.bundles
            reloadStoreSnapshots(reconcile: false)
        }
    }

    func verifyActiveBundle() async {
        await runOperation("Verifying VPhone.bundle") { [self] in
            let info = try await Self.verifyBundleOffMain(manager: manager)
            activeBundle = info
            lastNotice = "SHA-256: \(String(info.cliSHA256.prefix(16)))..."
            let loaded = await Self.loadToolchainReportOffMain(
                manager: manager,
                runCLIPreflight: true
            )
            preflightReport = loaded.report
            bundles = loaded.bundles
            reloadStoreSnapshots(reconcile: false)
        }
    }

    @concurrent
    private static func useBundleOffMain(manager: MCContainerManager, path: String) async throws -> MCVPhoneBundleInfo {
        try manager.useBundle(at: path)
    }

    @concurrent
    private static func verifyBundleOffMain(manager: MCContainerManager) async throws -> MCVPhoneBundleInfo {
        try manager.verifyBundle(at: nil)
    }

    func installCLISymlink() {
        let target = bundledCLIBinaryURL
        guard FileManager.default.fileExists(atPath: target.path) else {
            cliSymlinkCommand.copyToClipBoard()
            lastError = "Bundled macover-cli binary not found at \(target.path)"
            return
        }
        let destinationDirectory = URL(fileURLWithPath: "/usr/local/bin", isDirectory: true)
        let destinationLink = destinationDirectory.appendingPathComponent("macover")
        let fileManager = FileManager.default
        do {
            if !fileManager.fileExists(atPath: destinationDirectory.path) {
                try fileManager.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
            }
            var linkStat = Darwin.stat()
            if Darwin.lstat(destinationLink.path, &linkStat) == 0 {
                try fileManager.removeItem(at: destinationLink)
            }
            try fileManager.createSymbolicLink(at: destinationLink, withDestinationURL: target)
            lastError = nil
            lastNotice = "Linked /usr/local/bin/macover -> \(target.path)"
        } catch {
            cliSymlinkCommand.copyToClipBoard()
            lastError = nil
            lastNotice = cliSymlinkCommand
        }
    }

    // MARK: - Images

    @discardableResult
    func pullImage(_ input: MCImagePullInput) async -> MCImageRecord? {
        await runOperation("Pulling image \(input.spec)") { [self] in
            let image = try await manager.pullImage(
                spec: input.spec,
                tag: input.tag,
                deviceModel: input.deviceModel,
                cpu: input.cpu,
                memoryMB: input.memoryMB,
                diskGB: input.diskGB
            )
            images = try manager.listImages()
            lastNotice = "Pulled \(image.references.first ?? image.shortID)"
            return image
        }
    }

    @discardableResult
    func buildCoverfile(
        coverfileURL: URL,
        contextDirectory: URL,
        tag: String,
        noCache: Bool = false
    ) async -> MCImageRecord? {
        buildEvents.removeAll()
        return await runOperation("Building \(tag)") { [self] in
            let image = try await manager.buildImage(
                coverfileURL: coverfileURL,
                contextDirectory: contextDirectory,
                tag: tag,
                noCache: noCache
            ) { [weak self] event in
                Task { @MainActor [weak self] in
                    self?.buildEvents.append(event)
                }
            }
            images = try manager.listImages()
            lastNotice = "Built \(image.references.first ?? image.shortID)"
            return image
        }
    }

    func removeImage(id: String, force: Bool = false) async {
        await runOperation("Removing image") { [self] in
            try await manager.removeImage(reference: id, force: force)
            try syncStoreSnapshots(containers: true, images: true, apps: true)
            pruneDerivedMaps(validContainers: containers)
        }
    }

    func pruneImages() async {
        await runOperation("Pruning dangling images") { [self] in
            let removed = try await manager.pruneImages()
            try syncStoreSnapshots(images: true)
            lastNotice = "Pruned \(removed.count) image(s)"
        }
    }

    // MARK: - Containers Lifecycle

    @discardableResult
    func runContainer(options: MCContainerRunOptions) async -> MCContainerRecord? {
        await runOperation("Running container") { [self] in
            let container = try await manager.runContainer(options: options)
            try syncStoreSnapshots(containers: true)
            selectedContainerID = container.id
            lastNotice = "\(container.name) is running"
            return container
        }
    }

    @discardableResult
    func createContainer(options: MCContainerCreateOptions) async -> MCContainerRecord? {
        await runOperation("Creating container") { [self] in
            let container = try await manager.createContainer(options: options)
            try syncStoreSnapshots(containers: true)
            selectedContainerID = container.id
            return container
        }
    }

    func startContainer(id: String, mode: MCContainerExecutionMode? = nil) async {
        await runOperation("Starting container") { [self] in
            _ = try await manager.startContainer(reference: id, mode: mode)
            try syncStoreSnapshots(containers: true)
        }
    }

    func stopContainer(id: String) async {
        await runOperation("Stopping container") { [self] in
            _ = try await manager.stopContainer(reference: id)
            try syncStoreSnapshots(containers: true, apps: true)
            pruneDerivedMaps(validContainers: containers)
        }
    }

    func pauseContainer(id: String) async {
        await runOperation("Pausing container") { [self] in
            _ = try await manager.pauseContainer(reference: id)
            try syncStoreSnapshots(containers: true)
        }
    }

    func unpauseContainer(id: String) async {
        await runOperation("Resuming container") { [self] in
            _ = try await manager.unpauseContainer(reference: id)
            try syncStoreSnapshots(containers: true)
        }
    }

    func removeContainer(id: String, force: Bool = false) async {
        await runOperation("Removing container") { [self] in
            try await manager.removeContainer(reference: id, force: force)
            try syncStoreSnapshots(containers: true, apps: true)
            invalidateIconCaches(forContainerID: id)
            pruneDerivedMaps(validContainers: containers)
        }
    }

    // MARK: - Library Container Apps

    func container(for app: MCInstalledContainerAppRecord) -> MCContainerRecord? {
        containers.first(where: { $0.id == app.containerID })
    }

    func cachedIconImage(for app: MCInstalledContainerAppRecord) -> NSImage? {
        let key = "\(app.containerID)/\(app.bundleIdentifier)/\(app.iconFileName ?? "")"
        return iconCache[key]
    }

    func loadIconImageIfNeeded(for app: MCInstalledContainerAppRecord) async -> NSImage? {
        let key = "\(app.containerID)/\(app.bundleIdentifier)/\(app.iconFileName ?? "")"
        if let cached = iconCache[key] {
            return cached
        }
        if missingIconKeys.contains(key) {
            return nil
        }
        guard let url = manager.appIconURL(for: app) else {
            recordMissingIcon(key: key)
            return nil
        }
        let image = await Task.detached(priority: .utility) { () -> NSImage? in
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
                  let cgImage = Cacher.downsampleCGImage(from: data, maxPixelSize: 128) else {
                return nil
            }
            return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        }.value
        guard let image else {
            recordMissingIcon(key: key)
            return nil
        }
        if iconCache.count >= 256 {
            iconCache.removeAll(keepingCapacity: true)
        }
        iconCache[key] = image
        return image
    }

    private func recordMissingIcon(key: String) {
        if missingIconKeys.count >= 512 {
            missingIconKeys.removeAll(keepingCapacity: true)
        }
        missingIconKeys.insert(key)
    }

    func iconImage(for app: MCInstalledContainerAppRecord) -> NSImage? {
        cachedIconImage(for: app)
    }

    private func beginAppOperation(id: String) {
        let nextCount = (activeAppOperationCounts[id] ?? 0) + 1
        activeAppOperationCounts[id] = nextCount
        activeAppOperationIDs.insert(id)
    }

    private func endAppOperation(id: String) {
        let remaining = (activeAppOperationCounts[id] ?? 1) - 1
        if remaining <= 0 {
            activeAppOperationCounts.removeValue(forKey: id)
            activeAppOperationIDs.remove(id)
        } else {
            activeAppOperationCounts[id] = remaining
        }
    }

    @discardableResult
    func installIPAIntoLibrary(
        ipaURL: URL,
        targetContainerID: String? = nil,
        isolatedContainer: Bool = false,
        baseImageRef: String? = nil
    ) async -> MCInstalledContainerAppRecord? {
        let filename = ipaURL.lastPathComponent
        return await runOperation("Installing \(filename)") { [self] in
            let installed = try await Self.installAppOffMain(
                manager: manager,
                ipaURL: ipaURL,
                target: (targetContainerID, isolatedContainer, baseImageRef)
            ) { [weak self] stage in
                let stageLabel = Self.stageDescription(stage, filename: filename)
                Task { @MainActor [weak self] in
                    self?.busyAction = stageLabel
                }
            }
            containers = try manager.listContainers(all: true)
            installedApps = try manager.listInstalledContainerApps()
            lastNotice = "\(installed.name) -> \(installed.containerName)"
            return installed
        }
    }

    @concurrent
    private static func installAppOffMain(
        manager: MCContainerManager,
        ipaURL: URL,
        target: (containerID: String?, isolated: Bool, baseImageRef: String?),
        onProgress: @escaping @Sendable (MCContainerInstallStage) -> Void
    ) async throws -> MCInstalledContainerAppRecord {
        try await manager.installAppIntoContainer(
            ipaURL: ipaURL,
            targetContainerRef: target.containerID,
            isolatedContainer: target.isolated,
            baseImageRef: target.baseImageRef,
            onProgress: onProgress
        )
    }

    func launchLibraryContainerApp(_ app: MCInstalledContainerAppRecord) async {
        beginAppOperation(id: app.id)
        defer { endAppOperation(id: app.id) }
        await runOperation("Opening \(app.name) in container…") { [self] in
            _ = try await manager.launchContainerApp(
                containerID: app.containerID,
                bundleID: app.bundleIdentifier,
                preferredMode: .gui
            )
            containers = try manager.listContainers(all: true)
            installedApps = try manager.listInstalledContainerApps()
            lastNotice = "\(app.name) launched"
            activateVPhoneWindowIfRunning()
        }
    }

    func terminateLibraryContainerApp(_ app: MCInstalledContainerAppRecord) async {
        beginAppOperation(id: app.id)
        defer { endAppOperation(id: app.id) }
        await runOperation("Stopping \(app.name)") { [self] in
            if app.isDedicatedContainer {
                try? await manager.appTerminate(containerRef: app.containerID, bundleID: app.bundleIdentifier)
                _ = try await manager.stopContainer(reference: app.containerID)
                containers = try manager.listContainers(all: true)
            } else {
                try await manager.appTerminate(containerRef: app.containerID, bundleID: app.bundleIdentifier)
                containers = try manager.listContainers(all: true)
            }
        }
    }

    func stopAllRunningContainers(timeoutSeconds: TimeInterval = 25) async {
        invalidatePendingReconcile()
        let containerManager = manager
        let effectiveTimeout = max(0.05, timeoutSeconds)
        let nanos = UInt64(effectiveTimeout * 1_000_000_000)
        let gate = ContainerStopTimeoutGate()

        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let stopTask = Task.detached(priority: .utility) {
                    _ = await containerManager.stopAllRunningContainers()
                    gate.finish(continuation: continuation)
                }
                gate.register(stopTask)

                let timeoutTask = Task.detached(priority: .userInitiated) {
                    try? await Task.sleep(nanoseconds: nanos)
                    gate.finish(continuation: continuation)
                }
                gate.register(timeoutTask)
            }
        } onCancel: {
            gate.cancelAll()
        }
        containers = (try? manager.listContainers(all: true)) ?? containers
        installedApps = (try? manager.listInstalledContainerApps()) ?? installedApps
        pruneDerivedMaps(validContainers: containers)
    }

    private func activateVPhoneWindowIfRunning() {
        for runningApp in NSWorkspace.shared.runningApplications {
            guard !runningApp.isTerminated,
                  runningApp.executableURL?.lastPathComponent == "vphone-vm" else {
                continue
            }
            runningApp.activate()
            break
        }
    }

    nonisolated private static func stageDescription(_ stage: MCContainerInstallStage, filename: String) -> String {
        switch stage {
        case .validatingIPA:
            return "Validating \(filename)…"
        case .optimizingIPA:
            return "Optimizing \(filename) for arm64…"
        case .preparingContainer:
            return "Preparing container…"
        case .startingContainer:
            return "Starting container & waiting for vphoned…"
        case .installingApp:
            return "Uploading & installing \(filename)…"
        case .stoppingContainer:
            return "Stopping temporary container…"
        }
    }

    func uninstallLibraryContainerApp(
        _ app: MCInstalledContainerAppRecord,
        removeDedicatedContainer: Bool = false
    ) async {
        beginAppOperation(id: app.id)
        defer { endAppOperation(id: app.id) }
        await runOperation("Uninstalling \(app.name)") { [self] in
            try await manager.uninstallContainerApp(
                containerID: app.containerID,
                bundleID: app.bundleIdentifier,
                removeDedicatedContainer: removeDedicatedContainer
            )
            containers = try manager.listContainers(all: true)
            installedApps = try manager.listInstalledContainerApps()
        }
    }

    @discardableResult
    func commitContainer(id: String, newTag: String) async -> MCImageRecord? {
        await runOperation("Committing container -> \(newTag)") { [self] in
            let image = try await manager.commitContainer(reference: id, newTag: newTag)
            images = try manager.listImages()
            lastNotice = "Committed \(newTag)"
            return image
        }
    }

    // MARK: - Checkpoints

    func loadCheckpoints(containerID: String) async {
        await runOperation("Loading checkpoints") { [self] in
            snapshotsByContainerID[containerID] = try await manager.checkpointList(containerRef: containerID)
        }
    }

    func createCheckpoint(containerID: String, name: String) async {
        await runOperation("Creating checkpoint \(name)") { [self] in
            try await manager.checkpointCreate(containerRef: containerID, name: name)
            snapshotsByContainerID[containerID] = try await manager.checkpointList(containerRef: containerID)
        }
    }

    func restoreCheckpoint(containerID: String, name: String) async {
        await runOperation("Restoring checkpoint \(name)") { [self] in
            try await manager.checkpointRestore(containerRef: containerID, name: name)
        }
    }

    func removeCheckpoint(containerID: String, name: String) async {
        await runOperation("Removing checkpoint \(name)") { [self] in
            try await manager.checkpointRemove(containerRef: containerID, name: name)
            snapshotsByContainerID[containerID] = try await manager.checkpointList(containerRef: containerID)
        }
    }

    // MARK: - Guest Apps, Exec & Logs

    func loadGuestApps(containerID: String) async {
        await runOperation("Loading guest apps") { [self] in
            guestAppsByContainerID[containerID] = try await manager.appList(containerRef: containerID)
        }
    }

    func refreshGuestApps(containerID: String) async {
        await runOperation("Refreshing guest uicache") { [self] in
            _ = try await manager.appRefresh(containerRef: containerID)
            guestAppsByContainerID[containerID] = try await manager.appList(containerRef: containerID)
        }
    }

    func installGuestIPA(containerID: String, ipaURL: URL) async {
        await runOperation("Installing \(ipaURL.lastPathComponent)") { [self] in
            _ = try await manager.appInstall(containerRef: containerID, ipaURL: ipaURL)
            invalidateIconCaches(forContainerID: containerID)
            guestAppsByContainerID[containerID] = try await manager.appList(containerRef: containerID)
            try syncStoreSnapshots(apps: true)
        }
    }

    func launchGuestApp(containerID: String, bundleID: String) async {
        await runOperation("Opening \(bundleID) in container…") { [self] in
            try await manager.appLaunch(containerRef: containerID, bundleID: bundleID)
            activateVPhoneWindowIfRunning()
        }
    }

    func terminateGuestApp(containerID: String, bundleID: String) async {
        await runOperation("Stopping \(bundleID)") { [self] in
            try await manager.appTerminate(containerRef: containerID, bundleID: bundleID)
        }
    }

    func loadLogs(containerID: String, crashesOnly: Bool) async {
        await runOperation(crashesOnly ? "Loading guest crashes" : "Loading guest syslog") { [self] in
            selectedLogs = try await manager.logs(
                containerRef: containerID,
                crashesOnly: crashesOnly,
                seconds: 10
            )
        }
    }

    func runExec(containerID: String, commandLine: String) async {
        let trimmed = commandLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        await runOperation("Executing guest command") { [self] in
            let result = try await manager.exec(
                containerRef: containerID,
                command: ["/bin/sh", "-c", trimmed]
            )
            if let text = result.objectValue?["stdout"]?.stringValue ?? result.stringValue {
                execOutput = text
            } else {
                let data = try JSONEncoder().encode(result)
                execOutput = String(data: data, encoding: .utf8) ?? ""
            }
        }
    }

    // MARK: - Helper

    private func syncStoreSnapshots(
        containers includeContainers: Bool = false,
        images includeImages: Bool = false,
        apps includeApps: Bool = false
    ) throws {
        if includeContainers {
            containers = try manager.listContainers(all: true)
        }
        if includeImages {
            images = try manager.listImages()
        }
        if includeApps {
            installedApps = try manager.listInstalledContainerApps()
        }
    }

    private func runOperation<T>(_ label: String, _ work: () async throws -> T) async -> T? {
        guard !isBusy else { return nil }
        invalidatePendingReconcile()
        isBusy = true
        busyAction = label
        lastError = nil
        defer {
            isBusy = false
            busyAction = nil
        }
        do {
            return try await work()
        } catch {
            lastError = error.localizedDescription
            try? syncStoreSnapshots(containers: true, images: true, apps: true)
            return nil
        }
    }
}
