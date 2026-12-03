import Foundation

/// Computes 5-bucket disk storage breakdowns with a 5-minute TTL cache per bundle identifier.
public actor AppStorageAnalyzer {
    public struct Targets: Sendable {
        public let appBundleURL: URL?
        public let containerURL: URL?
        public let backupsURL: URL?
        public let metadataURL: URL?

        public init(
            appBundleURL: URL? = nil,
            containerURL: URL? = nil,
            backupsURL: URL? = nil,
            metadataURL: URL? = nil
        ) {
            self.appBundleURL = appBundleURL
            self.containerURL = containerURL
            self.backupsURL = backupsURL
            self.metadataURL = metadataURL
        }
    }

    private struct CacheEntry {
        let breakdown: AppStorageBreakdown
        let cachedAt: Date
    }

    private struct InFlightEntry {
        let token: UUID
        let task: Task<AppStorageBreakdown, Never>
    }

    private var cache: [String: CacheEntry] = [:]
    private var inFlight: [String: InFlightEntry] = [:]
    private var bundleGenerations: [String: UInt64] = [:]
    private var globalGeneration: UInt64 = 0
    private let ttlSeconds: TimeInterval

    public init(ttlSeconds: TimeInterval = 300) {
        self.ttlSeconds = ttlSeconds
    }

    public func cachedBreakdown(for bundleID: String) -> AppStorageBreakdown? {
        guard let entry = cache[bundleID],
              Date().timeIntervalSince(entry.cachedAt) < ttlSeconds else {
            return nil
        }
        return entry.breakdown
    }

    public func invalidate(bundleID: String? = nil) {
        if let bundleID {
            bundleGenerations[bundleID, default: 0] &+= 1
            cache.removeValue(forKey: bundleID)
            inFlight.removeValue(forKey: bundleID)
        } else {
            globalGeneration &+= 1
            cache.removeAll()
            inFlight.removeAll()
        }
    }

    public func analyze(
        bundleID: String,
        targets: Targets,
        forceRefresh: Bool = false,
        now: Date = Date()
    ) async -> AppStorageBreakdown {
        if !forceRefresh,
           let entry = cache[bundleID],
           now.timeIntervalSince(entry.cachedAt) < ttlSeconds {
            return entry.breakdown
        }

        if !forceRefresh, let existing = inFlight[bundleID] {
            return await existing.task.value
        }

        if forceRefresh {
            bundleGenerations[bundleID, default: 0] &+= 1
        }
        let startGlobalGen = globalGeneration
        let startBundleGen = bundleGenerations[bundleID, default: 0]
        let token = UUID()

        let task = Task.detached(priority: .utility) {
            Self.computeBreakdown(bundleID: bundleID, targets: targets, sampledAt: now)
        }
        inFlight[bundleID] = InFlightEntry(token: token, task: task)

        let breakdown = await task.value

        if inFlight[bundleID]?.token == token {
            inFlight.removeValue(forKey: bundleID)
        }
        if globalGeneration == startGlobalGen,
           bundleGenerations[bundleID, default: 0] == startBundleGen {
            cache[bundleID] = CacheEntry(breakdown: breakdown, cachedAt: now)
        }
        return breakdown
    }

    private static func computeBreakdown(
        bundleID: String,
        targets: Targets,
        sampledAt: Date
    ) -> AppStorageBreakdown {
        let appBytes = directoryAllocatedBytes(targets.appBundleURL)
        let backupsBytes = directoryAllocatedBytes(targets.backupsURL)
        let metadataBytes = directoryAllocatedBytes(targets.metadataURL)
        let (dataBytes, cacheBytes, metalBytes) = scanContainerBytes(targets.containerURL)

        return AppStorageBreakdown(
            bundleID: bundleID,
            appBundleBytes: appBytes,
            guestDataBytes: dataBytes,
            guestCachesBytes: cacheBytes,
            metalShaderCacheBytes: metalBytes,
            backupsBytes: backupsBytes,
            metadataBytes: metadataBytes,
            sampledAt: sampledAt
        )
    }

    private static func scanContainerBytes(_ containerURL: URL?) -> (data: UInt64, caches: UInt64, metal: UInt64) {
        guard let containerURL else { return (0, 0, 0) }
        var dataBytes: UInt64 = 0
        var cachesBytes: UInt64 = 0
        var metalBytes: UInt64 = 0
        let rootPath = containerURL.standardizedFileURL.path

        enumerateAllocatedFiles(under: containerURL) { url, bytes in
            let relPath = relativePath(of: url, under: rootPath).lowercased()
            let isMetal = relPath.contains("com.apple.metal")
                || relPath.hasSuffix(".metallib")
                || relPath.contains("/shader")
            if isMetal {
                metalBytes += bytes
            }
            if relPath.hasPrefix("data/library/caches/")
                || relPath.hasPrefix("library/caches/")
                || relPath.hasPrefix("data/tmp/")
                || relPath.hasPrefix("tmp/")
                || isMetal {
                cachesBytes += bytes
            } else {
                dataBytes += bytes
            }
        }
        return (dataBytes, cachesBytes, metalBytes)
    }

    private static func relativePath(of fileURL: URL, under rootPath: String) -> String {
        let path = fileURL.standardizedFileURL.path
        if path.hasPrefix(rootPath + "/") {
            return String(path.dropFirst(rootPath.count + 1))
        }
        return path
    }

    private static func directoryAllocatedBytes(_ rootURL: URL?) -> UInt64 {
        guard let rootURL else { return 0 }
        var total: UInt64 = 0
        enumerateAllocatedFiles(under: rootURL) { _, bytes in
            total += bytes
        }
        return total
    }

    private static func enumerateAllocatedFiles(
        under rootURL: URL,
        visitor: (URL, UInt64) -> Void
    ) {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: rootURL.path, isDirectory: &isDir) else { return }
        let keys: [URLResourceKey] = [
            .isRegularFileKey,
            .isSymbolicLinkKey,
            .totalFileAllocatedSizeKey,
            .fileAllocatedSizeKey,
            .fileSizeKey
        ]
        if !isDir.boolValue {
            if let bytes = allocatedFileSize(for: rootURL, keys: keys) {
                visitor(rootURL, bytes)
            }
            return
        }
        guard let enumerator = fm.enumerator(
            at: rootURL,
            includingPropertiesForKeys: keys,
            options: [],
            errorHandler: nil
        ) else { return }

        for case let fileURL as URL in enumerator {
            if let bytes = allocatedFileSize(for: fileURL, keys: keys) {
                visitor(fileURL, bytes)
            }
        }
    }

    private static func allocatedFileSize(for url: URL, keys: [URLResourceKey]) -> UInt64? {
        guard let values = try? url.resourceValues(forKeys: Set(keys)),
              values.isSymbolicLink != true,
              values.isRegularFile == true else {
            return nil
        }
        if let total = values.totalFileAllocatedSize {
            return UInt64(max(0, total))
        }
        if let allocated = values.fileAllocatedSize {
            return UInt64(max(0, allocated))
        }
        if let fileSize = values.fileSize {
            return UInt64(max(0, fileSize))
        }
        return nil
    }
}
