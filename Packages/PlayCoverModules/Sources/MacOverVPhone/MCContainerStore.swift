//
//  MCContainerStore.swift
//  MacOverVPhone
//

import Darwin
import Foundation
import PlayCoverCore
import Synchronization

public final class MCContainerStore: Sendable {
    public let runtimeRootURL: URL
    public let storeDirectoryURL: URL
    public let runDirectoryURL: URL

    private let stateLock = Mutex<CachedStoreState>(CachedStoreState())

    private struct CachedStoreState {
        var snapshot = StoreSnapshot()
        var imagesStamp: FileStatStamp?
        var containersStamp: FileStatStamp?
        var containerAppsStamp: FileStatStamp?
        var buildCacheStamp: FileStatStamp?
    }

    private struct StoreSnapshot: Codable, Equatable {
        var images: [MCImageRecord] = []
        var containers: [MCContainerRecord] = []
        var containerApps: [MCInstalledContainerAppRecord] = []
        var buildCache: [String: String] = [:] // layerDigest -> imageID
        var loaded = false
    }

    private var lockFileURL: URL {
        storeDirectoryURL.appendingPathComponent(".store.lock")
    }

    public init(runtimeRootURL: URL) {
        self.runtimeRootURL = runtimeRootURL
        self.storeDirectoryURL = runtimeRootURL.appendingPathComponent("store", isDirectory: true)
        self.runDirectoryURL = runtimeRootURL.appendingPathComponent("run", isDirectory: true)
    }

    public var iconsDirectoryURL: URL {
        storeDirectoryURL.appendingPathComponent("icons", isDirectory: true)
    }

    private var imagesURL: URL {
        storeDirectoryURL.appendingPathComponent("images.json")
    }

    private var containersURL: URL {
        storeDirectoryURL.appendingPathComponent("containers.json")
    }

    private var containerAppsURL: URL {
        storeDirectoryURL.appendingPathComponent("container-apps.json")
    }

    private var buildCacheURL: URL {
        storeDirectoryURL.appendingPathComponent("build-cache.json")
    }

    private static func validateSafeStoreID(_ id: String, kind: String = "identifier") throws -> String {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed != ".",
              trimmed != "..",
              !trimmed.contains(".."),
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains("\0") else {
            throw MCRuntimeError.invalidArguments("Unsafe container store \(kind) '\(id)'.")
        }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-")
        guard trimmed.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            throw MCRuntimeError.invalidArguments("Invalid characters in store \(kind) '\(id)'.")
        }
        return trimmed
    }

    private func ensurePrivateDirectory(_ directoryURL: URL) throws {
        var lst = stat()
        if lstat(directoryURL.path, &lst) == 0 {
            guard (lst.st_mode & S_IFMT) == S_IFDIR else {
                throw MCRuntimeError.invalidArguments("Store directory is not a directory: \(directoryURL.path)")
            }
        } else {
            try FileManager.default.createDirectory(
                at: directoryURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: 0o700)]
            )
        }
        let fd = Darwin.open(directoryURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EACCES)
        }
        defer { _ = Darwin.close(fd) }
        _ = Darwin.fchmod(fd, mode_t(0o700))
    }

    private func reloadTableIfChanged<Value: Decodable>(
        at url: URL,
        initialLoad: Bool,
        stamp: inout FileStatStamp?,
        decoder: JSONDecoder,
        assign: (Value?) -> Void
    ) throws {
        let current = FileStatStamp(url: url)
        guard initialLoad || current != stamp else { return }
        assign(try current.map { _ in try decoder.decode(Value.self, from: Data(contentsOf: url)) })
        stamp = current
    }

    private func reloadChangedTablesIfNeeded(into state: inout CachedStoreState) throws {
        let initialLoad = !state.snapshot.loaded
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        try reloadTableIfChanged(at: imagesURL, initialLoad: initialLoad, stamp: &state.imagesStamp, decoder: decoder) {
            state.snapshot.images = $0 ?? []
        }
        try reloadTableIfChanged(
            at: containersURL,
            initialLoad: initialLoad,
            stamp: &state.containersStamp,
            decoder: decoder
        ) { state.snapshot.containers = $0 ?? [] }
        try reloadTableIfChanged(
            at: containerAppsURL,
            initialLoad: initialLoad,
            stamp: &state.containerAppsStamp,
            decoder: decoder
        ) { state.snapshot.containerApps = $0 ?? [] }
        try reloadTableIfChanged(
            at: buildCacheURL,
            initialLoad: initialLoad,
            stamp: &state.buildCacheStamp,
            decoder: decoder
        ) { state.snapshot.buildCache = $0 ?? [:] }

        state.snapshot.loaded = true
    }

    private func withStoreTransaction<T>(
        mutating: Bool = false,
        _ body: (inout StoreSnapshot) throws -> T
    ) throws -> T {
        try ensurePrivateDirectory(storeDirectoryURL)

        let lockFD = Darwin.open(
            lockFileURL.path,
            O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC,
            0o600
        )
        guard lockFD >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let lockOp = mutating ? LOCK_EX : LOCK_SH
        while flock(lockFD, lockOp) != 0 {
            if errno == EINTR { continue }
            let lockErr = errno
            _ = Darwin.close(lockFD)
            throw POSIXError(POSIXErrorCode(rawValue: lockErr) ?? .EIO)
        }
        defer {
            _ = flock(lockFD, LOCK_UN)
            _ = Darwin.close(lockFD)
        }

        return try stateLock.withLock { state in
            try reloadChangedTablesIfNeeded(into: &state)
            var working = state.snapshot
            let result = try body(&working)
            if mutating {
                try persistChangedLocked(
                    previous: state.snapshot,
                    updated: working,
                    state: &state
                )
            }
            state.snapshot = working
            return result
        }
    }

    private func persistTableIfChanged<Value: Encodable & Equatable>(
        previous: Value,
        updated: Value,
        at url: URL,
        stamp: inout FileStatStamp?,
        encoder: JSONEncoder
    ) throws {
        guard stamp == nil || updated != previous else { return }
        try ensurePrivateDirectory(storeDirectoryURL)
        try writeAtomically(encoder.encode(updated), to: url, mode: 0o600)
        stamp = FileStatStamp(url: url)
    }

    private func persistChangedLocked(
        previous: StoreSnapshot,
        updated: StoreSnapshot,
        state: inout CachedStoreState
    ) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601

        var nextImagesStamp = state.imagesStamp
        var nextContainersStamp = state.containersStamp
        var nextAppsStamp = state.containerAppsStamp
        var nextCacheStamp = state.buildCacheStamp

        try persistTableIfChanged(
            previous: previous.images,
            updated: updated.images,
            at: imagesURL,
            stamp: &nextImagesStamp,
            encoder: encoder
        )
        try persistTableIfChanged(
            previous: previous.containers,
            updated: updated.containers,
            at: containersURL,
            stamp: &nextContainersStamp,
            encoder: encoder
        )
        try persistTableIfChanged(
            previous: previous.containerApps,
            updated: updated.containerApps,
            at: containerAppsURL,
            stamp: &nextAppsStamp,
            encoder: encoder
        )
        try persistTableIfChanged(
            previous: previous.buildCache,
            updated: updated.buildCache,
            at: buildCacheURL,
            stamp: &nextCacheStamp,
            encoder: encoder
        )

        state.imagesStamp = nextImagesStamp
        state.containersStamp = nextContainersStamp
        state.containerAppsStamp = nextAppsStamp
        state.buildCacheStamp = nextCacheStamp
    }

    private func writeAtomically(_ data: Data, to targetURL: URL, mode: Int) throws {
        let tempURL = targetURL.deletingLastPathComponent()
            .appendingPathComponent(".\(targetURL.lastPathComponent).tmp-\(UUID().uuidString)")
        let fileMode = mode_t(mode)
        let fd = Darwin.open(
            tempURL.path,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
            fileMode
        )
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EACCES)
        }
        var isClosed = false
        var renamed = false
        defer {
            if !isClosed {
                _ = Darwin.close(fd)
            }
            if !renamed {
                _ = Darwin.unlink(tempURL.path)
            }
        }
        try POSIXFileIO.writeAll(fd: fd, data: data)
        _ = Darwin.fchmod(fd, fileMode)
        _ = Darwin.fsync(fd)
        if Darwin.close(fd) != 0 {
            let err = errno
            isClosed = true
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }
        isClosed = true
        if Darwin.rename(tempURL.path, targetURL.path) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        renamed = true
    }

    public func loadAllSnapshots() throws -> (
        images: [MCImageRecord],
        containers: [MCContainerRecord],
        containerApps: [MCInstalledContainerAppRecord]
    ) {
        try withStoreTransaction { snapshot in
            let sortedImages = snapshot.images.sorted { $0.createdAt > $1.createdAt }
            let sortedContainers = snapshot.containers.sorted { $0.createdAt > $1.createdAt }
            let sortedApps = snapshot.containerApps.sorted { lhs, rhs in
                if lhs.installedAt != rhs.installedAt {
                    return lhs.installedAt > rhs.installedAt
                }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
            return (sortedImages, sortedContainers, sortedApps)
        }
    }

    // MARK: - Images

    public func listImages() throws -> [MCImageRecord] {
        try withStoreTransaction { snapshot in
            snapshot.images.sorted { $0.createdAt > $1.createdAt }
        }
    }

    private func resolveRecord<Record>(
        _ reference: String,
        in records: [Record],
        id: (Record) -> String,
        primaryMatch: (Record) -> Bool,
        notFound: (String) -> MCRuntimeError
    ) throws -> Record {
        let trimmed = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw notFound(reference)
        }
        if let primary = records.first(where: primaryMatch) {
            return primary
        }
        if let exactID = records.first(where: { id($0) == trimmed }) {
            return exactID
        }
        let lowerPrefix = trimmed.lowercased()
        let prefixMatches = records.filter { id($0).hasPrefix(lowerPrefix) }
        if prefixMatches.count == 1, let only = prefixMatches.first {
            return only
        }
        if prefixMatches.count > 1 {
            throw MCRuntimeError.ambiguousReference(reference)
        }
        throw notFound(reference)
    }

    public func resolveImage(_ reference: String) throws -> MCImageRecord {
        let trimmed = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedRef = Self.normalizedImageReference(trimmed)
        return try withStoreTransaction { snapshot in
            try resolveRecord(
                reference,
                in: snapshot.images,
                id: \.id,
                primaryMatch: { $0.references.contains(trimmed) || $0.references.contains(normalizedRef) },
                notFound: MCRuntimeError.imageNotFound
            )
        }
    }

    public func saveImage(_ image: MCImageRecord) throws {
        try withStoreTransaction(mutating: true) { snapshot in
            for newRef in image.references {
                for index in snapshot.images.indices where snapshot.images[index].id != image.id {
                    snapshot.images[index].references.removeAll { $0 == newRef }
                }
            }
            if let index = snapshot.images.firstIndex(where: { $0.id == image.id }) {
                var existingRefs = snapshot.images[index].references
                for ref in image.references where !existingRefs.contains(ref) {
                    existingRefs.append(ref)
                }
                var updated = image
                updated.references = existingRefs
                snapshot.images[index] = updated
            } else {
                snapshot.images.append(image)
            }
        }
    }

    public func tagImage(id: String, addReference newRef: String) throws -> MCImageRecord {
        let normalized = Self.normalizedImageReference(newRef)
        return try withStoreTransaction(mutating: true) { snapshot in
            guard let targetIndex = snapshot.images.firstIndex(where: { $0.id == id }) else {
                throw MCRuntimeError.imageNotFound(id)
            }
            for index in snapshot.images.indices where index != targetIndex {
                snapshot.images[index].references.removeAll { $0 == normalized }
            }
            if !snapshot.images[targetIndex].references.contains(normalized) {
                snapshot.images[targetIndex].references.append(normalized)
            }
            return snapshot.images[targetIndex]
        }
    }

    public func deleteImage(id: String) throws {
        try withStoreTransaction(mutating: true) { snapshot in
            snapshot.images.removeAll { $0.id == id }
            snapshot.buildCache = snapshot.buildCache.filter { $0.value != id }
        }
    }

    public func cachedImage(forLayerDigest digest: String) throws -> MCImageRecord? {
        try withStoreTransaction { snapshot in
            guard let imageID = snapshot.buildCache[digest] else {
                return nil
            }
            return snapshot.images.first(where: { $0.id == imageID })
        }
    }

    public func recordBuildCache(layerDigest: String, imageID: String) throws {
        try withStoreTransaction(mutating: true) { snapshot in
            snapshot.buildCache[layerDigest] = imageID
        }
    }

    // MARK: - Containers

    public func listContainers() throws -> [MCContainerRecord] {
        try withStoreTransaction { snapshot in
            snapshot.containers.sorted { $0.createdAt > $1.createdAt }
        }
    }

    public func resolveContainer(_ reference: String) throws -> MCContainerRecord {
        let trimmed = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        return try withStoreTransaction { snapshot in
            try resolveRecord(
                reference,
                in: snapshot.containers,
                id: \.id,
                primaryMatch: { $0.name == trimmed },
                notFound: MCRuntimeError.containerNotFound
            )
        }
    }

    public func saveContainer(_ container: MCContainerRecord) throws {
        _ = try Self.validateSafeStoreID(container.id, kind: "container ID")
        try withStoreTransaction(mutating: true) { snapshot in
            if let conflict = snapshot.containers.first(where: {
                $0.name == container.name && $0.id != container.id
            }) {
                throw MCRuntimeError.duplicateName(conflict.name)
            }
            if let index = snapshot.containers.firstIndex(where: { $0.id == container.id }) {
                snapshot.containers[index] = container
            } else {
                snapshot.containers.append(container)
            }
        }
    }

    @discardableResult
    public func updateContainerIfStateMatches(
        id: String,
        expectedState: MCContainerState,
        mutate: (inout MCContainerRecord) -> Void
    ) throws -> MCContainerRecord? {
        let safeID = try Self.validateSafeStoreID(id, kind: "container ID")
        return try withStoreTransaction(mutating: true) { snapshot in
            guard let index = snapshot.containers.firstIndex(where: { $0.id == safeID }),
                  snapshot.containers[index].state == expectedState else {
                return nil
            }
            mutate(&snapshot.containers[index])
            return snapshot.containers[index]
        }
    }

    public func deleteContainer(id: String) throws {
        let safeID = try Self.validateSafeStoreID(id, kind: "container ID")
        try withStoreTransaction(mutating: true) { snapshot in
            snapshot.containers.removeAll { $0.id == safeID }
            snapshot.containerApps.removeAll { $0.containerID == safeID }
        }
        removeRuntimeToken(forContainerID: safeID)
    }

    // MARK: - Installed Container Apps

    public func listContainerApps(containerID: String? = nil) throws -> [MCInstalledContainerAppRecord] {
        try withStoreTransaction { snapshot in
            let filtered: [MCInstalledContainerAppRecord]
            if let containerID {
                filtered = snapshot.containerApps.filter { $0.containerID == containerID }
            } else {
                filtered = snapshot.containerApps
            }
            return filtered.sorted { lhs, rhs in
                if lhs.installedAt != rhs.installedAt {
                    return lhs.installedAt > rhs.installedAt
                }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
        }
    }

    public func saveContainerApp(_ record: MCInstalledContainerAppRecord) throws {
        try withStoreTransaction(mutating: true) { snapshot in
            if let index = snapshot.containerApps.firstIndex(where: { $0.id == record.id }) {
                snapshot.containerApps[index] = record
            } else {
                snapshot.containerApps.append(record)
            }
        }
    }

    public func removeContainerApp(containerID: String, bundleIdentifier: String) throws {
        try withStoreTransaction(mutating: true) { snapshot in
            snapshot.containerApps.removeAll {
                $0.containerID == containerID && $0.bundleIdentifier == bundleIdentifier
            }
        }
    }

    public func removeAllContainerApps(forContainerID containerID: String) throws {
        try withStoreTransaction(mutating: true) { snapshot in
            snapshot.containerApps.removeAll { $0.containerID == containerID }
        }
    }

    @discardableResult
    public func syncUserApps(
        _ liveApps: [MCGuestAppInfo],
        for container: MCContainerRecord
    ) throws -> [MCInstalledContainerAppRecord] {
        try syncAndUpsertContainerApps(liveApps, upsert: nil, for: container)
    }

    @discardableResult
    public func syncAndUpsertContainerApps(
        _ liveApps: [MCGuestAppInfo],
        upsert record: MCInstalledContainerAppRecord?,
        for container: MCContainerRecord
    ) throws -> [MCInstalledContainerAppRecord] {
        try withStoreTransaction(mutating: true) { snapshot in
            let existingByBundle = Dictionary(
                snapshot.containerApps
                    .filter { $0.containerID == container.id }
                    .map { ($0.bundleIdentifier, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            let isDedicated = container.labels["org.macover.role"] == "dedicated"
            var syncedForContainer: [MCInstalledContainerAppRecord] = []

            for app in liveApps {
                let existing = existingByBundle[app.bundleIdentifier]
                let isUserApp = app.appType?.lowercased() == "user"
                guard isUserApp || existing != nil else { continue }
                let updated = MCInstalledContainerAppRecord(
                    bundleIdentifier: app.bundleIdentifier,
                    name: app.name.isEmpty ? (existing?.name ?? app.bundleIdentifier) : app.name,
                    version: app.version ?? existing?.version,
                    containerID: container.id,
                    containerName: container.name,
                    isDedicatedContainer: isDedicated,
                    iconFileName: existing?.iconFileName,
                    installedAt: existing?.installedAt ?? Date()
                )
                syncedForContainer.append(updated)
            }

            if let record {
                if let index = syncedForContainer.firstIndex(where: { $0.id == record.id }) {
                    syncedForContainer[index] = record
                } else {
                    syncedForContainer.append(record)
                }
            }

            snapshot.containerApps.removeAll { $0.containerID == container.id }
            snapshot.containerApps.append(contentsOf: syncedForContainer)
            return syncedForContainer
        }
    }

    public func saveAppIcon(_ pngData: Data, forBundleID bundleID: String) throws -> String {
        try ensurePrivateDirectory(iconsDirectoryURL)
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-_"))
        let sanitized = String(bundleID.unicodeScalars.map {
            allowed.contains($0) ? Character($0) : "-"
        })
        let fileName = "\(sanitized.isEmpty ? "app" : sanitized).png"
        let dstURL = iconsDirectoryURL.appendingPathComponent(fileName)
        try writeAtomically(pngData, to: dstURL, mode: 0o600)
        return fileName
    }

    public func iconURL(fileName: String) -> URL {
        iconsDirectoryURL.appendingPathComponent(fileName)
    }

    // MARK: - Ephemeral Runtime Tokens (0600, never stored in containers.json)

    public func writeRuntimeToken(_ token: String, forContainerID id: String) throws {
        let safeID = try Self.validateSafeStoreID(id, kind: "container ID")
        try ensurePrivateDirectory(runDirectoryURL)
        let tokenURL = runDirectoryURL.appendingPathComponent("\(safeID).token")
        let data = Data(token.utf8)
        try writeAtomically(data, to: tokenURL, mode: 0o600)
    }

    public func readRuntimeToken(forContainerID id: String) -> String? {
        guard let safeID = try? Self.validateSafeStoreID(id, kind: "container ID") else {
            return nil
        }
        let tokenURL = runDirectoryURL.appendingPathComponent("\(safeID).token")
        guard let rawData = try? POSIXFileIO.readRegularFileNoFollow(at: tokenURL, maxBytes: 16_384),
              let raw = String(data: rawData, encoding: .utf8) else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public func removeRuntimeToken(forContainerID id: String) {
        guard let safeID = try? Self.validateSafeStoreID(id, kind: "container ID") else {
            return
        }
        let tokenURL = runDirectoryURL.appendingPathComponent("\(safeID).token")
        try? FileManager.default.removeItem(at: tokenURL)
    }

    public static func normalizedImageReference(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trimmed }
        if trimmed.contains(":") {
            return trimmed
        }
        return "\(trimmed):latest"
    }
}
