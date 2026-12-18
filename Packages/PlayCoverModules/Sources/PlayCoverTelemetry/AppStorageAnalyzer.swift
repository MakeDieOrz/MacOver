import Darwin
import Foundation
import PlayCoverCore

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

    private final class ScanQueueBox: @unchecked Sendable {
        let queue: OperationQueue

        init() {
            let queue = OperationQueue()
            queue.name = "app.makedie.MacOver.AppStorageAnalyzer"
            queue.maxConcurrentOperationCount = 2
            queue.qualityOfService = .utility
            self.queue = queue
        }
    }

    private static let scanQueueBox = ScanQueueBox()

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

        let task = Task(priority: .utility) {
            await withCheckedContinuation { continuation in
                Self.scanQueueBox.queue.addOperation {
                    let breakdown = Self.computeBreakdown(bundleID: bundleID, targets: targets, sampledAt: now)
                    continuation.resume(returning: breakdown)
                }
            }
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

    private enum ContainerRootZone {
        case none
        case data
        case library
        case dataLibrary
    }

    private struct SendableBytesSlot: @unchecked Sendable {
        let ptr: UnsafeMutablePointer<UInt64>
    }

    private static func computeBreakdown(
        bundleID: String,
        targets: Targets,
        sampledAt: Date
    ) -> AppStorageBreakdown {
        let results = UnsafeMutablePointer<UInt64>.allocate(capacity: 6)
        results.initialize(repeating: 0, count: 6)
        defer {
            results.deinitialize(count: 6)
            results.deallocate()
        }
        let slot = SendableBytesSlot(ptr: results)

        DispatchQueue.concurrentPerform(iterations: 4) { idx in
            switch idx {
            case 0:
                slot.ptr[0] = directoryAllocatedBytes(targets.appBundleURL)
            case 1:
                slot.ptr[1] = directoryAllocatedBytes(targets.backupsURL)
            case 2:
                slot.ptr[2] = directoryAllocatedBytes(targets.metadataURL)
            default:
                let (dataBytes, cacheBytes, metalBytes) = scanContainerBytes(targets.containerURL)
                slot.ptr[3] = dataBytes
                slot.ptr[4] = cacheBytes
                slot.ptr[5] = metalBytes
            }
        }

        return AppStorageBreakdown(
            bundleID: bundleID,
            appBundleBytes: results[0],
            guestDataBytes: results[3],
            guestCachesBytes: results[4],
            metalShaderCacheBytes: results[5],
            backupsBytes: results[1],
            metadataBytes: results[2],
            sampledAt: sampledAt
        )
    }

    private static func scanContainerBytes(_ containerURL: URL?) -> (data: UInt64, caches: UInt64, metal: UInt64) {
        guard let containerURL else { return (0, 0, 0) }
        var st = stat()
        guard stat(containerURL.path, &st) == 0 else { return (0, 0, 0) }
        let mode = st.st_mode & S_IFMT
        if mode == S_IFREG {
            let bytes = UInt64(max(0, Int64(st.st_blocks) * 512))
            let lowerName = containerURL.lastPathComponent.lowercased()
            let isMetal = lowerName.contains("com.apple.metal") || lowerName.hasSuffix(".metallib")
            return isMetal ? (0, bytes, bytes) : (bytes, 0, 0)
        }
        guard mode == S_IFDIR else { return (0, 0, 0) }

        let rootFD = Darwin.open(containerURL.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard rootFD >= 0 else { return (0, 0, 0) }
        defer { _ = Darwin.close(rootFD) }

        var dataBytes: UInt64 = 0
        var cachesBytes: UInt64 = 0
        var metalBytes: UInt64 = 0
        let bulkBuf = UnsafeMutableRawPointer.allocate(byteCount: 65_536, alignment: 8)
        defer { bulkBuf.deallocate() }

        scanContainerDir(
            dirFD: rootFD,
            depth: 0,
            rootZone: .none,
            parentCaches: false,
            parentMetal: false,
            bulkBuf: bulkBuf,
            bulkBufSize: 65_536,
            dataBytes: &dataBytes,
            cachesBytes: &cachesBytes,
            metalBytes: &metalBytes
        )
        return (dataBytes, cachesBytes, metalBytes)
    }

    private static func directoryAllocatedBytes(_ rootURL: URL?) -> UInt64 {
        guard let rootURL else { return 0 }
        var st = stat()
        guard stat(rootURL.path, &st) == 0 else { return 0 }
        let mode = st.st_mode & S_IFMT
        if mode == S_IFREG {
            let alloc = Int64(st.st_blocks) * 512
            return UInt64(max(0, alloc > 0 ? alloc : Int64(st.st_size)))
        }
        guard mode == S_IFDIR else { return 0 }

        let rootFD = Darwin.open(rootURL.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard rootFD >= 0 else { return 0 }
        defer { _ = Darwin.close(rootFD) }

        let bulkBuf = UnsafeMutableRawPointer.allocate(byteCount: 65_536, alignment: 8)
        defer { bulkBuf.deallocate() }
        var total: UInt64 = 0
        scanSimpleDir(dirFD: rootFD, bulkBuf: bulkBuf, bulkBufSize: 65_536, totalBytes: &total)
        return total
    }

    private static func classifyContainerSubdir(
        namePtr: UnsafePointer<CChar>,
        depth: Int,
        rootZone: ContainerRootZone,
        parentCaches: Bool
    ) -> (nextZone: ContainerRootZone, nextCaches: Bool) {
        var nextZone: ContainerRootZone = .none
        var nextCaches = parentCaches
        if !nextCaches {
            if depth == 0 {
                if strcasecmp(namePtr, "data") == 0 {
                    nextZone = .data
                } else if strcasecmp(namePtr, "library") == 0 {
                    nextZone = .library
                } else if strcasecmp(namePtr, "tmp") == 0 {
                    nextCaches = true
                }
            } else if depth == 1 {
                switch rootZone {
                case .data:
                    if strcasecmp(namePtr, "library") == 0 {
                        nextZone = .dataLibrary
                    } else if strcasecmp(namePtr, "tmp") == 0 {
                        nextCaches = true
                    }
                case .library:
                    if strcasecmp(namePtr, "caches") == 0 {
                        nextCaches = true
                    }
                default:
                    break
                }
            } else if depth == 2 && rootZone == .dataLibrary && strcasecmp(namePtr, "caches") == 0 {
                nextCaches = true
            }
        }
        return (nextZone, nextCaches)
    }

    private static let maxDirectoryTraversalDepth = 128

    // swiftlint:disable:next function_parameter_count
    private static func scanContainerDir(
        dirFD: Int32,
        depth: Int,
        rootZone: ContainerRootZone,
        parentCaches: Bool,
        parentMetal: Bool,
        bulkBuf: UnsafeMutableRawPointer,
        bulkBufSize: Int,
        dataBytes: inout UInt64,
        cachesBytes: inout UInt64,
        metalBytes: inout UInt64
    ) {
        struct SubEntry {
            let name: String
            let zone: ContainerRootZone
            let inCaches: Bool
            let inMetal: Bool
        }
        struct ContainerScanCursor {
            let zone: ContainerRootZone
            let parentCaches: Bool
            let parentMetal: Bool
        }
        struct Frame {
            let fd: Int32
            let ownsFD: Bool
            let depth: Int
            let subdirs: [SubEntry]
            var nextIndex: Int
        }

        func readContainerFrame(
            fd: Int32,
            ownsFD: Bool,
            depth: Int,
            cursor: ContainerScanCursor
        ) -> Frame? {
            var subdirs: [SubEntry] = []
            POSIXDirWalker.walkEntries(
                dirFD: fd,
                includeAllocSize: true,
                bulkBuf: bulkBuf,
                bulkBufSize: bulkBufSize
            ) { entry in
                let isDir = entry.objType == UInt32(VDIR.rawValue)
                let isReg = entry.objType == UInt32(VREG.rawValue)
                guard isDir || isReg else { return }
                let compMetal = cursor.parentMetal
                    || strcasestr(entry.namePtr, "com.apple.metal") != nil
                    || (depth >= 1 && strncasecmp(entry.namePtr, "shader", 6) == 0)
                if isReg {
                    let isFileMetal = compMetal || (
                        entry.nameLen >= 9
                            && strcasecmp(entry.namePtr.advanced(by: entry.nameLen - 9), ".metallib") == 0
                    )
                    if isFileMetal { metalBytes += entry.allocatedBytes }
                    if cursor.parentCaches || isFileMetal {
                        cachesBytes += entry.allocatedBytes
                    } else {
                        dataBytes += entry.allocatedBytes
                    }
                } else if depth < maxDirectoryTraversalDepth {
                    let classified = classifyContainerSubdir(
                        namePtr: entry.namePtr,
                        depth: depth,
                        rootZone: cursor.zone,
                        parentCaches: cursor.parentCaches
                    )
                    subdirs.append(SubEntry(
                        name: String(cString: entry.namePtr),
                        zone: classified.nextZone,
                        inCaches: classified.nextCaches,
                        inMetal: compMetal
                    ))
                }
            }
            if subdirs.isEmpty {
                if ownsFD {
                    _ = Darwin.close(fd)
                }
                return nil
            }
            return Frame(fd: fd, ownsFD: ownsFD, depth: depth, subdirs: subdirs, nextIndex: 0)
        }

        var stack: [Frame] = []
        if let rootFrame = readContainerFrame(
            fd: dirFD,
            ownsFD: false,
            depth: depth,
            cursor: ContainerScanCursor(zone: rootZone, parentCaches: parentCaches, parentMetal: parentMetal)
        ) {
            stack.append(rootFrame)
        }

        while !stack.isEmpty {
            let lastIdx = stack.count - 1
            if stack[lastIdx].nextIndex >= stack[lastIdx].subdirs.count {
                let popped = stack.removeLast()
                if popped.ownsFD {
                    _ = Darwin.close(popped.fd)
                }
                continue
            }
            let sub = stack[lastIdx].subdirs[stack[lastIdx].nextIndex]
            let parentFD = stack[lastIdx].fd
            let childDepth = stack[lastIdx].depth + 1
            stack[lastIdx].nextIndex += 1
            let childFD = Darwin.openat(parentFD, sub.name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard childFD >= 0 else { continue }
            if let childFrame = readContainerFrame(
                fd: childFD,
                ownsFD: true,
                depth: childDepth,
                cursor: ContainerScanCursor(zone: sub.zone, parentCaches: sub.inCaches, parentMetal: sub.inMetal)
            ) {
                stack.append(childFrame)
            }
        }
    }

    private static func scanSimpleDir(
        dirFD: Int32,
        bulkBuf: UnsafeMutableRawPointer,
        bulkBufSize: Int,
        totalBytes: inout UInt64
    ) {
        struct Frame {
            let fd: Int32
            let ownsFD: Bool
            let depth: Int
            let subdirs: [String]
            var nextIndex: Int
        }

        func readSimpleFrame(fd: Int32, ownsFD: Bool, depth: Int) -> Frame? {
            var subdirs: [String] = []
            POSIXDirWalker.walkEntries(
                dirFD: fd,
                includeAllocSize: true,
                bulkBuf: bulkBuf,
                bulkBufSize: bulkBufSize
            ) { entry in
                if entry.objType == UInt32(VREG.rawValue) {
                    totalBytes += entry.allocatedBytes
                } else if entry.objType == UInt32(VDIR.rawValue), depth < maxDirectoryTraversalDepth {
                    subdirs.append(String(cString: entry.namePtr))
                }
            }
            if subdirs.isEmpty {
                if ownsFD {
                    _ = Darwin.close(fd)
                }
                return nil
            }
            return Frame(fd: fd, ownsFD: ownsFD, depth: depth, subdirs: subdirs, nextIndex: 0)
        }

        var stack: [Frame] = []
        if let rootFrame = readSimpleFrame(fd: dirFD, ownsFD: false, depth: 0) {
            stack.append(rootFrame)
        }

        while !stack.isEmpty {
            let lastIdx = stack.count - 1
            if stack[lastIdx].nextIndex >= stack[lastIdx].subdirs.count {
                let popped = stack.removeLast()
                if popped.ownsFD {
                    _ = Darwin.close(popped.fd)
                }
                continue
            }
            let name = stack[lastIdx].subdirs[stack[lastIdx].nextIndex]
            let parentFD = stack[lastIdx].fd
            let childDepth = stack[lastIdx].depth + 1
            stack[lastIdx].nextIndex += 1
            let childFD = Darwin.openat(parentFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard childFD >= 0 else { continue }
            if let childFrame = readSimpleFrame(fd: childFD, ownsFD: true, depth: childDepth) {
                stack.append(childFrame)
            }
        }
    }
}
