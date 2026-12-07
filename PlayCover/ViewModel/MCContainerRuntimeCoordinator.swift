//
//  MCContainerRuntimeCoordinator.swift
//  PlayCover
//

import AppKit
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
            self.images = (try? manager.listImages()) ?? []
            self.containers = (try? manager.listContainers(all: true)) ?? []
            self.installedApps = (try? manager.listInstalledContainerApps()) ?? []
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
        "sudo ln -sf \"\(bundledCLIBinaryURL.path)\" /usr/local/bin/macover"
    }

    var isCLISymlinkInstalled: Bool {
        let fileManager = FileManager.default
        return fileManager.isExecutableFile(atPath: "/usr/local/bin/macover")
            || fileManager.isExecutableFile(atPath: "/opt/homebrew/bin/macover")
    }

    // MARK: - Refresh & Toolchain

    func refreshAll(runCLIPreflight: Bool = false, reconcile: Bool = true) async {
        isLoading = true
        defer { isLoading = false }

        let report = await manager.hostPreflight(runCLIPreflight: runCLIPreflight)
        preflightReport = report
        bundles = manager.listBundles()
        activeBundle = report.bundle
        reloadStoreSnapshots(reconcile: reconcile)
    }

    func reloadStoreSnapshots(reconcile: Bool = false) {
        do {
            images = try manager.listImages()
            containers = try manager.listContainers(all: true)
            installedApps = try manager.listInstalledContainerApps()
        } catch {
            lastError = error.localizedDescription
        }
        if reconcile {
            Task { [weak self] in
                guard let self else { return }
                if let reconciled = try? await manager.reconcileContainers() {
                    self.containers = reconciled
                    for container in reconciled where container.state == .running {
                        if let liveApps = try? await self.manager.appList(containerRef: container.id) {
                            self.guestAppsByContainerID[container.id] = liveApps
                        }
                    }
                    if let apps = try? self.manager.listInstalledContainerApps() {
                        self.installedApps = apps
                    }
                }
            }
        }
    }

    func selectBundle(at url: URL) async {
        await runOperation("Selecting VPhone.bundle") { [self] in
            let info = try manager.useBundle(at: url.path)
            activeBundle = info
            lastNotice = info.bundlePath
            await refreshAll(runCLIPreflight: true, reconcile: false)
        }
    }

    func verifyActiveBundle() async {
        await runOperation("Verifying VPhone.bundle") { [self] in
            let info = try manager.verifyBundle(at: nil)
            activeBundle = info
            lastNotice = "SHA-256: \(String(info.cliSHA256.prefix(16)))..."
            await refreshAll(runCLIPreflight: true, reconcile: false)
        }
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
            if fileManager.fileExists(atPath: destinationLink.path) {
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
            images = try manager.listImages()
        }
    }

    func pruneImages() async {
        await runOperation("Pruning dangling images") { [self] in
            let removed = try await manager.pruneImages()
            images = try manager.listImages()
            lastNotice = "Pruned \(removed.count) image(s)"
        }
    }

    // MARK: - Containers Lifecycle

    @discardableResult
    func runContainer(options: MCContainerRunOptions) async -> MCContainerRecord? {
        await runOperation("Running container") { [self] in
            let container = try await manager.runContainer(options: options)
            containers = try manager.listContainers(all: true)
            selectedContainerID = container.id
            lastNotice = "\(container.name) is running"
            return container
        }
    }

    @discardableResult
    func createContainer(options: MCContainerCreateOptions) async -> MCContainerRecord? {
        await runOperation("Creating container") { [self] in
            let container = try await manager.createContainer(options: options)
            containers = try manager.listContainers(all: true)
            selectedContainerID = container.id
            return container
        }
    }

    func startContainer(id: String, mode: MCContainerExecutionMode? = nil) async {
        await runOperation("Starting container") { [self] in
            _ = try await manager.startContainer(reference: id, mode: mode)
            containers = try manager.listContainers(all: true)
        }
    }

    func stopContainer(id: String) async {
        await runOperation("Stopping container") { [self] in
            _ = try await manager.stopContainer(reference: id)
            containers = try manager.listContainers(all: true)
        }
    }

    func pauseContainer(id: String) async {
        await runOperation("Pausing container") { [self] in
            _ = try await manager.pauseContainer(reference: id)
            containers = try manager.listContainers(all: true)
        }
    }

    func unpauseContainer(id: String) async {
        await runOperation("Resuming container") { [self] in
            _ = try await manager.unpauseContainer(reference: id)
            containers = try manager.listContainers(all: true)
        }
    }

    func removeContainer(id: String, force: Bool = false) async {
        await runOperation("Removing container") { [self] in
            try await manager.removeContainer(reference: id, force: force)
            containers = try manager.listContainers(all: true)
            installedApps = try manager.listInstalledContainerApps()
            if selectedContainerID == id {
                selectedContainerID = nil
            }
        }
    }

    // MARK: - Library Container Apps

    func container(for app: MCInstalledContainerAppRecord) -> MCContainerRecord? {
        containers.first(where: { $0.id == app.containerID })
    }

    func iconImage(for app: MCInstalledContainerAppRecord) -> NSImage? {
        guard let url = manager.appIconURL(for: app) else {
            return nil
        }
        return NSImage(contentsOf: url)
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
            let installed = try await manager.installAppIntoContainer(
                ipaURL: ipaURL,
                targetContainerRef: targetContainerID,
                isolatedContainer: isolatedContainer,
                baseImageRef: baseImageRef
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

    func launchLibraryContainerApp(_ app: MCInstalledContainerAppRecord) async {
        activeAppOperationIDs.insert(app.id)
        defer { activeAppOperationIDs.remove(app.id) }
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
        activeAppOperationIDs.insert(app.id)
        defer { activeAppOperationIDs.remove(app.id) }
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
        let containerManager = manager
        let effectiveTimeout = max(0.05, timeoutSeconds)
        let nanos = UInt64(effectiveTimeout * 1_000_000_000)
        let gate = ContainerStopTimeoutGate()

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
        containers = (try? manager.listContainers(all: true)) ?? containers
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
        activeAppOperationIDs.insert(app.id)
        defer { activeAppOperationIDs.remove(app.id) }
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
            let list = try await manager.checkpointList(containerRef: containerID)
            snapshotsByContainerID[containerID] = list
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
            let apps = try await manager.appList(containerRef: containerID)
            guestAppsByContainerID[containerID] = apps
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
            guestAppsByContainerID[containerID] = try await manager.appList(containerRef: containerID)
            installedApps = try manager.listInstalledContainerApps()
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

    func uninstallGuestApp(containerID: String, bundleID: String) async {
        await runOperation("Uninstalling \(bundleID)") { [self] in
            _ = try await manager.appUninstall(containerRef: containerID, bundleID: bundleID)
            guestAppsByContainerID[containerID] = try await manager.appList(containerRef: containerID)
            installedApps = try manager.listInstalledContainerApps()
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

    private func runOperation<T>(_ label: String, _ work: () async throws -> T) async -> T? {
        guard !isBusy else { return nil }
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
            if let latestContainers = try? manager.listContainers(all: true) {
                containers = latestContainers
            }
            if let latestImages = try? manager.listImages() {
                images = latestImages
            }
            if let latestApps = try? manager.listInstalledContainerApps() {
                installedApps = latestApps
            }
            return nil
        }
    }
}
