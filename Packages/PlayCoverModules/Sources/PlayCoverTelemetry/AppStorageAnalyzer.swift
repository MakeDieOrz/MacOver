import Darwin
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
        nameLen: Int,
        depth: Int,
        rootZone: ContainerRootZone,
        parentCaches: Bool
    ) -> (nextZone: ContainerRootZone, nextCaches: Bool) {
        var nextZone: ContainerRootZone = .none
        var nextCaches = parentCaches
        if !nextCaches {
            if depth == 0 {
                if equalsASCIICI(namePtr, len: nameLen, literal: "data") {
                    nextZone = .data
                } else if equalsASCIICI(namePtr, len: nameLen, literal: "library") {
                    nextZone = .library
                } else if equalsASCIICI(namePtr, len: nameLen, literal: "tmp") {
                    nextCaches = true
                }
            } else if depth == 1 {
                switch rootZone {
                case .data:
                    if equalsASCIICI(namePtr, len: nameLen, literal: "library") {
                        nextZone = .dataLibrary
                    } else if equalsASCIICI(namePtr, len: nameLen, literal: "tmp") {
                        nextCaches = true
                    }
                case .library:
                    if equalsASCIICI(namePtr, len: nameLen, literal: "caches") {
                        nextCaches = true
                    }
                default:
                    break
                }
            } else if depth == 2 && rootZone == .dataLibrary {
                if equalsASCIICI(namePtr, len: nameLen, literal: "caches") {
                    nextCaches = true
                }
            }
        }
        return (nextZone, nextCaches)
    }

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
        var alist = makeBulkAttrList()
        var subdirs: [(name: String, zone: ContainerRootZone, inCaches: Bool, inMetal: Bool)] = []
        var needsFallback = false

        while true {
            let count = getattrlistbulk(dirFD, &alist, bulkBuf, bulkBufSize, 0)
            if count < 0 {
                if errno == EINTR {
                    continue
                }
                needsFallback = true
                break
            }
            if count == 0 {
                break
            }
            var offset = 0
            for _ in 0..<count {
                let entryPtr = bulkBuf.advanced(by: offset)
                let entryLen = Int(entryPtr.loadUnaligned(as: UInt32.self))
                guard entryLen > 0, offset + entryLen <= bulkBufSize else { break }

                let parsed = parseBulkEntry(entryPtr: entryPtr, entryLen: entryLen)
                offset += entryLen
                guard let namePtr = parsed.namePtr,
                      parsed.nameLen > 0,
                      !isDotOrDotDot(namePtr, len: parsed.nameLen) else {
                    continue
                }

                let isDir = parsed.objType == UInt32(VDIR.rawValue)
                let isReg = parsed.objType == UInt32(VREG.rawValue)
                guard isDir || isReg else { continue }

                let compMetal = parentMetal
                    || containsASCIICI(namePtr, len: parsed.nameLen, needle: "com.apple.metal")
                    || (depth >= 1 && startsWithASCIICI(namePtr, len: parsed.nameLen, prefix: "shader"))

                if isReg {
                    let isFileMetal = compMetal || endsWithASCIICI(namePtr, len: parsed.nameLen, suffix: ".metallib")
                    let bytes = parsed.allocatedBytes
                    if isFileMetal {
                        metalBytes += bytes
                    }
                    if parentCaches || isFileMetal {
                        cachesBytes += bytes
                    } else {
                        dataBytes += bytes
                    }
                } else {
                    let classified = classifyContainerSubdir(
                        namePtr: namePtr,
                        nameLen: parsed.nameLen,
                        depth: depth,
                        rootZone: rootZone,
                        parentCaches: parentCaches
                    )
                    subdirs.append((String(cString: namePtr), classified.nextZone, classified.nextCaches, compMetal))
                }
            }
        }

        if needsFallback {
            let dupFD = Darwin.dup(dirFD)
            if dupFD >= 0 {
                if let dir = fdopendir(dupFD) {
                    defer { _ = closedir(dir) }
                    rewinddir(dir)
                    while let ent = readdir(dir) {
                        var nameTuple = ent.pointee.d_name
                        let namLen = Int(ent.pointee.d_namlen)
                        let info = withUnsafePointer(to: &nameTuple) { ptr in
                            ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { namePtr
                                -> (String, Bool, ContainerRootZone, Bool, Bool)? in
                                guard namLen > 0, !isDotOrDotDot(namePtr, len: namLen) else { return nil }
                                let compMetal = parentMetal
                                    || containsASCIICI(namePtr, len: namLen, needle: "com.apple.metal")
                                    || (depth >= 1 && startsWithASCIICI(namePtr, len: namLen, prefix: "shader"))
                                let isFileMetal = compMetal
                                    || endsWithASCIICI(namePtr, len: namLen, suffix: ".metallib")
                                let classified = classifyContainerSubdir(
                                    namePtr: namePtr,
                                    nameLen: namLen,
                                    depth: depth,
                                    rootZone: rootZone,
                                    parentCaches: parentCaches
                                )
                                return (
                                    String(cString: namePtr),
                                    compMetal,
                                    classified.nextZone,
                                    classified.nextCaches,
                                    isFileMetal
                                )
                            }
                        }
                        guard let info else { continue }
                        var childSt = stat()
                        guard Darwin.fstatat(dirFD, info.0, &childSt, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
                        let mode = childSt.st_mode & S_IFMT
                        if mode == S_IFREG {
                            let alloc = Int64(childSt.st_blocks) * 512
                            let bytes = UInt64(max(0, alloc > 0 ? alloc : Int64(childSt.st_size)))
                            if info.4 {
                                metalBytes += bytes
                            }
                            if parentCaches || info.4 {
                                cachesBytes += bytes
                            } else {
                                dataBytes += bytes
                            }
                        } else if mode == S_IFDIR {
                            subdirs.append((info.0, info.2, info.3, info.1))
                        }
                    }
                } else {
                    _ = Darwin.close(dupFD)
                }
            }
        }

        for sub in subdirs {
            let childFD = Darwin.openat(dirFD, sub.name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard childFD >= 0 else { continue }
            scanContainerDir(
                dirFD: childFD,
                depth: depth + 1,
                rootZone: sub.zone,
                parentCaches: sub.inCaches,
                parentMetal: sub.inMetal,
                bulkBuf: bulkBuf,
                bulkBufSize: bulkBufSize,
                dataBytes: &dataBytes,
                cachesBytes: &cachesBytes,
                metalBytes: &metalBytes
            )
            _ = Darwin.close(childFD)
        }
    }

    private static func scanSimpleDir(
        dirFD: Int32,
        bulkBuf: UnsafeMutableRawPointer,
        bulkBufSize: Int,
        totalBytes: inout UInt64
    ) {
        var alist = makeBulkAttrList()
        var subdirs: [String] = []
        var needsFallback = false

        while true {
            let count = getattrlistbulk(dirFD, &alist, bulkBuf, bulkBufSize, 0)
            if count < 0 {
                if errno == EINTR {
                    continue
                }
                needsFallback = true
                break
            }
            if count == 0 {
                break
            }
            var offset = 0
            for _ in 0..<count {
                let entryPtr = bulkBuf.advanced(by: offset)
                let entryLen = Int(entryPtr.loadUnaligned(as: UInt32.self))
                guard entryLen > 0, offset + entryLen <= bulkBufSize else { break }

                let parsed = parseBulkEntry(entryPtr: entryPtr, entryLen: entryLen)
                offset += entryLen
                guard let namePtr = parsed.namePtr,
                      parsed.nameLen > 0,
                      !isDotOrDotDot(namePtr, len: parsed.nameLen) else {
                    continue
                }
                if parsed.objType == UInt32(VREG.rawValue) {
                    totalBytes += parsed.allocatedBytes
                } else if parsed.objType == UInt32(VDIR.rawValue) {
                    subdirs.append(String(cString: namePtr))
                }
            }
        }

        if needsFallback {
            let dupFD = Darwin.dup(dirFD)
            if dupFD >= 0 {
                if let dir = fdopendir(dupFD) {
                    defer { _ = closedir(dir) }
                    rewinddir(dir)
                    while let ent = readdir(dir) {
                        var nameTuple = ent.pointee.d_name
                        let namLen = Int(ent.pointee.d_namlen)
                        let childName = withUnsafePointer(to: &nameTuple) { ptr -> String? in
                            ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { namePtr in
                                guard namLen > 0, !isDotOrDotDot(namePtr, len: namLen) else { return nil }
                                return String(cString: namePtr)
                            }
                        }
                        guard let childName else { continue }
                        var childSt = stat()
                        guard Darwin.fstatat(dirFD, childName, &childSt, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
                        let mode = childSt.st_mode & S_IFMT
                        if mode == S_IFREG {
                            let alloc = Int64(childSt.st_blocks) * 512
                            totalBytes += UInt64(max(0, alloc > 0 ? alloc : Int64(childSt.st_size)))
                        } else if mode == S_IFDIR {
                            subdirs.append(childName)
                        }
                    }
                } else {
                    _ = Darwin.close(dupFD)
                }
            }
        }

        for name in subdirs {
            let childFD = Darwin.openat(dirFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard childFD >= 0 else { continue }
            scanSimpleDir(dirFD: childFD, bulkBuf: bulkBuf, bulkBufSize: bulkBufSize, totalBytes: &totalBytes)
            _ = Darwin.close(childFD)
        }
    }

    private static func makeBulkAttrList() -> attrlist {
        var alist = attrlist()
        alist.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        alist.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
            | attrgroup_t(ATTR_CMN_NAME)
            | attrgroup_t(ATTR_CMN_OBJTYPE)
        alist.fileattr = attrgroup_t(ATTR_FILE_ALLOCSIZE) | attrgroup_t(ATTR_FILE_DATALENGTH)
        return alist
    }

    private static func parseBulkEntry(
        entryPtr: UnsafeMutableRawPointer,
        entryLen: Int
    ) -> (namePtr: UnsafePointer<CChar>?, nameLen: Int, objType: UInt32, allocatedBytes: UInt64) {
        var cursor = MemoryLayout<UInt32>.size
        guard cursor + MemoryLayout<attribute_set_t>.size <= entryLen else {
            return (nil, 0, 0, 0)
        }
        let returned = entryPtr.advanced(by: cursor).loadUnaligned(as: attribute_set_t.self)
        cursor += MemoryLayout<attribute_set_t>.size

        var namePtr: UnsafePointer<CChar>?
        var nameLen = 0
        if (returned.commonattr & attrgroup_t(ATTR_CMN_NAME)) != 0,
           cursor + MemoryLayout<attrreference_t>.size <= entryLen {
            let fieldStart = entryPtr.advanced(by: cursor)
            let ref = fieldStart.loadUnaligned(as: attrreference_t.self)
            let dataOff = Int(ref.attr_dataoffset)
            let absOff = cursor + dataOff
            if dataOff >= 0 && absOff < entryLen {
                let rawPtr = fieldStart.advanced(by: dataOff).assumingMemoryBound(to: CChar.self)
                let maxLen = entryLen - absOff
                namePtr = UnsafePointer(rawPtr)
                nameLen = strnlen(rawPtr, maxLen)
            }
            cursor += MemoryLayout<attrreference_t>.size
        }

        var objType: UInt32 = 0
        if (returned.commonattr & attrgroup_t(ATTR_CMN_OBJTYPE)) != 0,
           cursor + MemoryLayout<UInt32>.size <= entryLen {
            objType = entryPtr.advanced(by: cursor).loadUnaligned(as: UInt32.self)
            cursor += MemoryLayout<UInt32>.size
        }

        var allocSize: Int64 = -1
        if (returned.fileattr & attrgroup_t(ATTR_FILE_ALLOCSIZE)) != 0,
           cursor + MemoryLayout<Int64>.size <= entryLen {
            allocSize = entryPtr.advanced(by: cursor).loadUnaligned(as: Int64.self)
            cursor += MemoryLayout<Int64>.size
        }

        var dataLen: Int64 = -1
        if (returned.fileattr & attrgroup_t(ATTR_FILE_DATALENGTH)) != 0,
           cursor + MemoryLayout<Int64>.size <= entryLen {
            dataLen = entryPtr.advanced(by: cursor).loadUnaligned(as: Int64.self)
        }

        let resolvedBytes: UInt64
        if allocSize >= 0 {
            resolvedBytes = UInt64(allocSize)
        } else if dataLen >= 0 {
            resolvedBytes = UInt64(dataLen)
        } else {
            resolvedBytes = 0
        }
        return (namePtr, nameLen, objType, resolvedBytes)
    }

    private static func isDotOrDotDot(_ ptr: UnsafePointer<CChar>, len: Int) -> Bool {
        if len == 1 && ptr[0] == 0x2E { return true }
        if len == 2 && ptr[0] == 0x2E && ptr[1] == 0x2E { return true }
        return false
    }

    private static func asciiLowerByte(_ c: CChar) -> UInt8 {
        let u = UInt8(bitPattern: c)
        return (u >= 65 && u <= 90) ? (u + 32) : u
    }

    private static func equalsASCIICI(_ ptr: UnsafePointer<CChar>, len: Int, literal: StaticString) -> Bool {
        let litLen = literal.utf8CodeUnitCount
        guard len == litLen else { return false }
        return literal.withUTF8Buffer { litBuf in
            for i in 0..<litLen where asciiLowerByte(ptr[i]) != litBuf[i] {
                return false
            }
            return true
        }
    }

    private static func startsWithASCIICI(_ ptr: UnsafePointer<CChar>, len: Int, prefix: StaticString) -> Bool {
        let pLen = prefix.utf8CodeUnitCount
        guard len >= pLen else { return false }
        return prefix.withUTF8Buffer { pBuf in
            for i in 0..<pLen where asciiLowerByte(ptr[i]) != pBuf[i] {
                return false
            }
            return true
        }
    }

    private static func endsWithASCIICI(_ ptr: UnsafePointer<CChar>, len: Int, suffix: StaticString) -> Bool {
        let sLen = suffix.utf8CodeUnitCount
        guard len >= sLen else { return false }
        let start = len - sLen
        return suffix.withUTF8Buffer { sBuf in
            for i in 0..<sLen where asciiLowerByte(ptr[start + i]) != sBuf[i] {
                return false
            }
            return true
        }
    }

    private static func containsASCIICI(_ ptr: UnsafePointer<CChar>, len: Int, needle: StaticString) -> Bool {
        let nLen = needle.utf8CodeUnitCount
        guard nLen > 0, len >= nLen else { return false }
        return needle.withUTF8Buffer { nBuf in
            let limit = len - nLen
            for start in 0...limit {
                var matched = true
                for j in 0..<nLen where asciiLowerByte(ptr[start + j]) != nBuf[j] {
                    matched = false
                    break
                }
                if matched { return true }
            }
            return false
        }
    }
}
