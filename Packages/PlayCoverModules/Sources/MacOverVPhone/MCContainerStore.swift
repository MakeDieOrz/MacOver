//
//  MCContainerStore.swift
//  MacOverVPhone
//

import Darwin
import Foundation
import Synchronization

public final class MCContainerStore: Sendable {
    public let runtimeRootURL: URL
    public let storeDirectoryURL: URL
    public let runDirectoryURL: URL

    private let stateLock = Mutex<CachedStoreState>(CachedStoreState())

    private struct FileStatStamp: Equatable {
        var exists = false
        var inode: UInt64 = 0
        var size: Int64 = 0
        var mtimeSec: Int = 0
        var mtimeNSec: Int = 0
    }

    private struct CachedStoreState {
        var snapshot = StoreSnapshot()
        var imagesStamp = FileStatStamp()
        var containersStamp = FileStatStamp()
        var containerAppsStamp = FileStatStamp()
        var buildCacheStamp = FileStatStamp()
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

    private static func fileStamp(at url: URL) -> FileStatStamp {
        var st = stat()
        guard stat(url.path, &st) == 0 else {
            return FileStatStamp()
        }
        return FileStatStamp(
            exists: true,
            inode: UInt64(st.st_ino),
            size: Int64(st.st_size),
            mtimeSec: Int(st.st_mtimespec.tv_sec),
            mtimeNSec: Int(st.st_mtimespec.tv_nsec)
        )
    }

    private func ensureStoreDirectoryPrepared() throws {
        var st = stat()
        if stat(storeDirectoryURL.path, &st) == 0 {
            if (st.st_mode & S_IFMT) == S_IFDIR, (st.st_mode & 0o777) == 0o700 {
                return
            }
        } else {
            try FileManager.default.createDirectory(at: storeDirectoryURL, withIntermediateDirectories: true)
        }
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: 0o700)],
            ofItemAtPath: storeDirectoryURL.path
        )
    }

    private func reloadChangedTablesIfNeeded(into state: inout CachedStoreState) throws {
        let initialLoad = !state.snapshot.loaded
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let imgStamp = Self.fileStamp(at: imagesURL)
        if initialLoad || imgStamp != state.imagesStamp {
            state.snapshot.images = imgStamp.exists
                ? try decoder.decode([MCImageRecord].self, from: Data(contentsOf: imagesURL))
                : []
            state.imagesStamp = imgStamp
        }

        let contStamp = Self.fileStamp(at: containersURL)
        if initialLoad || contStamp != state.containersStamp {
            state.snapshot.containers = contStamp.exists
                ? try decoder.decode([MCContainerRecord].self, from: Data(contentsOf: containersURL))
                : []
            state.containersStamp = contStamp
        }

        let appStamp = Self.fileStamp(at: containerAppsURL)
        if initialLoad || appStamp != state.containerAppsStamp {
            state.snapshot.containerApps = appStamp.exists
                ? try decoder.decode([MCInstalledContainerAppRecord].self, from: Data(contentsOf: containerAppsURL))
                : []
            state.containerAppsStamp = appStamp
        }

        let cacheStamp = Self.fileStamp(at: buildCacheURL)
        if initialLoad || cacheStamp != state.buildCacheStamp {
            state.snapshot.buildCache = cacheStamp.exists
                ? try decoder.decode([String: String].self, from: Data(contentsOf: buildCacheURL))
                : [:]
            state.buildCacheStamp = cacheStamp
        }

        state.snapshot.loaded = true
    }

    private func withStoreTransaction<T>(
        mutating: Bool = false,
        _ body: (inout StoreSnapshot) throws -> T
    ) throws -> T {
        try ensureStoreDirectoryPrepared()

        let lockFD = Darwin.open(
            lockFileURL.path,
            O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC,
            0o600
        )
        let lockOp = mutating ? LOCK_EX : LOCK_SH
        if lockFD >= 0 {
            while flock(lockFD, lockOp) != 0 && errno == EINTR {}
        }
        defer {
            if lockFD >= 0 {
                _ = flock(lockFD, LOCK_UN)
                _ = Darwin.close(lockFD)
            }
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

    private func persistChangedLocked(
        previous: StoreSnapshot,
        updated: StoreSnapshot,
        state: inout CachedStoreState
    ) throws {
        let imagesChanged = !state.imagesStamp.exists || updated.images != previous.images
        let containersChanged = !state.containersStamp.exists || updated.containers != previous.containers
        let appsChanged = !state.containerAppsStamp.exists || updated.containerApps != previous.containerApps
        let cacheChanged = !state.buildCacheStamp.exists || updated.buildCache != previous.buildCache

        guard imagesChanged || containersChanged || appsChanged || cacheChanged else {
            return
        }

        try ensureStoreDirectoryPrepared()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601

        var nextImagesStamp = state.imagesStamp
        var nextContainersStamp = state.containersStamp
        var nextAppsStamp = state.containerAppsStamp
        var nextCacheStamp = state.buildCacheStamp

        if imagesChanged {
            try writeAtomically(encoder.encode(updated.images), to: imagesURL, mode: 0o600)
            nextImagesStamp = Self.fileStamp(at: imagesURL)
        }
        if containersChanged {
            try writeAtomically(encoder.encode(updated.containers), to: containersURL, mode: 0o600)
            nextContainersStamp = Self.fileStamp(at: containersURL)
        }
        if appsChanged {
            try writeAtomically(encoder.encode(updated.containerApps), to: containerAppsURL, mode: 0o600)
            nextAppsStamp = Self.fileStamp(at: containerAppsURL)
        }
        if cacheChanged {
            try writeAtomically(encoder.encode(updated.buildCache), to: buildCacheURL, mode: 0o600)
            nextCacheStamp = Self.fileStamp(at: buildCacheURL)
        }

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
        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var offset = 0
            while offset < rawBuf.count {
                let written = Darwin.write(fd, base.advanced(by: offset), rawBuf.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                offset += written
            }
        }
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

    public func resolveImage(_ reference: String) throws -> MCImageRecord {
        let trimmed = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw MCRuntimeError.imageNotFound(reference)
        }
        let normalizedRef = Self.normalizedImageReference(trimmed)
        return try withStoreTransaction { snapshot in
            if let exactRef = snapshot.images.first(where: {
                $0.references.contains(trimmed) || $0.references.contains(normalizedRef)
            }) {
                return exactRef
            }
            if let exactID = snapshot.images.first(where: { $0.id == trimmed }) {
                return exactID
            }
            let prefixMatches = snapshot.images.filter { $0.id.hasPrefix(trimmed.lowercased()) }
            if prefixMatches.count == 1, let only = prefixMatches.first {
                return only
            }
            if prefixMatches.count > 1 {
                throw MCRuntimeError.ambiguousReference(reference)
            }
            throw MCRuntimeError.imageNotFound(reference)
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
        guard !trimmed.isEmpty else {
            throw MCRuntimeError.containerNotFound(reference)
        }
        return try withStoreTransaction { snapshot in
            if let exactName = snapshot.containers.first(where: { $0.name == trimmed }) {
                return exactName
            }
            if let exactID = snapshot.containers.first(where: { $0.id == trimmed }) {
                return exactID
            }
            let prefixMatches = snapshot.containers.filter { $0.id.hasPrefix(trimmed.lowercased()) }
            if prefixMatches.count == 1, let only = prefixMatches.first {
                return only
            }
            if prefixMatches.count > 1 {
                throw MCRuntimeError.ambiguousReference(reference)
            }
            throw MCRuntimeError.containerNotFound(reference)
        }
    }

    public func saveContainer(_ container: MCContainerRecord) throws {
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

    public func deleteContainer(id: String) throws {
        try withStoreTransaction(mutating: true) { snapshot in
            snapshot.containers.removeAll { $0.id == id }
            snapshot.containerApps.removeAll { $0.containerID == id }
        }
        removeRuntimeToken(forContainerID: id)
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
        let fm = FileManager.default
        try fm.createDirectory(at: iconsDirectoryURL, withIntermediateDirectories: true)
        try fm.setAttributes([.posixPermissions: NSNumber(value: 0o700)], ofItemAtPath: iconsDirectoryURL.path)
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
        let fm = FileManager.default
        try fm.createDirectory(at: runDirectoryURL, withIntermediateDirectories: true)
        try fm.setAttributes([.posixPermissions: NSNumber(value: 0o700)], ofItemAtPath: runDirectoryURL.path)
        let tokenURL = runDirectoryURL.appendingPathComponent("\(id).token")
        let data = Data(token.utf8)
        try writeAtomically(data, to: tokenURL, mode: 0o600)
    }

    public func readRuntimeToken(forContainerID id: String) -> String? {
        let tokenURL = runDirectoryURL.appendingPathComponent("\(id).token")
        guard let raw = try? String(contentsOf: tokenURL, encoding: .utf8) else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public func removeRuntimeToken(forContainerID id: String) {
        let tokenURL = runDirectoryURL.appendingPathComponent("\(id).token")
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
