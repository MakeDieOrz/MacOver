//
//  MCContainerStore.swift
//  MacOverVPhone
//

import Foundation
import Synchronization

public final class MCContainerStore: Sendable {
    public let runtimeRootURL: URL
    public let storeDirectoryURL: URL
    public let runDirectoryURL: URL

    private let stateLock = Mutex<StoreSnapshot>(StoreSnapshot())

    private struct StoreSnapshot: Codable, Equatable {
        var images: [MCImageRecord] = []
        var containers: [MCContainerRecord] = []
        var containerApps: [MCInstalledContainerAppRecord] = []
        var buildCache: [String: String] = [:] // layerDigest -> imageID
        var loaded = false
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

    private func ensureLoadedLocked(_ snapshot: inout StoreSnapshot) throws {
        if snapshot.loaded { return }
        let fm = FileManager.default
        try fm.createDirectory(at: storeDirectoryURL, withIntermediateDirectories: true)
        try fm.setAttributes([.posixPermissions: NSNumber(value: 0o700)], ofItemAtPath: storeDirectoryURL.path)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        if fm.fileExists(atPath: imagesURL.path) {
            let data = try Data(contentsOf: imagesURL)
            snapshot.images = try decoder.decode([MCImageRecord].self, from: data)
        }
        if fm.fileExists(atPath: containersURL.path) {
            let data = try Data(contentsOf: containersURL)
            snapshot.containers = try decoder.decode([MCContainerRecord].self, from: data)
        }
        if fm.fileExists(atPath: containerAppsURL.path) {
            let data = try Data(contentsOf: containerAppsURL)
            snapshot.containerApps = try decoder.decode([MCInstalledContainerAppRecord].self, from: data)
        }
        if fm.fileExists(atPath: buildCacheURL.path) {
            let data = try Data(contentsOf: buildCacheURL)
            snapshot.buildCache = try decoder.decode([String: String].self, from: data)
        }
        snapshot.loaded = true
    }

    private func persistLocked(_ snapshot: StoreSnapshot) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: storeDirectoryURL, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601

        try writeAtomically(encoder.encode(snapshot.images), to: imagesURL, mode: 0o600)
        try writeAtomically(encoder.encode(snapshot.containers), to: containersURL, mode: 0o600)
        try writeAtomically(encoder.encode(snapshot.containerApps), to: containerAppsURL, mode: 0o600)
        try writeAtomically(encoder.encode(snapshot.buildCache), to: buildCacheURL, mode: 0o600)
    }

    private func writeAtomically(_ data: Data, to targetURL: URL, mode: Int) throws {
        let tempURL = targetURL.deletingLastPathComponent()
            .appendingPathComponent(".\(targetURL.lastPathComponent).tmp-\(UUID().uuidString)")
        try data.write(to: tempURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: mode)], ofItemAtPath: tempURL.path)
        _ = Darwin.rename(tempURL.path, targetURL.path)
    }

    // MARK: - Images

    public func listImages() throws -> [MCImageRecord] {
        try stateLock.withLock { snapshot in
            try ensureLoadedLocked(&snapshot)
            return snapshot.images.sorted { $0.createdAt > $1.createdAt }
        }
    }

    public func resolveImage(_ reference: String) throws -> MCImageRecord {
        let trimmed = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw MCRuntimeError.imageNotFound(reference)
        }
        let normalizedRef = Self.normalizedImageReference(trimmed)
        return try stateLock.withLock { snapshot in
            try ensureLoadedLocked(&snapshot)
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
        try stateLock.withLock { snapshot in
            try ensureLoadedLocked(&snapshot)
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
            try persistLocked(snapshot)
        }
    }

    public func tagImage(id: String, addReference newRef: String) throws -> MCImageRecord {
        let normalized = Self.normalizedImageReference(newRef)
        return try stateLock.withLock { snapshot in
            try ensureLoadedLocked(&snapshot)
            guard let targetIndex = snapshot.images.firstIndex(where: { $0.id == id }) else {
                throw MCRuntimeError.imageNotFound(id)
            }
            for index in snapshot.images.indices where index != targetIndex {
                snapshot.images[index].references.removeAll { $0 == normalized }
            }
            if !snapshot.images[targetIndex].references.contains(normalized) {
                snapshot.images[targetIndex].references.append(normalized)
            }
            try persistLocked(snapshot)
            return snapshot.images[targetIndex]
        }
    }

    public func deleteImage(id: String) throws {
        try stateLock.withLock { snapshot in
            try ensureLoadedLocked(&snapshot)
            snapshot.images.removeAll { $0.id == id }
            snapshot.buildCache = snapshot.buildCache.filter { $0.value != id }
            try persistLocked(snapshot)
        }
    }

    public func cachedImage(forLayerDigest digest: String) throws -> MCImageRecord? {
        try stateLock.withLock { snapshot in
            try ensureLoadedLocked(&snapshot)
            guard let imageID = snapshot.buildCache[digest] else {
                return nil
            }
            return snapshot.images.first(where: { $0.id == imageID })
        }
    }

    public func recordBuildCache(layerDigest: String, imageID: String) throws {
        try stateLock.withLock { snapshot in
            try ensureLoadedLocked(&snapshot)
            snapshot.buildCache[layerDigest] = imageID
            try persistLocked(snapshot)
        }
    }

    // MARK: - Containers

    public func listContainers() throws -> [MCContainerRecord] {
        try stateLock.withLock { snapshot in
            try ensureLoadedLocked(&snapshot)
            return snapshot.containers.sorted { $0.createdAt > $1.createdAt }
        }
    }

    public func resolveContainer(_ reference: String) throws -> MCContainerRecord {
        let trimmed = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw MCRuntimeError.containerNotFound(reference)
        }
        return try stateLock.withLock { snapshot in
            try ensureLoadedLocked(&snapshot)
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
        try stateLock.withLock { snapshot in
            try ensureLoadedLocked(&snapshot)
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
            try persistLocked(snapshot)
        }
    }

    public func deleteContainer(id: String) throws {
        try stateLock.withLock { snapshot in
            try ensureLoadedLocked(&snapshot)
            snapshot.containers.removeAll { $0.id == id }
            snapshot.containerApps.removeAll { $0.containerID == id }
            try persistLocked(snapshot)
        }
        removeRuntimeToken(forContainerID: id)
    }

    // MARK: - Installed Container Apps

    public func listContainerApps(containerID: String? = nil) throws -> [MCInstalledContainerAppRecord] {
        try stateLock.withLock { snapshot in
            try ensureLoadedLocked(&snapshot)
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
        try stateLock.withLock { snapshot in
            try ensureLoadedLocked(&snapshot)
            if let index = snapshot.containerApps.firstIndex(where: { $0.id == record.id }) {
                snapshot.containerApps[index] = record
            } else {
                snapshot.containerApps.append(record)
            }
            try persistLocked(snapshot)
        }
    }

    public func removeContainerApp(containerID: String, bundleIdentifier: String) throws {
        try stateLock.withLock { snapshot in
            try ensureLoadedLocked(&snapshot)
            snapshot.containerApps.removeAll {
                $0.containerID == containerID && $0.bundleIdentifier == bundleIdentifier
            }
            try persistLocked(snapshot)
        }
    }

    public func removeAllContainerApps(forContainerID containerID: String) throws {
        try stateLock.withLock { snapshot in
            try ensureLoadedLocked(&snapshot)
            snapshot.containerApps.removeAll { $0.containerID == containerID }
            try persistLocked(snapshot)
        }
    }

    @discardableResult
    public func syncUserApps(
        _ liveApps: [MCGuestAppInfo],
        for container: MCContainerRecord
    ) throws -> [MCInstalledContainerAppRecord] {
        try stateLock.withLock { snapshot in
            try ensureLoadedLocked(&snapshot)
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

            snapshot.containerApps.removeAll { $0.containerID == container.id }
            snapshot.containerApps.append(contentsOf: syncedForContainer)
            try persistLocked(snapshot)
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
