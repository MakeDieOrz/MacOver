import Foundation
import Observation
import PlayCoverCore
import PlayCoverMCP

struct ResolverCacheHint: Codable, Equatable, Sendable {
    var preferredEngine: String
    var lastNormRect: MCPExtensionNormRect
    var updatedAt: TimeInterval
}

@MainActor
@Observable
final class MCPExtensionStore {
    let rootURL: URL
    private(set) var manifestsByBundleID: [String: MCPAppExtensionManifest] = [:]

    init(rootURL: URL? = nil) {
        self.rootURL = rootURL
            ?? PlayTools.playCoverContainer.appendingPathComponent("MCPExtensions", isDirectory: true)
        reloadAll()
    }

    var totalCommandCount: Int {
        manifestsByBundleID.values.reduce(0) { $0 + $1.commands.count }
    }

    var sortedManifests: [MCPAppExtensionManifest] {
        manifestsByBundleID.values
            .filter { !$0.commands.isEmpty }
            .sorted { lhs, rhs in
                let left = lhs.displayName ?? lhs.bundleID
                let right = rhs.displayName ?? rhs.bundleID
                return left.localizedStandardCompare(right) == .orderedAscending
            }
    }

    func reloadAll() {
        let bundleIDs = MCPExtensionBundleIO.listBundleIDs(rootDir: rootURL)
        var loaded: [String: MCPAppExtensionManifest] = [:]
        for bundleID in bundleIDs {
            if let manifest = try? MCPExtensionBundleIO.loadManifest(bundleID: bundleID, rootDir: rootURL) {
                loaded[bundleID] = manifest
            }
        }
        manifestsByBundleID = loaded
    }

    func manifest(for bundleID: String) -> MCPAppExtensionManifest? {
        manifestsByBundleID[bundleID]
            ?? (try? MCPExtensionBundleIO.loadManifest(bundleID: bundleID, rootDir: rootURL))
    }

    func saveManifest(_ manifest: MCPAppExtensionManifest) throws {
        var copy = manifest
        copy.updatedAt = ISO8601DateFormatter().string(from: Date())
        try MCPExtensionBundleIO.saveManifest(copy, rootDir: rootURL)
        manifestsByBundleID[copy.bundleID] = copy
    }

    func deleteManifest(for bundleID: String) throws {
        try MCPExtensionBundleIO.deleteManifest(bundleID: bundleID, rootDir: rootURL)
        manifestsByBundleID.removeValue(forKey: bundleID)
    }

    func deleteCommand(name: String, bundleID: String) throws {
        guard var existing = manifest(for: bundleID) else { return }
        existing.commands.removeAll { $0.name == name }
        if existing.commands.isEmpty {
            try deleteManifest(for: bundleID)
        } else {
            try saveManifest(existing)
        }
    }

    func setCommandEnabled(_ enabled: Bool, name: String, bundleID: String) throws {
        guard var existing = manifest(for: bundleID),
              let idx = existing.commands.firstIndex(where: { $0.name == name }) else {
            return
        }
        existing.commands[idx].enabled = enabled
        try saveManifest(existing)
    }

    func setCommandRequiresConfirmation(_ required: Bool, name: String, bundleID: String) throws {
        guard var existing = manifest(for: bundleID),
              let idx = existing.commands.firstIndex(where: { $0.name == name }) else {
            return
        }
        existing.commands[idx].requiresConfirmation = required
        try saveManifest(existing)
    }

    func assetURL(named assetName: String, bundleID: String) -> URL? {
        MCPExtensionBundleIO.assetURL(bundleID: bundleID, assetName: assetName, rootDir: rootURL)
    }

    func exportPackage(for bundleID: String, to destinationURL: URL) throws {
        try MCPExtensionBundleIO.exportPortablePackage(bundleID: bundleID, rootDir: rootURL, to: destinationURL)
    }

    @discardableResult
    func importPackage(from sourceURL: URL, targetBundleID: String? = nil) throws -> MCPAppExtensionManifest {
        let imported = try MCPExtensionBundleIO.importPortablePackage(
            from: sourceURL,
            rootDir: rootURL,
            overrideBundleID: targetBundleID
        )
        manifestsByBundleID[imported.bundleID] = imported
        return imported
    }

    // MARK: - Host-Private Self-Healing Resolver Cache

    private func resolverCacheURL(for bundleID: String) -> URL? {
        guard let dir = try? MCPExtensionBundleIO.bundleDirectory(bundleID: bundleID, rootDir: rootURL) else {
            return nil
        }
        return dir.appendingPathComponent(MCPExtensionBundleIO.resolverCacheFilename)
    }

    func cachedHint(bundleID: String, key: String) -> ResolverCacheHint? {
        guard let url = resolverCacheURL(for: bundleID),
              let data = try? Data(contentsOf: url),
              let dict = try? JSONDecoder().decode([String: ResolverCacheHint].self, from: data) else {
            return nil
        }
        return dict[key]
    }

    func recordHint(bundleID: String, key: String, hint: ResolverCacheHint) {
        guard let dir = try? MCPExtensionBundleIO.bundleDirectory(bundleID: bundleID, rootDir: rootURL) else {
            return
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(MCPExtensionBundleIO.resolverCacheFilename)
        var dict: [String: ResolverCacheHint] = [:]
        if let existingData = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode([String: ResolverCacheHint].self, from: existingData) {
            dict = decoded
        }
        dict[key] = hint
        if dict.count > 128 {
            let trimmed = dict.sorted { $0.value.updatedAt > $1.value.updatedAt }.prefix(96)
            dict = Dictionary(uniqueKeysWithValues: trimmed.map { ($0.key, $0.value) })
        }
        if let encoded = try? JSONEncoder().encode(dict) {
            try? encoded.write(to: url, options: [.atomic])
        }
    }

    func invalidateCache(for bundleID: String) {
        guard let url = resolverCacheURL(for: bundleID) else { return }
        try? FileManager.default.removeItem(at: url)
    }
}
