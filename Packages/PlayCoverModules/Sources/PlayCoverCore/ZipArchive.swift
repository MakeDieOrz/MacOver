import Compression
import Darwin
import Foundation
import zlib

public enum ZipArchiveError: Error, LocalizedError, Sendable {
    case invalidArchive(String)
    case entryTooLarge(String)
    case unsafePath(String)
    case prohibitedEntryType(String)
    case unsupportedMethod(UInt16)
    case corruptStream(String)
    case ioError(Int32)

    public var errorDescription: String? {
        switch self {
        case .invalidArchive(let detail),
             .entryTooLarge(let detail),
             .unsafePath(let detail),
             .prohibitedEntryType(let detail),
             .corruptStream(let detail):
            return detail
        case .unsupportedMethod(let method):
            return "Unsupported ZIP compression method \(method)."
        case .ioError(let err):
            return "ZIP I/O failed (errno=\(err))."
        }
    }
}

public struct ZipReadOptions: Sendable {
    public var maxEntryCount: Int
    public var maxCentralDirectoryBytes: UInt64
    public var maxTotalUncompressedBytes: UInt64
    public var rejectSymlinkEntries: Bool
    public var rejectEncryptedEntries: Bool
    public var allowISOLatin1Names: Bool
    public var validatePaths: Bool

    public init(
        maxEntryCount: Int = 200_000,
        maxCentralDirectoryBytes: UInt64 = 128 * 1024 * 1024,
        maxTotalUncompressedBytes: UInt64 = UInt64.max,
        rejectSymlinkEntries: Bool = false,
        rejectEncryptedEntries: Bool = false,
        allowISOLatin1Names: Bool = true,
        validatePaths: Bool = false
    ) {
        self.maxEntryCount = maxEntryCount
        self.maxCentralDirectoryBytes = maxCentralDirectoryBytes
        self.maxTotalUncompressedBytes = maxTotalUncompressedBytes
        self.rejectSymlinkEntries = rejectSymlinkEntries
        self.rejectEncryptedEntries = rejectEncryptedEntries
        self.allowISOLatin1Names = allowISOLatin1Names
        self.validatePaths = validatePaths
    }
}

public struct ZipEntry: Sendable {
    public let index: Int
    public let path: String
    public let pathData: Data
    public let versionMadeBy: UInt16
    public let versionNeeded: UInt16
    public let generalPurposeFlag: UInt16
    public let compressionMethod: UInt16
    public let modTime: UInt16
    public let modDate: UInt16
    public let crc32: UInt32
    public let compressedSize: UInt64
    public let uncompressedSize: UInt64
    public let externalAttributes: UInt32
    public let localHeaderOffset: UInt64

    public var posixMode: UInt16 { UInt16((externalAttributes >> 16) & 0xFFFF) }
    public var isEncrypted: Bool { (generalPurposeFlag & 0x0001) != 0 }

    public var isSymlink: Bool {
        (posixMode & 0o170000) == 0o120000
    }

    public var hasUnixAttributes: Bool {
        let hostOS = versionMadeBy >> 8
        return hostOS == 3 || hostOS == 19
    }

    public var isSpecialUnixFile: Bool {
        guard hasUnixAttributes else { return false }
        let ft = posixMode & 0o170000
        return ft == 0o120000 || ft == 0o010000 || ft == 0o020000 || ft == 0o060000 || ft == 0o140000
    }

    public init(
        index: Int = 0,
        path: String,
        pathData: Data? = nil,
        versionMadeBy: UInt16 = 0,
        versionNeeded: UInt16 = 20,
        generalPurposeFlag: UInt16 = 0,
        compressionMethod: UInt16,
        modTime: UInt16 = 0,
        modDate: UInt16 = 0,
        crc32: UInt32 = 0,
        compressedSize: UInt64,
        uncompressedSize: UInt64,
        externalAttributes: UInt32 = 0,
        localHeaderOffset: UInt64
    ) {
        self.index = index
        self.path = path
        self.pathData = pathData ?? Data(path.utf8)
        self.versionMadeBy = versionMadeBy
        self.versionNeeded = versionNeeded
        self.generalPurposeFlag = generalPurposeFlag
        self.compressionMethod = compressionMethod
        self.modTime = modTime
        self.modDate = modDate
        self.crc32 = crc32
        self.compressedSize = compressedSize
        self.uncompressedSize = uncompressedSize
        self.externalAttributes = externalAttributes
        self.localHeaderOffset = localHeaderOffset
    }
}

public enum ZipPathSafety {
    public static func sanitizedRelativeComponents(
        for rawName: String
    ) throws -> (components: [String], isDirectory: Bool) {
        if rawName.isEmpty || rawName.hasPrefix("/") || rawName.hasPrefix("\\")
            || rawName.contains("\\") || rawName.contains("\0") {
            throw ZipArchiveError.unsafePath("Unsafe ZIP entry path '\(rawName)'.")
        }
        let isDir = rawName.hasSuffix("/")
        let trimmed = isDir ? String(rawName.dropLast()) : rawName
        if trimmed.isEmpty {
            return ([], isDir)
        }
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        var components: [String] = []
        components.reserveCapacity(parts.count)
        for part in parts {
            if part.isEmpty || part == "." || part == ".." {
                throw ZipArchiveError.unsafePath("ZIP entry path traversal rejected: '\(rawName)'.")
            }
            components.append(String(part))
        }
        return (components, isDir)
    }
}

public enum ZipBinaryIO {
    public static func u16(_ ptr: UnsafePointer<UInt8>, at offset: Int) -> UInt16 {
        UInt16(ptr[offset]) | (UInt16(ptr[offset + 1]) << 8)
    }

    public static func u32(_ ptr: UnsafePointer<UInt8>, at offset: Int) -> UInt32 {
        UInt32(ptr[offset])
            | (UInt32(ptr[offset + 1]) << 8)
            | (UInt32(ptr[offset + 2]) << 16)
            | (UInt32(ptr[offset + 3]) << 24)
    }

    public static func u64(_ ptr: UnsafePointer<UInt8>, at offset: Int) -> UInt64 {
        UInt64(u32(ptr, at: offset)) | (UInt64(u32(ptr, at: offset + 4)) << 32)
    }

    public static func u16(_ data: Data, at offset: Int) -> UInt16 {
        let i = data.startIndex + offset
        return UInt16(data[i]) | (UInt16(data[i + 1]) << 8)
    }

    public static func u32(_ data: Data, at offset: Int) -> UInt32 {
        let i = data.startIndex + offset
        return UInt32(data[i])
            | (UInt32(data[i + 1]) << 8)
            | (UInt32(data[i + 2]) << 16)
            | (UInt32(data[i + 3]) << 24)
    }

    public static func u64(_ data: Data, at offset: Int) -> UInt64 {
        UInt64(u32(data, at: offset)) | (UInt64(u32(data, at: offset + 4)) << 32)
    }

    public static func appendLE(_ value: UInt16, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    public static func appendLE(_ value: UInt32, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    public static func appendLE(_ value: UInt64, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    public static func crc32(_ data: Data) -> UInt32 {
        data.withUnsafeBytes { raw -> UInt32 in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return crc32Update(0, ptr: base, count: raw.count)
        }
    }

    public static func crc32Update(_ current: UInt32, ptr: UnsafePointer<UInt8>, count: Int) -> UInt32 {
        var seed = uLong(current)
        var offset = 0
        while offset < count {
            let step = min(count - offset, 0x7FFF_FFFF)
            seed = zlib.crc32(seed, ptr.advanced(by: offset), uInt(step))
            offset += step
        }
        return UInt32(truncatingIfNeeded: seed)
    }

    public static func deflateRaw(
        _ data: Data,
        scratch: UnsafeMutableRawPointer? = nil,
        requireSmaller: Bool = true
    ) -> Data? {
        guard !data.isEmpty else { return nil }
        let capacity = requireSmaller ? data.count : (data.count + (data.count / 16_383 + 1) * 5 + 64)
        var out = Data(count: capacity)
        let encoded = out.withUnsafeMutableBytes { dstRaw -> Int in
            data.withUnsafeBytes { srcRaw -> Int in
                guard let dstBase = dstRaw.bindMemory(to: UInt8.self).baseAddress,
                      let srcBase = srcRaw.bindMemory(to: UInt8.self).baseAddress else {
                    return 0
                }
                return compression_encode_buffer(dstBase, capacity, srcBase, data.count, scratch, COMPRESSION_ZLIB)
            }
        }
        guard encoded > 0 else { return nil }
        if requireSmaller && encoded >= data.count { return nil }
        out.count = encoded
        return out
    }
}

public final class ZipArchiveReader: @unchecked Sendable {
    public let fileDescriptor: Int32
    public let fileSize: UInt64
    public let mappedBase: UnsafePointer<UInt8>?
    private let mappedPtr: UnsafeMutableRawPointer?

    public init(url: URL, followSymlinks: Bool = true, enableMmap: Bool = false) throws {
        let flags = O_RDONLY | O_CLOEXEC | (followSymlinks ? 0 : O_NOFOLLOW)
        let fd = Darwin.open(url.path, flags)
        guard fd >= 0 else {
            throw ZipArchiveError.ioError(errno)
        }
        var st = Darwin.stat()
        guard Darwin.fstat(fd, &st) == 0 else {
            let err = errno
            _ = Darwin.close(fd)
            throw ZipArchiveError.ioError(err)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG, st.st_size >= 0 else {
            _ = Darwin.close(fd)
            throw ZipArchiveError.ioError((st.st_mode & S_IFMT) == S_IFDIR ? EISDIR : EFTYPE)
        }
        self.fileDescriptor = fd
        self.fileSize = UInt64(st.st_size)

        if enableMmap, fileSize > 0, fileSize <= UInt64(Int.max) {
            let raw = Darwin.mmap(nil, Int(fileSize), PROT_READ, MAP_PRIVATE, fd, 0)
            if raw != MAP_FAILED, let validRaw = raw {
                let advice = fileSize <= (256 * 1024 * 1024) ? MADV_WILLNEED : MADV_SEQUENTIAL
                _ = Darwin.madvise(validRaw, Int(fileSize), advice)
                self.mappedPtr = validRaw
                self.mappedBase = UnsafePointer(validRaw.assumingMemoryBound(to: UInt8.self))
            } else {
                self.mappedPtr = nil
                self.mappedBase = nil
            }
        } else {
            self.mappedPtr = nil
            self.mappedBase = nil
        }
    }

    deinit {
        if let mappedPtr {
            _ = Darwin.munmap(mappedPtr, Int(fileSize))
        }
        if fileDescriptor >= 0 {
            _ = Darwin.close(fileDescriptor)
        }
    }

    public func readExact(offset: UInt64, count: Int) throws -> Data {
        guard count >= 0 else { throw ZipArchiveError.invalidArchive("Negative read count.") }
        if count == 0 { return Data() }
        guard let end = offset.addingReportingOverflow(UInt64(count)) as (partialValue: UInt64, overflow: Bool)?,
              !end.overflow, end.partialValue <= fileSize else {
            throw ZipArchiveError.invalidArchive("ZIP read out of bounds.")
        }
        if let mappedBase {
            return Data(bytes: mappedBase.advanced(by: Int(offset)), count: count)
        }
        var data = Data(count: count)
        let ok = data.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            return POSIXFileIO.preadExact(fd: fileDescriptor, buffer: base, count: count, offset: off_t(offset))
        }
        guard ok else { throw ZipArchiveError.invalidArchive("Unexpected EOF reading ZIP archive.") }
        return data
    }

    public func readPartial(into buf: UnsafeMutablePointer<UInt8>, maxCount: Int, offset: UInt64) throws -> Int {
        let (endU64, addOverflow) = offset.addingReportingOverflow(UInt64(maxCount))
        guard maxCount >= 0,
              !addOverflow,
              let baseOff = Int64(exactly: offset),
              let endOff = Int64(exactly: endU64),
              endOff >= baseOff else {
            throw ZipArchiveError.invalidArchive("ZIP read offset overflow.")
        }
        if let mappedBase {
            let avail = offset < fileSize ? Int(min(UInt64(maxCount), fileSize - offset)) : 0
            if avail > 0 {
                buf.initialize(from: mappedBase.advanced(by: Int(offset)), count: avail)
            }
            return avail
        }
        var total = 0
        while total < maxCount {
            let n = Darwin.pread(
                fileDescriptor, buf.advanced(by: total), maxCount - total, off_t(baseOff + Int64(total))
            )
            if n < 0 {
                if errno == EINTR { continue }
                throw ZipArchiveError.ioError(errno)
            }
            if n == 0 { break }
            total += n
        }
        return total
    }

    public func readCentralDirectory(options: ZipReadOptions = ZipReadOptions()) throws -> [ZipEntry] {
        guard fileSize >= 22 else {
            throw ZipArchiveError.invalidArchive("Archive too small to be a valid ZIP/IPA.")
        }
        let tailLen = Int(min(fileSize, 65_557))
        let tailStart = fileSize - UInt64(tailLen)
        let tail = try readExact(offset: tailStart, count: tailLen)

        var eocdRel: Int?
        for offset in stride(from: tail.count - 22, through: 0, by: -1)
        where ZipBinaryIO.u32(tail, at: offset) == 0x0605_4B50 {
            let commentLen = Int(ZipBinaryIO.u16(tail, at: offset + 20))
            if offset + 22 + commentLen == tail.count {
                eocdRel = offset
                break
            }
        }
        guard let eocdIdx = eocdRel else {
            throw ZipArchiveError.invalidArchive("Missing ZIP End of Central Directory record.")
        }

        let eocdAbs = tailStart + UInt64(eocdIdx)
        var totalEntries = UInt64(ZipBinaryIO.u16(tail, at: eocdIdx + 10))
        var cdSize = UInt64(ZipBinaryIO.u32(tail, at: eocdIdx + 12))
        var cdOffset = UInt64(ZipBinaryIO.u32(tail, at: eocdIdx + 16))

        if totalEntries == 0xFFFF || cdSize == 0xFFFF_FFFF || cdOffset == 0xFFFF_FFFF {
            guard eocdAbs >= 20 else {
                throw ZipArchiveError.invalidArchive("Invalid ZIP64 EOCD locator offset.")
            }
            let loc = try readExact(offset: eocdAbs - 20, count: 20)
            guard ZipBinaryIO.u32(loc, at: 0) == 0x0706_4B50 else {
                throw ZipArchiveError.invalidArchive("Missing ZIP64 End of Central Directory locator.")
            }
            let z64Offset = ZipBinaryIO.u64(loc, at: 8)
            let z64 = try readExact(offset: z64Offset, count: 56)
            guard ZipBinaryIO.u32(z64, at: 0) == 0x0606_4B50 else {
                throw ZipArchiveError.invalidArchive("Invalid ZIP64 EOCD signature.")
            }
            totalEntries = ZipBinaryIO.u64(z64, at: 32)
            cdSize = ZipBinaryIO.u64(z64, at: 40)
            cdOffset = ZipBinaryIO.u64(z64, at: 48)
        }

        guard totalEntries <= UInt64(options.maxEntryCount) else {
            throw ZipArchiveError.entryTooLarge("ZIP entry count (\(totalEntries)) exceeds safety limit.")
        }
        let (cdEnd, cdOv) = cdOffset.addingReportingOverflow(cdSize)
        guard cdSize <= options.maxCentralDirectoryBytes, !cdOv, cdEnd <= fileSize else {
            throw ZipArchiveError.invalidArchive("ZIP central directory size/offset out of bounds.")
        }

        if let mappedBase {
            return try parseCentralDirectory(
                ptr: mappedBase.advanced(by: Int(cdOffset)),
                count: Int(cdSize),
                expectedCount: Int(totalEntries),
                options: options
            )
        }
        let cdData = try readExact(offset: cdOffset, count: Int(cdSize))
        return try cdData.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return [] }
            return try parseCentralDirectory(
                ptr: base,
                count: cdData.count,
                expectedCount: Int(totalEntries),
                options: options
            )
        }
    }

    private func parseCentralDirectory(
        ptr: UnsafePointer<UInt8>,
        count: Int,
        expectedCount: Int,
        options: ZipReadOptions
    ) throws -> [ZipEntry] {
        var entries: [ZipEntry] = []
        entries.reserveCapacity(min(expectedCount, 4096))
        var cursor = 0
        var totalDeclaredBytes: UInt64 = 0

        while cursor < count {
            guard cursor + 46 <= count else {
                throw ZipArchiveError.invalidArchive("Truncated central directory entry.")
            }
            guard entries.count < options.maxEntryCount,
                  ZipBinaryIO.u32(ptr, at: cursor) == 0x0201_4B50 else {
                throw ZipArchiveError.invalidArchive("Invalid central directory entry signature.")
            }
            let versionMadeBy = ZipBinaryIO.u16(ptr, at: cursor + 4)
            let versionNeeded = ZipBinaryIO.u16(ptr, at: cursor + 6)
            let gpFlag = ZipBinaryIO.u16(ptr, at: cursor + 8)
            let method = ZipBinaryIO.u16(ptr, at: cursor + 10)
            let modTime = ZipBinaryIO.u16(ptr, at: cursor + 12)
            let modDate = ZipBinaryIO.u16(ptr, at: cursor + 14)
            let crc32 = ZipBinaryIO.u32(ptr, at: cursor + 16)
            var compSize = UInt64(ZipBinaryIO.u32(ptr, at: cursor + 20))
            var uncompSize = UInt64(ZipBinaryIO.u32(ptr, at: cursor + 24))
            let nameLen = Int(ZipBinaryIO.u16(ptr, at: cursor + 28))
            let extraLen = Int(ZipBinaryIO.u16(ptr, at: cursor + 30))
            let commentLen = Int(ZipBinaryIO.u16(ptr, at: cursor + 32))
            let extAttrs = ZipBinaryIO.u32(ptr, at: cursor + 38)
            var localOffset = UInt64(ZipBinaryIO.u32(ptr, at: cursor + 42))

            let nameStart = cursor + 46
            let extraStart = nameStart + nameLen
            let entryEnd = extraStart + extraLen + commentLen
            guard entryEnd <= count else {
                throw ZipArchiveError.invalidArchive("Truncated central directory entry.")
            }

            if options.rejectSymlinkEntries && ((extAttrs >> 16) & 0o170000) == 0o120000 {
                throw ZipArchiveError.prohibitedEntryType("Archive contains prohibited symlink entry.")
            }
            if options.rejectEncryptedEntries && (gpFlag & 0x0001) != 0 {
                throw ZipArchiveError.invalidArchive("Encrypted ZIP entry rejected.")
            }

            let nameBuf = UnsafeBufferPointer(start: ptr.advanced(by: nameStart), count: nameLen)
            let path = String(bytes: nameBuf, encoding: .utf8)
                ?? (options.allowISOLatin1Names ? String(bytes: nameBuf, encoding: .isoLatin1) : nil)
            guard let path, !path.isEmpty else {
                throw ZipArchiveError.invalidArchive("ZIP archive contains invalid entry name.")
            }
            if options.validatePaths {
                _ = try ZipPathSafety.sanitizedRelativeComponents(for: path)
            }

            if compSize == 0xFFFF_FFFF || uncompSize == 0xFFFF_FFFF || localOffset == 0xFFFF_FFFF {
                try Self.applyZIP64Extra(
                    ptr: ptr.advanced(by: extraStart),
                    length: extraLen,
                    uncompSize: &uncompSize,
                    compSize: &compSize,
                    localOffset: &localOffset
                )
            }

            let (nextTotal, totalOv) = totalDeclaredBytes.addingReportingOverflow(uncompSize)
            if totalOv || nextTotal > options.maxTotalUncompressedBytes {
                throw ZipArchiveError.entryTooLarge("ZIP declared uncompressed size exceeds safety cap.")
            }
            totalDeclaredBytes = nextTotal

            entries.append(ZipEntry(
                index: entries.count,
                path: path,
                pathData: Data(bytes: ptr.advanced(by: nameStart), count: nameLen),
                versionMadeBy: versionMadeBy,
                versionNeeded: versionNeeded,
                generalPurposeFlag: gpFlag,
                compressionMethod: method,
                modTime: modTime,
                modDate: modDate,
                crc32: crc32,
                compressedSize: compSize,
                uncompressedSize: uncompSize,
                externalAttributes: extAttrs,
                localHeaderOffset: localOffset
            ))
            cursor = entryEnd
        }
        return entries
    }

    private static func applyZIP64Extra(
        ptr: UnsafePointer<UInt8>,
        length: Int,
        uncompSize: inout UInt64,
        compSize: inout UInt64,
        localOffset: inout UInt64
    ) throws {
        var pos = 0
        var foundZip64 = false
        while pos + 4 <= length {
            let headerID = ZipBinaryIO.u16(ptr, at: pos)
            let fieldLen = Int(ZipBinaryIO.u16(ptr, at: pos + 2))
            let fieldStart = pos + 4
            let fieldEnd = fieldStart + fieldLen
            guard fieldEnd <= length else {
                throw ZipArchiveError.invalidArchive("Truncated ZIP64 extra field.")
            }
            if headerID == 0x0001 {
                foundZip64 = true
                var zCursor = fieldStart
                func nextU64() throws -> UInt64 {
                    guard zCursor + 8 <= fieldEnd else {
                        throw ZipArchiveError.invalidArchive("Truncated ZIP64 extra field.")
                    }
                    let val = ZipBinaryIO.u64(ptr, at: zCursor)
                    zCursor += 8
                    return val
                }
                if uncompSize == 0xFFFF_FFFF { uncompSize = try nextU64() }
                if compSize == 0xFFFF_FFFF { compSize = try nextU64() }
                if localOffset == 0xFFFF_FFFF { localOffset = try nextU64() }
                return
            }
            pos = fieldEnd
        }
        if !foundZip64 {
            throw ZipArchiveError.invalidArchive("Missing ZIP64 extra field.")
        }
    }

    public func resolveDataOffset(for entry: ZipEntry) throws -> UInt64 {
        let lfh = try readExact(offset: entry.localHeaderOffset, count: 30)
        guard ZipBinaryIO.u32(lfh, at: 0) == 0x0403_4B50 else {
            throw ZipArchiveError.invalidArchive("Invalid local file header for '\(entry.path)'.")
        }
        let nameLen = UInt64(ZipBinaryIO.u16(lfh, at: 26))
        let extraLen = UInt64(ZipBinaryIO.u16(lfh, at: 28))
        let (off1, o1) = entry.localHeaderOffset.addingReportingOverflow(30)
        let (off2, o2) = off1.addingReportingOverflow(nameLen)
        let (dataOffset, o3) = off2.addingReportingOverflow(extraLen)
        let (dataEnd, o4) = dataOffset.addingReportingOverflow(entry.compressedSize)
        guard !o1, !o2, !o3, !o4, dataEnd <= fileSize else {
            throw ZipArchiveError.invalidArchive("Compressed payload out of bounds for '\(entry.path)'.")
        }
        return dataOffset
    }

    public func extractData(for entry: ZipEntry, maxBytes: Int, verifyCRC32: Bool = false) throws -> Data {
        guard maxBytes >= 0, entry.uncompressedSize <= UInt64(maxBytes) else {
            throw ZipArchiveError.entryTooLarge("Entry '\(entry.path)' exceeds maximum size (\(maxBytes) bytes).")
        }
        var output = Data()
        output.reserveCapacity(min(Int(entry.uncompressedSize), 1_048_576))
        try streamExtract(entry: entry, maxOutputBytes: UInt64(maxBytes), verifyCRC32: verifyCRC32) { ptr, count in
            output.append(ptr, count: count)
            return true
        }
        return output
    }

    public func extractPrefix(for entry: ZipEntry, maxBytes: Int, maxCompressedProbe: Int = 16_384) -> Data? {
        guard maxBytes > 0, let dataOffset = try? resolveDataOffset(for: entry) else { return nil }
        if entry.compressionMethod == 0 {
            let count = Int(min(UInt64(maxBytes), entry.compressedSize))
            return try? readExact(offset: dataOffset, count: count)
        }
        guard entry.compressionMethod == 8 else { return nil }
        let readCount = Int(min(entry.compressedSize, UInt64(maxCompressedProbe)))
        guard let compressed = try? readExact(offset: dataOffset, count: readCount), !compressed.isEmpty else {
            return nil
        }
        let dummy = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        defer { dummy.deallocate() }
        var stream = compression_stream(dst_ptr: dummy, dst_size: 0, src_ptr: dummy, src_size: 0, state: nil)
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB)
            == COMPRESSION_STATUS_OK else {
            return nil
        }
        defer { compression_stream_destroy(&stream) }
        var out = Data(count: maxBytes)
        let produced = compressed.withUnsafeBytes { srcRaw -> Int in
            out.withUnsafeMutableBytes { dstRaw -> Int in
                guard let srcBase = srcRaw.bindMemory(to: UInt8.self).baseAddress,
                      let dstBase = dstRaw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                stream.src_ptr = srcBase
                stream.src_size = compressed.count
                stream.dst_ptr = dstBase
                stream.dst_size = maxBytes
                let flags: Int32 = entry.compressedSize <= UInt64(readCount)
                    ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
                let status = compression_stream_process(&stream, flags)
                if status == COMPRESSION_STATUS_ERROR { return 0 }
                return maxBytes - stream.dst_size
            }
        }
        guard produced > 0 else { return nil }
        out.count = produced
        return out
    }

    public func streamExtract(
        entry: ZipEntry,
        maxOutputBytes: UInt64 = UInt64.max,
        verifyCRC32: Bool = false,
        onChunk: (UnsafePointer<UInt8>, Int) throws -> Bool
    ) throws {
        let dataOffset = try resolveDataOffset(for: entry)
        var crcRunning: UInt32 = 0
        var totalWritten: UInt64 = 0
        var stoppedEarly = false

        func emit(_ ptr: UnsafePointer<UInt8>, _ count: Int) throws -> Bool {
            guard count > 0 else { return true }
            let (nextTotal, ov) = totalWritten.addingReportingOverflow(UInt64(count))
            guard !ov, nextTotal <= maxOutputBytes else {
                throw ZipArchiveError.entryTooLarge("ZIP entry '\(entry.path)' exceeded uncompressed limit.")
            }
            guard nextTotal <= entry.uncompressedSize else {
                throw ZipArchiveError.corruptStream("Uncompressed size exceeded for '\(entry.path)'.")
            }
            totalWritten = nextTotal
            if verifyCRC32 {
                crcRunning = ZipBinaryIO.crc32Update(crcRunning, ptr: ptr, count: count)
            }
            let keepGoing = try onChunk(ptr, count)
            if !keepGoing { stoppedEarly = true }
            return keepGoing
        }

        switch entry.compressionMethod {
        case 0:
            guard entry.compressedSize == entry.uncompressedSize else {
                throw ZipArchiveError.invalidArchive("Stored ZIP size mismatch for '\(entry.path)'.")
            }
            if let mappedBase {
                let ptr = mappedBase.advanced(by: Int(dataOffset))
                var off = 0
                let total = Int(entry.compressedSize)
                while off < total {
                    let step = min(total - off, 1_048_576)
                    guard try emit(ptr.advanced(by: off), step) else { break }
                    off += step
                }
            } else {
                let bufCap = 262_144
                let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: bufCap)
                defer { buf.deallocate() }
                var remaining = entry.compressedSize
                var curOffset = dataOffset
                while remaining > 0 {
                    let want = Int(min(remaining, UInt64(bufCap)))
                    let got = try readPartial(into: buf, maxCount: want, offset: curOffset)
                    guard got > 0 else { throw ZipArchiveError.invalidArchive("Unexpected EOF in stored ZIP entry.") }
                    remaining -= UInt64(got)
                    curOffset += UInt64(got)
                    guard try emit(buf, got) else { break }
                }
            }
        case 8:
            stoppedEarly = try streamInflate(
                entry: entry,
                dataOffset: dataOffset,
                emit: emit
            )
        default:
            throw ZipArchiveError.unsupportedMethod(entry.compressionMethod)
        }

        if !stoppedEarly {
            guard totalWritten == entry.uncompressedSize else {
                throw ZipArchiveError.corruptStream("Uncompressed size mismatch for '\(entry.path)'.")
            }
            if verifyCRC32 && crcRunning != entry.crc32 {
                throw ZipArchiveError.corruptStream("CRC32 mismatch for '\(entry.path)'.")
            }
        }
    }

    private func streamInflate(
        entry: ZipEntry,
        dataOffset: UInt64,
        emit: (UnsafePointer<UInt8>, Int) throws -> Bool
    ) throws -> Bool {
        let dummy = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        defer { dummy.deallocate() }
        var stream = compression_stream(dst_ptr: dummy, dst_size: 0, src_ptr: dummy, src_size: 0, state: nil)
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB)
            == COMPRESSION_STATUS_OK else {
            throw ZipArchiveError.corruptStream("Failed to initialize DEFLATE decoder.")
        }
        defer { compression_stream_destroy(&stream) }

        let dstCap = 262_144
        let dstBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: dstCap)
        defer { dstBuf.deallocate() }

        let inCap = mappedBase == nil ? 262_144 : 0
        let inBuf = inCap > 0 ? UnsafeMutablePointer<UInt8>.allocate(capacity: inCap) : nil
        defer { inBuf?.deallocate() }

        if let mappedBase {
            stream.src_ptr = mappedBase.advanced(by: Int(dataOffset))
            stream.src_size = Int(entry.compressedSize)
            let step = try runInflateLoop(
                stream: &stream, flags: Int32(COMPRESSION_STREAM_FINALIZE.rawValue),
                dstBuf: dstBuf, dstCap: dstCap, emit: emit
            )
            if step.stoppedEarly { return true }
            guard step.ended else {
                throw ZipArchiveError.corruptStream("Truncated DEFLATE stream for '\(entry.path)'.")
            }
            return false
        }

        var remaining = entry.compressedSize
        var curOffset = dataOffset
        while true {
            let want = Int(min(remaining, UInt64(inCap)))
            var readCount = 0
            if want > 0, let inBuf {
                readCount = try readPartial(into: inBuf, maxCount: want, offset: curOffset)
                guard readCount > 0 else {
                    throw ZipArchiveError.corruptStream("Unexpected EOF reading deflated ZIP entry.")
                }
                remaining -= UInt64(readCount)
                curOffset += UInt64(readCount)
                stream.src_ptr = UnsafePointer(inBuf)
            } else {
                stream.src_ptr = UnsafePointer(dummy)
            }
            stream.src_size = readCount
            let flags = remaining == 0 ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
            let step = try runInflateLoop(stream: &stream, flags: flags, dstBuf: dstBuf, dstCap: dstCap, emit: emit)
            if step.stoppedEarly { return true }
            if step.ended { break }
            if remaining == 0 && readCount == 0 {
                throw ZipArchiveError.corruptStream("Truncated DEFLATE stream for '\(entry.path)'.")
            }
        }
        return false
    }

    private func runInflateLoop(
        stream: inout compression_stream,
        flags: Int32,
        dstBuf: UnsafeMutablePointer<UInt8>,
        dstCap: Int,
        emit: (UnsafePointer<UInt8>, Int) throws -> Bool
    ) throws -> (ended: Bool, stoppedEarly: Bool) {
        let isFinalizing = (flags & Int32(COMPRESSION_STREAM_FINALIZE.rawValue)) != 0
        while true {
            let beforeSrc = stream.src_size
            stream.dst_ptr = dstBuf
            stream.dst_size = dstCap
            let status = compression_stream_process(&stream, flags)
            let produced = dstCap - stream.dst_size
            if produced > 0 {
                let keepGoing = try emit(UnsafePointer(dstBuf), produced)
                if !keepGoing { return (false, true) }
            }
            if status == COMPRESSION_STATUS_ERROR {
                throw ZipArchiveError.corruptStream("Corrupt DEFLATE stream in ZIP entry.")
            }
            if status == COMPRESSION_STATUS_END {
                return (true, false)
            }
            if !isFinalizing && stream.src_size == 0 && produced < dstCap {
                return (false, false)
            }
            if produced == 0 && stream.src_size == beforeSrc {
                throw ZipArchiveError.corruptStream("Stalled or truncated DEFLATE stream.")
            }
        }
    }
}

public struct ZipCentralRecord: Sendable {
    public let versionMadeBy: UInt16
    public let versionNeeded: UInt16
    public let generalPurposeFlag: UInt16
    public let compressionMethod: UInt16
    public let modTime: UInt16
    public let modDate: UInt16
    public let crc32: UInt32
    public let compressedSize: UInt64
    public let uncompressedSize: UInt64
    public let localHeaderOffset: UInt64
    public let externalAttributes: UInt32
    public let pathData: Data

    public init(
        versionMadeBy: UInt16 = (3 << 8) | 45,
        versionNeeded: UInt16 = 20,
        generalPurposeFlag: UInt16 = 0x0800,
        compressionMethod: UInt16,
        modTime: UInt16 = 0,
        modDate: UInt16 = 0,
        crc32: UInt32,
        compressedSize: UInt64,
        uncompressedSize: UInt64,
        localHeaderOffset: UInt64,
        externalAttributes: UInt32,
        pathData: Data
    ) {
        self.versionMadeBy = versionMadeBy
        self.versionNeeded = versionNeeded
        self.generalPurposeFlag = generalPurposeFlag
        self.compressionMethod = compressionMethod
        self.modTime = modTime
        self.modDate = modDate
        self.crc32 = crc32
        self.compressedSize = compressedSize
        self.uncompressedSize = uncompressedSize
        self.localHeaderOffset = localHeaderOffset
        self.externalAttributes = externalAttributes
        self.pathData = pathData
    }
}

public final class ZipArchiveWriter {
    public let fd: Int32
    private let buffer: UnsafeMutablePointer<UInt8>
    private let capacity = 4 * 1024 * 1024
    private var bufferedCount = 0
    public private(set) var bytesWritten: UInt64 = 0
    public private(set) var records: [ZipCentralRecord] = []

    public init(fd: Int32) {
        self.fd = fd
        self.buffer = .allocate(capacity: capacity)
    }

    deinit {
        buffer.deallocate()
    }

    public func write(_ ptr: UnsafePointer<UInt8>, count: Int) throws {
        guard count > 0 else { return }
        if count >= capacity {
            try flush()
            try writeRawFD(ptr, count: count)
            bytesWritten += UInt64(count)
            return
        }
        if bufferedCount + count > capacity {
            try flush()
        }
        buffer.advanced(by: bufferedCount).initialize(from: ptr, count: count)
        bufferedCount += count
        bytesWritten += UInt64(count)
    }

    public func write(_ data: Data) throws {
        guard !data.isEmpty else { return }
        try data.withUnsafeBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            try write(ptr, count: raw.count)
        }
    }

    public func flush() throws {
        guard bufferedCount > 0 else { return }
        try writeRawFD(UnsafePointer(buffer), count: bufferedCount)
        bufferedCount = 0
    }

    private func writeRawFD(_ ptr: UnsafePointer<UInt8>, count: Int) throws {
        var sent = 0
        while sent < count {
            let n = Darwin.write(fd, ptr.advanced(by: sent), count - sent)
            if n < 0 {
                if errno == EINTR { continue }
                throw ZipArchiveError.ioError(errno)
            }
            if n == 0 { throw ZipArchiveError.ioError(EIO) }
            sent += n
        }
    }

    public func appendRecord(_ record: ZipCentralRecord) {
        records.append(record)
    }

    public static func encodeLocalHeader(
        for record: ZipCentralRecord,
        forceZip64: Bool = false
    ) -> Data {
        let needsZip64 = forceZip64
            || record.compressedSize >= 0xFFFF_FFFF
            || record.uncompressedSize >= 0xFFFF_FFFF
        var extra = Data()
        if needsZip64 {
            ZipBinaryIO.appendLE(UInt16(0x0001), to: &extra)
            ZipBinaryIO.appendLE(UInt16(16), to: &extra)
            ZipBinaryIO.appendLE(record.uncompressedSize, to: &extra)
            ZipBinaryIO.appendLE(record.compressedSize, to: &extra)
        }
        let verNeeded = needsZip64 ? max(record.versionNeeded, 45) : record.versionNeeded
        var hdr = Data(capacity: 30 + record.pathData.count + extra.count)
        ZipBinaryIO.appendLE(UInt32(0x0403_4B50), to: &hdr)
        ZipBinaryIO.appendLE(verNeeded, to: &hdr)
        ZipBinaryIO.appendLE(record.generalPurposeFlag, to: &hdr)
        ZipBinaryIO.appendLE(record.compressionMethod, to: &hdr)
        ZipBinaryIO.appendLE(record.modTime, to: &hdr)
        ZipBinaryIO.appendLE(record.modDate, to: &hdr)
        ZipBinaryIO.appendLE(record.crc32, to: &hdr)
        ZipBinaryIO.appendLE(needsZip64 ? UInt32(0xFFFF_FFFF) : UInt32(record.compressedSize), to: &hdr)
        ZipBinaryIO.appendLE(needsZip64 ? UInt32(0xFFFF_FFFF) : UInt32(record.uncompressedSize), to: &hdr)
        ZipBinaryIO.appendLE(UInt16(clamping: record.pathData.count), to: &hdr)
        ZipBinaryIO.appendLE(UInt16(clamping: extra.count), to: &hdr)
        hdr.append(record.pathData)
        hdr.append(extra)
        return hdr
    }

    public func writeLocalHeader(
        for record: ZipCentralRecord,
        forceZip64: Bool = false
    ) throws -> UInt64 {
        guard record.pathData.count <= Int(UInt16.max) else {
            throw ZipArchiveError.invalidArchive("ZIP entry path exceeds 65535 bytes.")
        }
        let localOffset = bytesWritten
        try write(Self.encodeLocalHeader(for: record, forceZip64: forceZip64))
        return localOffset
    }

    public func finish() throws {
        let cdOffset = bytesWritten
        for rec in records {
            guard rec.pathData.count <= Int(UInt16.max) else {
                throw ZipArchiveError.invalidArchive("ZIP entry path exceeds 65535 bytes.")
            }
            try write(Self.makeCentralHeader(rec))
        }
        let cdSize = bytesWritten - cdOffset
        let count64 = UInt64(records.count)
        let needsZ64 = count64 >= 0xFFFF || cdSize >= 0xFFFF_FFFF || cdOffset >= 0xFFFF_FFFF

        if needsZ64 {
            let z64Offset = bytesWritten
            var z64 = Data(capacity: 56)
            ZipBinaryIO.appendLE(UInt32(0x0606_4B50), to: &z64)
            ZipBinaryIO.appendLE(UInt64(44), to: &z64)
            ZipBinaryIO.appendLE(UInt16((3 << 8) | 45), to: &z64)
            ZipBinaryIO.appendLE(UInt16(45), to: &z64)
            ZipBinaryIO.appendLE(UInt32(0), to: &z64)
            ZipBinaryIO.appendLE(UInt32(0), to: &z64)
            ZipBinaryIO.appendLE(count64, to: &z64)
            ZipBinaryIO.appendLE(count64, to: &z64)
            ZipBinaryIO.appendLE(cdSize, to: &z64)
            ZipBinaryIO.appendLE(cdOffset, to: &z64)
            try write(z64)

            var loc = Data(capacity: 20)
            ZipBinaryIO.appendLE(UInt32(0x0706_4B50), to: &loc)
            ZipBinaryIO.appendLE(UInt32(0), to: &loc)
            ZipBinaryIO.appendLE(z64Offset, to: &loc)
            ZipBinaryIO.appendLE(UInt32(1), to: &loc)
            try write(loc)
        }

        var eocd = Data(capacity: 22)
        ZipBinaryIO.appendLE(UInt32(0x0605_4B50), to: &eocd)
        ZipBinaryIO.appendLE(UInt16(0), to: &eocd)
        ZipBinaryIO.appendLE(UInt16(0), to: &eocd)
        let count16: UInt16 = count64 >= 0xFFFF ? 0xFFFF : UInt16(count64)
        ZipBinaryIO.appendLE(count16, to: &eocd)
        ZipBinaryIO.appendLE(count16, to: &eocd)
        ZipBinaryIO.appendLE(cdSize >= 0xFFFF_FFFF ? UInt32(0xFFFF_FFFF) : UInt32(cdSize), to: &eocd)
        ZipBinaryIO.appendLE(cdOffset >= 0xFFFF_FFFF ? UInt32(0xFFFF_FFFF) : UInt32(cdOffset), to: &eocd)
        ZipBinaryIO.appendLE(UInt16(0), to: &eocd)
        try write(eocd)
        try flush()
    }

    private static func makeCentralHeader(_ rec: ZipCentralRecord) -> Data {
        let needUncomp = rec.uncompressedSize >= 0xFFFF_FFFF
        let needComp = rec.compressedSize >= 0xFFFF_FFFF
        let needOffset = rec.localHeaderOffset >= 0xFFFF_FFFF
        let needsZ64 = needUncomp || needComp || needOffset
        var z64 = Data()
        if needUncomp { ZipBinaryIO.appendLE(rec.uncompressedSize, to: &z64) }
        if needComp { ZipBinaryIO.appendLE(rec.compressedSize, to: &z64) }
        if needOffset { ZipBinaryIO.appendLE(rec.localHeaderOffset, to: &z64) }
        var extra = Data()
        if needsZ64 {
            ZipBinaryIO.appendLE(UInt16(0x0001), to: &extra)
            ZipBinaryIO.appendLE(UInt16(z64.count), to: &extra)
            extra.append(z64)
        }
        var hdr = Data(capacity: 46 + rec.pathData.count + extra.count)
        ZipBinaryIO.appendLE(UInt32(0x0201_4B50), to: &hdr)
        ZipBinaryIO.appendLE(rec.versionMadeBy, to: &hdr)
        ZipBinaryIO.appendLE(needsZ64 ? max(rec.versionNeeded, 45) : rec.versionNeeded, to: &hdr)
        ZipBinaryIO.appendLE(rec.generalPurposeFlag, to: &hdr)
        ZipBinaryIO.appendLE(rec.compressionMethod, to: &hdr)
        ZipBinaryIO.appendLE(rec.modTime, to: &hdr)
        ZipBinaryIO.appendLE(rec.modDate, to: &hdr)
        ZipBinaryIO.appendLE(rec.crc32, to: &hdr)
        ZipBinaryIO.appendLE(needComp ? UInt32(0xFFFF_FFFF) : UInt32(rec.compressedSize), to: &hdr)
        ZipBinaryIO.appendLE(needUncomp ? UInt32(0xFFFF_FFFF) : UInt32(rec.uncompressedSize), to: &hdr)
        ZipBinaryIO.appendLE(UInt16(clamping: rec.pathData.count), to: &hdr)
        ZipBinaryIO.appendLE(UInt16(clamping: extra.count), to: &hdr)
        ZipBinaryIO.appendLE(UInt16(0), to: &hdr)
        ZipBinaryIO.appendLE(UInt16(0), to: &hdr)
        ZipBinaryIO.appendLE(UInt16(0), to: &hdr)
        ZipBinaryIO.appendLE(rec.externalAttributes, to: &hdr)
        ZipBinaryIO.appendLE(needOffset ? UInt32(0xFFFF_FFFF) : UInt32(rec.localHeaderOffset), to: &hdr)
        hdr.append(rec.pathData)
        hdr.append(extra)
        return hdr
    }
}
