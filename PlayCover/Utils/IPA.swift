//
//  IPA.swift
//  PlayCover
//

import AppKit
import Compression
import Darwin
import Foundation
import Synchronization
import zlib

nonisolated enum SafeIPAExtractor {
    static let maxEntryCount = 200_000
    static let maxCentralDirectoryBytes: UInt64 = 256 * 1024 * 1024
    static let maxSingleFileBytes: UInt64 = 16 * 1024 * 1024 * 1024
    static let maxTotalUncompressedBytes: UInt64 = 32 * 1024 * 1024 * 1024
    static let maxEntryPathLength = 4096
    private static let streamChunkSize = 2 * 1024 * 1024
    private static let largeWorkThresholdBytes: UInt64 = 128 * 1024

    private struct Entry: Sendable {
        let originalIndex: Int
        let name: String
        let compressionMethod: UInt16
        let generalPurposeFlag: UInt16
        let crc32: UInt32
        let compressedSize: UInt64
        let uncompressedSize: UInt64
        let localHeaderOffset: UInt64
        let versionMadeBy: UInt16
        let externalAttributes: UInt32
    }

    private struct PreparedFileWork: Sendable {
        let entry: Entry
        let parentPath: String
        let fileName: String
        let normalizedPath: String
        let lowerNormPath: String
        let mode: mode_t
        let checkMachOMagic: Bool
    }

    private enum ExtractTask: Sendable {
        case large(PreparedFileWork)
        case bucket(parentPath: String, works: [PreparedFileWork])
    }

    private final class WorkerSlot<T>: @unchecked Sendable {
        var value: T
        init(_ value: T) { self.value = value }
    }

    private static func isValidMachOCPUType(_ cputype: UInt32) -> Bool {
        switch cputype {
        case 0x0100_000C, 0x0100_0007, 12, 7, 0x0200_000C:
            return true
        default:
            return false
        }
    }

    private static func isLikelyMachOHeader(_ hdr: [UInt8], count: Int) -> Bool {
        guard count >= 4 else { return false }
        let be0 = (UInt32(hdr[0]) << 24) | (UInt32(hdr[1]) << 16) | (UInt32(hdr[2]) << 8) | UInt32(hdr[3])
        let le0 = UInt32(hdr[0]) | (UInt32(hdr[1]) << 8) | (UInt32(hdr[2]) << 16) | (UInt32(hdr[3]) << 24)
        func u32(_ off: Int, bigEndian: Bool) -> UInt32 {
            if bigEndian {
                return (UInt32(hdr[off]) << 24) | (UInt32(hdr[off + 1]) << 16)
                    | (UInt32(hdr[off + 2]) << 8) | UInt32(hdr[off + 3])
            }
            return UInt32(hdr[off]) | (UInt32(hdr[off + 1]) << 8)
                | (UInt32(hdr[off + 2]) << 16) | (UInt32(hdr[off + 3]) << 24)
        }
        if le0 == 0xFEED_FACF || be0 == 0xFEED_FACF {
            return true
        }
        if be0 == 0xCAFE_BABE || be0 == 0xCAFE_BABF || le0 == 0xCAFE_BABE || le0 == 0xCAFE_BABF {
            guard count >= 28 else { return false }
            let isBE = (be0 == 0xCAFE_BABE || be0 == 0xCAFE_BABF)
            let nfat = u32(4, bigEndian: isBE)
            let firstCPU = u32(8, bigEndian: isBE)
            return nfat >= 1 && nfat <= 16 && isValidMachOCPUType(firstCPU)
        }
        return false
    }

    private static let nonExecutableAssetExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "heic", "svg", "pdf", "icns", "ico",
        "bmp", "tiff", "tif", "car", "nib", "storyboardc", "mom", "momd", "omo",
        "plist", "strings", "stringsdict", "xcstrings", "json", "xml", "yaml", "yml",
        "txt", "md", "html", "htm", "css", "js", "map", "csv", "tsv", "mp3", "mp4",
        "m4a", "m4v", "mov", "wav", "caf", "ogg", "aac", "flac", "aiff", "ttf", "otf",
        "woff", "woff2", "ttc", "shader", "metallib", "scn", "dae", "obj", "fbx",
        "usdz", "ktx", "pvr", "astc", "dds", "zip", "gz", "tar", "lz4", "zst", "db",
        "sqlite", "sqlite3", "realm", "pak", "wem", "bnk", "lua", "luac", "pem",
        "cer", "crt", "der", "mobileprovision", "entitlements", "h", "m", "mm", "c",
        "cc", "cpp", "swift", "py", "sh", "rb", "cert", "enc", "log", "class"
    ]

    private static func asciiLowercased(_ string: String) -> String {
        let utf8 = Array(string.utf8)
        var hasUpperASCII = false
        for byte in utf8 {
            if byte >= 0x80 {
                return string.lowercased()
            }
            if byte >= 0x41 && byte <= 0x5A {
                hasUpperASCII = true
            }
        }
        guard hasUpperASCII else { return string }
        var out = utf8
        for idx in out.indices where out[idx] >= 0x41 && out[idx] <= 0x5A {
            out[idx] += 0x20
        }
        return String(bytes: out, encoding: .utf8) ?? string
    }

    private static func hasNonExecutableAssetExtension(_ fileName: String) -> Bool {
        guard let dotIdx = fileName.lastIndex(of: ".") else { return false }
        let rawExt = String(fileName[fileName.index(after: dotIdx)...])
        guard !rawExt.isEmpty, rawExt.count <= 16 else { return false }
        return nonExecutableAssetExtensions.contains(asciiLowercased(rawExt))
    }

    private static func shouldExcludeMachOPath(_ path: String) -> Bool {
        path.contains("/_CodeSignature/") || path.contains("/SC_Info/") || path.contains(".lproj/")
    }

    private static func checkedAdd(_ lhs: UInt64, _ rhs: UInt64) throws -> UInt64 {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        guard !overflow else {
            throw PlayCoverError.appCorrupted
        }
        return sum
    }

    private static func readUInt16LE(_ ptr: UnsafePointer<UInt8>, at offset: Int) -> UInt16 {
        UInt16(ptr[offset]) | (UInt16(ptr[offset + 1]) << 8)
    }

    private static func readUInt32LE(_ ptr: UnsafePointer<UInt8>, at offset: Int) -> UInt32 {
        UInt32(ptr[offset])
            | (UInt32(ptr[offset + 1]) << 8)
            | (UInt32(ptr[offset + 2]) << 16)
            | (UInt32(ptr[offset + 3]) << 24)
    }

    private static func readUInt64LE(_ ptr: UnsafePointer<UInt8>, at offset: Int) -> UInt64 {
        let lo = UInt64(readUInt32LE(ptr, at: offset))
        let hi = UInt64(readUInt32LE(ptr, at: offset + 4))
        return lo | (hi << 32)
    }

    private static func readUInt16LE(_ data: Data, at offset: Int) throws -> UInt16 {
        guard offset >= 0, offset + 2 <= data.count else {
            throw PlayCoverError.appCorrupted
        }
        let base = data.startIndex + offset
        return UInt16(data[base]) | (UInt16(data[base + 1]) << 8)
    }

    private static func readUInt32LE(_ data: Data, at offset: Int) throws -> UInt32 {
        guard offset >= 0, offset + 4 <= data.count else {
            throw PlayCoverError.appCorrupted
        }
        let base = data.startIndex + offset
        return UInt32(data[base])
            | (UInt32(data[base + 1]) << 8)
            | (UInt32(data[base + 2]) << 16)
            | (UInt32(data[base + 3]) << 24)
    }

    private static func readUInt64LE(_ data: Data, at offset: Int) throws -> UInt64 {
        let lo = UInt64(try readUInt32LE(data, at: offset))
        let hi = UInt64(try readUInt32LE(data, at: offset + 4))
        return lo | (hi << 32)
    }

    private static func preadInto(
        fd: Int32,
        atOffset offset: UInt64,
        buffer: UnsafeMutablePointer<UInt8>,
        count: Int
    ) throws {
        var done = 0
        while done < count {
            let rc = Darwin.pread(fd, buffer.advanced(by: done), count - done, off_t(offset) + off_t(done))
            if rc < 0 {
                if errno == EINTR { continue }
                throw PlayCoverError.appCorrupted
            }
            if rc == 0 {
                throw PlayCoverError.appCorrupted
            }
            done += rc
        }
    }

    private static func preadExact(from fd: Int32, atOffset offset: UInt64, count: Int) throws -> Data {
        guard count >= 0 else {
            throw PlayCoverError.appCorrupted
        }
        if count == 0 {
            return Data()
        }
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else {
                throw PlayCoverError.appCorrupted
            }
            try preadInto(fd: fd, atOffset: offset, buffer: base, count: count)
        }
        return data
    }

    private static func sanitizedRelativeComponents(for rawName: String) throws -> (components: [String], isDir: Bool) {
        guard !rawName.isEmpty,
              rawName.utf8.count <= maxEntryPathLength,
              !rawName.contains("\0"),
              !rawName.contains("\\"),
              !rawName.hasPrefix("/"),
              !rawName.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            throw PlayCoverError.appCorrupted
        }
        let isDir = rawName.hasSuffix("/")
        let trimmed = isDir ? String(rawName.dropLast()) : rawName
        if trimmed.isEmpty {
            return ([], true)
        }
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        for part in parts {
            if part.isEmpty || part == "." || part == ".." {
                throw PlayCoverError.appCorrupted
            }
        }
        return (parts, isDir)
    }

    private static func ensureValidatedDirectoryCached(
        rootPath: String,
        relativeComponents: [String],
        cache: inout [String: String]
    ) throws -> String {
        if relativeComponents.isEmpty {
            return rootPath
        }
        let fullKey = relativeComponents.joined(separator: "/")
        if let hit = cache[fullKey] {
            return hit
        }
        var currentPath = rootPath
        var prefixKey = ""
        prefixKey.reserveCapacity(fullKey.count)
        for component in relativeComponents {
            prefixKey = prefixKey.isEmpty ? component : (prefixKey + "/" + component)
            if let cached = cache[prefixKey] {
                currentPath = cached
                continue
            }
            currentPath += "/" + component
            if Darwin.mkdir(currentPath, 0o755) != 0 {
                if errno == EEXIST {
                    var st = Darwin.stat()
                    guard Darwin.lstat(currentPath, &st) == 0,
                          (st.st_mode & S_IFMT) == S_IFDIR else {
                        throw PlayCoverError.appCorrupted
                    }
                } else {
                    throw PlayCoverError.appCorrupted
                }
            }
            cache[prefixKey] = currentPath
        }
        return currentPath
    }

    private static func parseCentralDirectoryEntries(
        cdPtr: UnsafePointer<UInt8>,
        cdLen: Int
    ) throws -> [Entry] {
        var entries: [Entry] = []
        entries.reserveCapacity(1024)
        var offset = 0
        while offset < cdLen {
            guard entries.count < maxEntryCount,
                  offset + 46 <= cdLen,
                  readUInt32LE(cdPtr, at: offset) == 0x02014b50 else {
                throw PlayCoverError.appCorrupted
            }
            let versionMadeBy = readUInt16LE(cdPtr, at: offset + 4)
            let gpFlag = readUInt16LE(cdPtr, at: offset + 8)
            let method = readUInt16LE(cdPtr, at: offset + 10)
            let crc32 = readUInt32LE(cdPtr, at: offset + 16)
            var compSize = UInt64(readUInt32LE(cdPtr, at: offset + 20))
            var uncompSize = UInt64(readUInt32LE(cdPtr, at: offset + 24))
            let nameLen = Int(readUInt16LE(cdPtr, at: offset + 28))
            let extraLen = Int(readUInt16LE(cdPtr, at: offset + 30))
            let commentLen = Int(readUInt16LE(cdPtr, at: offset + 32))
            let extAttrs = readUInt32LE(cdPtr, at: offset + 38)
            var localOffset = UInt64(readUInt32LE(cdPtr, at: offset + 42))

            let nameStart = offset + 46
            let extraStart = nameStart + nameLen
            let nextOffset = extraStart + extraLen + commentLen
            guard nextOffset <= cdLen else {
                throw PlayCoverError.appCorrupted
            }
            let namePtr = cdPtr.advanced(by: nameStart)
            let nameBuf = UnsafeBufferPointer(start: namePtr, count: nameLen)
            guard let name = String(bytes: nameBuf, encoding: .utf8)
                    ?? String(bytes: nameBuf, encoding: .isoLatin1) else {
                throw PlayCoverError.appCorrupted
            }

            if compSize == 0xFFFF_FFFF || uncompSize == 0xFFFF_FFFF || localOffset == 0xFFFF_FFFF {
                var extraCursor = extraStart
                let extraEnd = extraStart + extraLen
                while extraCursor + 4 <= extraEnd {
                    let headerID = readUInt16LE(cdPtr, at: extraCursor)
                    let fieldLen = Int(readUInt16LE(cdPtr, at: extraCursor + 2))
                    let fieldStart = extraCursor + 4
                    let fieldEnd = fieldStart + fieldLen
                    guard fieldEnd <= extraEnd else {
                        throw PlayCoverError.appCorrupted
                    }
                    if headerID == 0x0001 {
                        var zCursor = fieldStart
                        if uncompSize == 0xFFFF_FFFF {
                            guard zCursor + 8 <= fieldEnd else { throw PlayCoverError.appCorrupted }
                            uncompSize = readUInt64LE(cdPtr, at: zCursor)
                            zCursor += 8
                        }
                        if compSize == 0xFFFF_FFFF {
                            guard zCursor + 8 <= fieldEnd else { throw PlayCoverError.appCorrupted }
                            compSize = readUInt64LE(cdPtr, at: zCursor)
                            zCursor += 8
                        }
                        if localOffset == 0xFFFF_FFFF {
                            guard zCursor + 8 <= fieldEnd else { throw PlayCoverError.appCorrupted }
                            localOffset = readUInt64LE(cdPtr, at: zCursor)
                        }
                        break
                    }
                    extraCursor = fieldEnd
                }
            }

            entries.append(Entry(
                originalIndex: entries.count,
                name: name,
                compressionMethod: method,
                generalPurposeFlag: gpFlag,
                crc32: crc32,
                compressedSize: compSize,
                uncompressedSize: uncompSize,
                localHeaderOffset: localOffset,
                versionMadeBy: versionMadeBy,
                externalAttributes: extAttrs
            ))
            offset = nextOffset
        }

        return entries
    }

    private static func parseCentralDirectory(
        fd: Int32,
        fileSize: UInt64,
        mappedBase: UnsafePointer<UInt8>?
    ) throws -> [Entry] {
        guard fileSize >= 22 else {
            throw PlayCoverError.appCorrupted
        }
        let tailWindow = Int(min(fileSize, UInt64(65_557)))
        let tailStart = fileSize - UInt64(tailWindow)

        let eocdAbsOffset: UInt64
        var entryCount: UInt64
        var cdSize: UInt64
        var cdOffset: UInt64

        if let base = mappedBase {
            let tailPtr = base.advanced(by: Int(tailStart))
            var eocdLocalOffset: Int?
            var cursor = tailWindow - 22
            while cursor >= 0 {
                if readUInt32LE(tailPtr, at: cursor) == 0x06054b50 {
                    let commentLen = Int(readUInt16LE(tailPtr, at: cursor + 20))
                    if cursor + 22 + commentLen == tailWindow {
                        eocdLocalOffset = cursor
                        break
                    }
                }
                cursor -= 1
            }
            guard let eocdIdx = eocdLocalOffset else {
                throw PlayCoverError.appCorrupted
            }
            eocdAbsOffset = try checkedAdd(tailStart, UInt64(eocdIdx))
            entryCount = UInt64(readUInt16LE(tailPtr, at: eocdIdx + 10))
            cdSize = UInt64(readUInt32LE(tailPtr, at: eocdIdx + 12))
            cdOffset = UInt64(readUInt32LE(tailPtr, at: eocdIdx + 16))
            if entryCount == 0xFFFF || cdSize == 0xFFFF_FFFF || cdOffset == 0xFFFF_FFFF {
                guard eocdAbsOffset >= 20 else { throw PlayCoverError.appCorrupted }
                let locPtr = base.advanced(by: Int(eocdAbsOffset - 20))
                guard readUInt32LE(locPtr, at: 0) == 0x07064b50 else {
                    throw PlayCoverError.appCorrupted
                }
                let z64Offset = readUInt64LE(locPtr, at: 8)
                let z64End = try checkedAdd(z64Offset, 56)
                guard z64End <= fileSize else { throw PlayCoverError.appCorrupted }
                let z64Ptr = base.advanced(by: Int(z64Offset))
                guard readUInt32LE(z64Ptr, at: 0) == 0x06064b50 else {
                    throw PlayCoverError.appCorrupted
                }
                entryCount = readUInt64LE(z64Ptr, at: 32)
                cdSize = readUInt64LE(z64Ptr, at: 40)
                cdOffset = readUInt64LE(z64Ptr, at: 48)
            }
            guard entryCount <= UInt64(maxEntryCount), cdSize <= maxCentralDirectoryBytes else {
                throw PlayCoverError.appCorrupted
            }
            let cdEnd = try checkedAdd(cdOffset, cdSize)
            guard cdEnd <= fileSize else { throw PlayCoverError.appCorrupted }
            return try parseCentralDirectoryEntries(cdPtr: base.advanced(by: Int(cdOffset)), cdLen: Int(cdSize))
        }

        let tail = try preadExact(from: fd, atOffset: tailStart, count: tailWindow)
        var eocdLocalOffset: Int?
        var cursor = tail.count - 22
        while cursor >= 0 {
            if try readUInt32LE(tail, at: cursor) == 0x06054b50 {
                let commentLen = Int(try readUInt16LE(tail, at: cursor + 20))
                if cursor + 22 + commentLen == tail.count {
                    eocdLocalOffset = cursor
                    break
                }
            }
            cursor -= 1
        }
        guard let eocdIdx = eocdLocalOffset else {
            throw PlayCoverError.appCorrupted
        }
        eocdAbsOffset = try checkedAdd(tailStart, UInt64(eocdIdx))
        entryCount = UInt64(try readUInt16LE(tail, at: eocdIdx + 10))
        cdSize = UInt64(try readUInt32LE(tail, at: eocdIdx + 12))
        cdOffset = UInt64(try readUInt32LE(tail, at: eocdIdx + 16))

        if entryCount == 0xFFFF || cdSize == 0xFFFF_FFFF || cdOffset == 0xFFFF_FFFF {
            guard eocdAbsOffset >= 20 else {
                throw PlayCoverError.appCorrupted
            }
            let locator = try preadExact(from: fd, atOffset: eocdAbsOffset - 20, count: 20)
            guard try readUInt32LE(locator, at: 0) == 0x07064b50 else {
                throw PlayCoverError.appCorrupted
            }
            let z64Offset = try readUInt64LE(locator, at: 8)
            let z64End = try checkedAdd(z64Offset, 56)
            guard z64End <= fileSize else {
                throw PlayCoverError.appCorrupted
            }
            let z64 = try preadExact(from: fd, atOffset: z64Offset, count: 56)
            guard try readUInt32LE(z64, at: 0) == 0x06064b50 else {
                throw PlayCoverError.appCorrupted
            }
            entryCount = try readUInt64LE(z64, at: 32)
            cdSize = try readUInt64LE(z64, at: 40)
            cdOffset = try readUInt64LE(z64, at: 48)
        }

        guard entryCount <= UInt64(maxEntryCount),
              cdSize <= maxCentralDirectoryBytes else {
            throw PlayCoverError.appCorrupted
        }
        let cdEnd = try checkedAdd(cdOffset, cdSize)
        guard cdEnd <= fileSize else {
            throw PlayCoverError.appCorrupted
        }
        let cdData = try preadExact(from: fd, atOffset: cdOffset, count: Int(cdSize))
        return try cdData.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else {
                return []
            }
            return try parseCentralDirectoryEntries(cdPtr: base, cdLen: cdData.count)
        }
    }

    private static func writeAll(_ bytes: UnsafePointer<UInt8>, count: Int, to fd: Int32) throws {
        var written = 0
        while written < count {
            let rc = Darwin.write(fd, bytes.advanced(by: written), count - written)
            if rc < 0 {
                if errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if rc == 0 {
                throw PlayCoverError.appCorrupted
            }
            written += rc
        }
    }

    private struct ArchiveSourceContext {
        let fd: Int32
        let fileSize: UInt64
        let mappedBase: UnsafePointer<UInt8>?
        let needsFchmod: Bool
    }

    private struct StreamState {
        let srcFD: Int32
        let outFD: Int32
        let srcBuf: UnsafeMutablePointer<UInt8>?
        let dstBuf: UnsafeMutablePointer<UInt8>
        let mappedBase: UnsafePointer<UInt8>?
        let decodeScratch: UnsafeMutableRawPointer?
        let sentinel: UnsafeMutablePointer<UInt8>
        let captureMagic: Bool
        var headerBytes: [UInt8] = []
        var capturedMagicCount = 0

        mutating func recordMagic(_ ptr: UnsafePointer<UInt8>, count: Int) {
            guard captureMagic, capturedMagicCount < 32, count > 0 else { return }
            if headerBytes.isEmpty {
                headerBytes.reserveCapacity(32)
            }
            let take = min(32 - capturedMagicCount, count)
            for idx in 0..<take {
                headerBytes.append(ptr[idx])
                capturedMagicCount += 1
            }
        }
    }

    private static func streamStored(
        dataStart: UInt64,
        entry: Entry,
        state: inout StreamState
    ) throws -> UInt32 {
        guard entry.compressedSize == entry.uncompressedSize else {
            throw PlayCoverError.appCorrupted
        }
        var remaining = entry.compressedSize
        var offset = dataStart
        var crc: uLong = 0
        if let base = state.mappedBase {
            let maxCRCChunk: UInt64 = 256 * 1024 * 1024
            while remaining > 0 {
                let step = Int(min(remaining, maxCRCChunk))
                let slicePtr = base.advanced(by: Int(offset))
                crc = zlib.crc32(crc, slicePtr, uInt(step))
                state.recordMagic(slicePtr, count: step)
                try writeAll(slicePtr, count: step, to: state.outFD)
                offset += UInt64(step)
                remaining -= UInt64(step)
            }
            return UInt32(truncatingIfNeeded: crc)
        }
        guard let srcBuf = state.srcBuf else {
            throw PlayCoverError.appCorrupted
        }
        while remaining > 0 {
            let toRead = Int(min(remaining, UInt64(streamChunkSize)))
            try preadInto(fd: state.srcFD, atOffset: offset, buffer: srcBuf, count: toRead)
            crc = zlib.crc32(crc, srcBuf, uInt(toRead))
            state.recordMagic(UnsafePointer(srcBuf), count: toRead)
            try writeAll(UnsafePointer(srcBuf), count: toRead, to: state.outFD)
            offset += UInt64(toRead)
            remaining -= UInt64(toRead)
        }
        return UInt32(truncatingIfNeeded: crc)
    }

    private static func streamDeflate(
        dataStart: UInt64,
        entry: Entry,
        state: inout StreamState
    ) throws -> UInt32 {
        if let base = state.mappedBase,
           entry.uncompressedSize > 0,
           entry.uncompressedSize <= UInt64(streamChunkSize),
           entry.compressedSize <= UInt64(Int.max) {
            let expectedOut = Int(entry.uncompressedSize)
            let srcPtr = base.advanced(by: Int(dataStart))
            let decoded = compression_decode_buffer(
                state.dstBuf,
                expectedOut + 1,
                srcPtr,
                Int(entry.compressedSize),
                state.decodeScratch,
                COMPRESSION_ZLIB
            )
            guard decoded == expectedOut else {
                throw PlayCoverError.appCorrupted
            }
            let crc = zlib.crc32(0, state.dstBuf, uInt(decoded))
            state.recordMagic(UnsafePointer(state.dstBuf), count: decoded)
            try writeAll(UnsafePointer(state.dstBuf), count: decoded, to: state.outFD)
            return UInt32(truncatingIfNeeded: crc)
        }

        var stream = compression_stream(
            dst_ptr: state.sentinel,
            dst_size: 0,
            src_ptr: UnsafePointer(state.sentinel),
            src_size: 0,
            state: nil
        )
        let initStatus = compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB)
        guard initStatus == COMPRESSION_STATUS_OK else {
            throw PlayCoverError.appCorrupted
        }
        defer { compression_stream_destroy(&stream) }

        var entryWritten: UInt64 = 0
        var crc: uLong = 0
        var finished = false

        if let base = state.mappedBase {
            let flags = Int32(COMPRESSION_STREAM_FINALIZE.rawValue)
            if entry.compressedSize > 0 {
                stream.src_ptr = base.advanced(by: Int(dataStart))
                stream.src_size = Int(entry.compressedSize)
            } else {
                stream.src_ptr = UnsafePointer(state.sentinel)
                stream.src_size = 0
            }
            while !finished {
                stream.dst_ptr = state.dstBuf
                stream.dst_size = streamChunkSize
                let beforeSrc = stream.src_size
                let status = compression_stream_process(&stream, flags)
                let consumed = beforeSrc - stream.src_size
                let produced = streamChunkSize - stream.dst_size

                switch status {
                case COMPRESSION_STATUS_OK:
                    if produced == 0 && consumed == 0 {
                        throw PlayCoverError.appCorrupted
                    }
                case COMPRESSION_STATUS_END:
                    finished = true
                default:
                    throw PlayCoverError.appCorrupted
                }

                if produced > 0 {
                    let producedU64 = UInt64(produced)
                    entryWritten = try checkedAdd(entryWritten, producedU64)
                    guard entryWritten <= entry.uncompressedSize,
                          entryWritten <= maxSingleFileBytes else {
                        throw PlayCoverError.appCorrupted
                    }
                    crc = zlib.crc32(crc, state.dstBuf, uInt(produced))
                    state.recordMagic(UnsafePointer(state.dstBuf), count: produced)
                    try writeAll(UnsafePointer(state.dstBuf), count: produced, to: state.outFD)
                }
            }
        } else {
            guard let srcBuf = state.srcBuf else {
                throw PlayCoverError.appCorrupted
            }
            var remainingInput = entry.compressedSize
            var srcOffset = dataStart
            var srcAvail = 0
            var srcCursor = 0

            while !finished {
                if srcCursor >= srcAvail && remainingInput > 0 {
                    let toRead = Int(min(remainingInput, UInt64(streamChunkSize)))
                    try preadInto(fd: state.srcFD, atOffset: srcOffset, buffer: srcBuf, count: toRead)
                    srcOffset += UInt64(toRead)
                    remainingInput -= UInt64(toRead)
                    srcAvail = toRead
                    srcCursor = 0
                }

                let isFinalChunk = (remainingInput == 0)
                let flags = isFinalChunk ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
                let avail = max(0, srcAvail - srcCursor)
                if avail > 0 {
                    stream.src_ptr = UnsafePointer(srcBuf).advanced(by: srcCursor)
                    stream.src_size = avail
                } else {
                    stream.src_ptr = UnsafePointer(state.sentinel)
                    stream.src_size = 0
                }
                stream.dst_ptr = state.dstBuf
                stream.dst_size = streamChunkSize

                let status = compression_stream_process(&stream, flags)
                let consumed = avail - stream.src_size
                srcCursor += consumed
                let produced = streamChunkSize - stream.dst_size

                switch status {
                case COMPRESSION_STATUS_OK:
                    if produced == 0 && consumed == 0 && (isFinalChunk || avail > 0) {
                        throw PlayCoverError.appCorrupted
                    }
                case COMPRESSION_STATUS_END:
                    finished = true
                default:
                    throw PlayCoverError.appCorrupted
                }

                if produced > 0 {
                    let producedU64 = UInt64(produced)
                    entryWritten = try checkedAdd(entryWritten, producedU64)
                    guard entryWritten <= entry.uncompressedSize,
                          entryWritten <= maxSingleFileBytes else {
                        throw PlayCoverError.appCorrupted
                    }
                    crc = zlib.crc32(crc, state.dstBuf, uInt(produced))
                    state.recordMagic(UnsafePointer(state.dstBuf), count: produced)
                    try writeAll(UnsafePointer(state.dstBuf), count: produced, to: state.outFD)
                }
            }
        }

        guard entryWritten == entry.uncompressedSize else {
            throw PlayCoverError.appCorrupted
        }
        return UInt32(truncatingIfNeeded: crc)
    }

    private struct ExtractBuffers {
        let srcBuf: UnsafeMutablePointer<UInt8>?
        let dstBuf: UnsafeMutablePointer<UInt8>
        let sentinel: UnsafeMutablePointer<UInt8>
        let decodeScratch: UnsafeMutableRawPointer?
    }

    private static func makeExtractBuffers(needsSrcBuf: Bool) -> ExtractBuffers {
        let scratchSize = max(1, compression_decode_scratch_buffer_size(COMPRESSION_ZLIB))
        return ExtractBuffers(
            srcBuf: needsSrcBuf ? UnsafeMutablePointer<UInt8>.allocate(capacity: streamChunkSize) : nil,
            dstBuf: UnsafeMutablePointer<UInt8>.allocate(capacity: streamChunkSize + 1),
            sentinel: UnsafeMutablePointer<UInt8>.allocate(capacity: 1),
            decodeScratch: UnsafeMutableRawPointer.allocate(byteCount: scratchSize, alignment: 64)
        )
    }

    private static func freeExtractBuffers(_ buffers: ExtractBuffers) {
        buffers.srcBuf?.deallocate()
        buffers.dstBuf.deallocate()
        buffers.sentinel.deallocate()
        buffers.decodeScratch?.deallocate()
    }

    private static func extractFileWork(
        _ work: PreparedFileWork,
        source: ArchiveSourceContext,
        buffers: ExtractBuffers,
        dirFD: Int32? = nil
    ) throws -> Bool {
        let entry = work.entry
        let localHeaderEnd = try checkedAdd(entry.localHeaderOffset, 30)
        guard localHeaderEnd <= source.fileSize else {
            throw PlayCoverError.appCorrupted
        }

        let headerPtr: UnsafePointer<UInt8>
        if let base = source.mappedBase {
            headerPtr = base.advanced(by: Int(entry.localHeaderOffset))
        } else {
            guard let srcBuf = buffers.srcBuf else {
                throw PlayCoverError.appCorrupted
            }
            try preadInto(fd: source.fd, atOffset: entry.localHeaderOffset, buffer: srcBuf, count: 30)
            headerPtr = UnsafePointer(srcBuf)
        }
        guard readUInt32LE(headerPtr, at: 0) == 0x04034b50 else {
            throw PlayCoverError.appCorrupted
        }
        let localNameLen = UInt64(readUInt16LE(headerPtr, at: 26))
        let localExtraLen = UInt64(readUInt16LE(headerPtr, at: 28))
        let dataStart = try checkedAdd(try checkedAdd(localHeaderEnd, localNameLen), localExtraLen)
        let dataEnd = try checkedAdd(dataStart, entry.compressedSize)
        guard dataEnd <= source.fileSize else {
            throw PlayCoverError.appCorrupted
        }

        var createdFresh = false
        let openFlagsFresh = O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC
        let openFlagsTrunc = O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC
        var outFD: Int32
        if let dirFD {
            outFD = Darwin.openat(dirFD, work.fileName, openFlagsFresh, work.mode)
        } else {
            outFD = Darwin.open(work.normalizedPath, openFlagsFresh, work.mode)
        }
        if outFD >= 0 {
            createdFresh = true
        } else if errno == EEXIST {
            var existingStat = Darwin.stat()
            let lstatRC = dirFD.map { Darwin.fstatat($0, work.fileName, &existingStat, AT_SYMLINK_NOFOLLOW) }
                ?? Darwin.lstat(work.normalizedPath, &existingStat)
            if lstatRC == 0, (existingStat.st_mode & S_IFMT) != S_IFREG {
                throw PlayCoverError.appCorrupted
            }
            outFD = dirFD.map { Darwin.openat($0, work.fileName, openFlagsTrunc, work.mode) }
                ?? Darwin.open(work.normalizedPath, openFlagsTrunc, work.mode)
            guard outFD >= 0 else {
                throw PlayCoverError.appCorrupted
            }
            var outStat = Darwin.stat()
            guard Darwin.fstat(outFD, &outStat) == 0,
                  (outStat.st_mode & S_IFMT) == S_IFREG else {
                _ = Darwin.close(outFD)
                throw PlayCoverError.appCorrupted
            }
        } else {
            throw PlayCoverError.appCorrupted
        }

        var extractionSucceeded = false
        defer {
            _ = Darwin.close(outFD)
            if !extractionSucceeded {
                if let dirFD {
                    _ = Darwin.unlinkat(dirFD, work.fileName, 0)
                } else {
                    _ = Darwin.unlink(work.normalizedPath)
                }
            }
        }

        var streamState = StreamState(
            srcFD: source.fd,
            outFD: outFD,
            srcBuf: buffers.srcBuf,
            dstBuf: buffers.dstBuf,
            mappedBase: source.mappedBase,
            decodeScratch: buffers.decodeScratch,
            sentinel: buffers.sentinel,
            captureMagic: work.checkMachOMagic
        )
        let computedCRC: UInt32
        switch entry.compressionMethod {
        case 0:
            computedCRC = try streamStored(dataStart: dataStart, entry: entry, state: &streamState)
        case 8:
            computedCRC = try streamDeflate(dataStart: dataStart, entry: entry, state: &streamState)
        default:
            throw PlayCoverError.appCorrupted
        }

        guard computedCRC == entry.crc32 else {
            throw PlayCoverError.appCorrupted
        }
        if source.needsFchmod || !createdFresh {
            _ = Darwin.fchmod(outFD, work.mode)
        }
        extractionSucceeded = true

        if work.checkMachOMagic {
            return isLikelyMachOHeader(streamState.headerBytes, count: streamState.capturedMagicCount)
        }
        return false
    }

    private static func probeNeedsFchmod(inRoot rootPath: String) -> Bool {
        let probePath = rootPath + "/.ipa_umask_probe_\(UUID().uuidString)"
        let fd = Darwin.open(probePath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o755))
        guard fd >= 0 else {
            return true
        }
        var st = Darwin.stat()
        let ok = Darwin.fstat(fd, &st) == 0
        _ = Darwin.close(fd)
        _ = Darwin.unlink(probePath)
        return !(ok && (st.st_mode & 0o777) == 0o755)
    }

    static func peekBundleIdentifier(in archiveURL: URL) -> String? {
        let srcFD = Darwin.open(archiveURL.path, O_RDONLY | O_CLOEXEC)
        guard srcFD >= 0 else { return nil }
        defer { _ = Darwin.close(srcFD) }

        var archiveStat = Darwin.stat()
        guard Darwin.fstat(srcFD, &archiveStat) == 0,
              (archiveStat.st_mode & S_IFMT) == S_IFREG,
              archiveStat.st_size >= 22 else {
            return nil
        }
        let fileSize = UInt64(archiveStat.st_size)
        guard let entries = try? parseCentralDirectory(fd: srcFD, fileSize: fileSize, mappedBase: nil),
              let plistEntry = entries.first(where: { entry in
                  guard entry.uncompressedSize > 0, entry.uncompressedSize <= 4 * 1024 * 1024 else { return false }
                  let parts = entry.name.split(separator: "/", omittingEmptySubsequences: false)
                  return parts.count == 3
                      && parts[0] == "Payload"
                      && parts[1].hasSuffix(".app")
                      && parts[2] == "Info.plist"
              }),
              let lfhData = try? preadExact(from: srcFD, atOffset: plistEntry.localHeaderOffset, count: 30) else {
            return nil
        }
        let sig = (try? readUInt32LE(lfhData, at: 0)) ?? 0
        guard sig == 0x0403_4B50,
              let localNameLen = try? readUInt16LE(lfhData, at: 26),
              let localExtraLen = try? readUInt16LE(lfhData, at: 28),
              plistEntry.compressedSize <= 8 * 1024 * 1024 else {
            return nil
        }
        let dataStart = plistEntry.localHeaderOffset + 30 + UInt64(localNameLen) + UInt64(localExtraLen)
        guard dataStart + plistEntry.compressedSize <= fileSize,
              let compData = try? preadExact(
                  from: srcFD,
                  atOffset: dataStart,
                  count: Int(plistEntry.compressedSize)
              ) else {
            return nil
        }
        let plistData: Data
        switch plistEntry.compressionMethod {
        case 0:
            plistData = compData
        case 8:
            let expected = Int(plistEntry.uncompressedSize)
            var out = Data(count: expected + 1)
            let decoded = out.withUnsafeMutableBytes { dstRaw -> Int in
                compData.withUnsafeBytes { srcRaw -> Int in
                    guard let dBase = dstRaw.bindMemory(to: UInt8.self).baseAddress,
                          let sBase = srcRaw.bindMemory(to: UInt8.self).baseAddress else {
                        return 0
                    }
                    return compression_decode_buffer(
                        dBase, expected + 1, sBase, compData.count, nil, COMPRESSION_ZLIB
                    )
                }
            }
            guard decoded == expected else { return nil }
            out.count = expected
            plistData = out
        default:
            return nil
        }
        guard let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any],
              let bundleID = (plist["CFBundleIdentifier"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !bundleID.isEmpty else {
            return nil
        }
        return bundleID
    }

    @discardableResult
    static func extract(archiveURL: URL, to destinationDir: URL) throws -> [URL] {
        let fm = FileManager.default
        if !fm.fileExists(atPath: destinationDir.path) {
            try fm.createDirectory(at: destinationDir, withIntermediateDirectories: true)
        }
        let srcFD = Darwin.open(archiveURL.path, O_RDONLY | O_CLOEXEC)
        guard srcFD >= 0 else {
            throw PlayCoverError.appCorrupted
        }
        defer { _ = Darwin.close(srcFD) }

        var archiveStat = Darwin.stat()
        guard Darwin.fstat(srcFD, &archiveStat) == 0,
              (archiveStat.st_mode & S_IFMT) == S_IFREG,
              archiveStat.st_size >= 0 else {
            throw PlayCoverError.appCorrupted
        }
        let fileSize = UInt64(archiveStat.st_size)

        var mappedPtr: UnsafeMutableRawPointer?
        var mappedBase: UnsafePointer<UInt8>?
        if fileSize > 0 && fileSize <= UInt64(Int.max) {
            let raw = Darwin.mmap(nil, Int(fileSize), PROT_READ, MAP_PRIVATE, srcFD, 0)
            if raw != MAP_FAILED, let validRaw = raw {
                let advice = fileSize <= (256 * 1024 * 1024) ? MADV_WILLNEED : MADV_SEQUENTIAL
                _ = Darwin.madvise(validRaw, Int(fileSize), advice)
                mappedPtr = validRaw
                mappedBase = UnsafePointer(validRaw.assumingMemoryBound(to: UInt8.self))
            }
        }
        defer {
            if let mappedPtr {
                _ = Darwin.munmap(mappedPtr, Int(fileSize))
            }
        }

        let entries = try parseCentralDirectory(fd: srcFD, fileSize: fileSize, mappedBase: mappedBase)
        let canonicalRoot = destinationDir.resolvingSymlinksInPath().standardizedFileURL
        let canonicalRootPath = canonicalRoot.path
        let isCaseSensitiveFS = pathconf(canonicalRootPath, _PC_CASE_SENSITIVE) == 1
        let canonicalRootPrefix = canonicalRootPath.hasSuffix("/") ? canonicalRootPath : (canonicalRootPath + "/")
        var rootStat = Darwin.stat()
        guard Darwin.lstat(canonicalRootPath, &rootStat) == 0,
              (rootStat.st_mode & S_IFMT) == S_IFDIR else {
            throw PlayCoverError.appCorrupted
        }

        var validatedDirs: [String: String] = ["": canonicalRootPath]
        var dirLowerKeys: Set<String> = []
        var fileWorks: [PreparedFileWork] = []
        fileWorks.reserveCapacity(entries.count)
        var pathCounts: [String: Int] = [:]
        pathCounts.reserveCapacity(entries.count)
        var totalDeclaredUncompressed: UInt64 = 0

        for entry in entries {
            guard (entry.generalPurposeFlag & 0x0001) == 0 else {
                throw PlayCoverError.appCorrupted
            }
            guard entry.uncompressedSize <= maxSingleFileBytes else {
                throw PlayCoverError.appCorrupted
            }
            totalDeclaredUncompressed = try checkedAdd(totalDeclaredUncompressed, entry.uncompressedSize)
            guard totalDeclaredUncompressed <= maxTotalUncompressedBytes else {
                throw PlayCoverError.appCorrupted
            }
            let (components, isDirByName) = try sanitizedRelativeComponents(for: entry.name)
            if components.isEmpty {
                continue
            }

            // Reject symlinks and special Unix file types (FIFO, char/block devices, sockets)
            // Treat both UNIX (3) and OSX/Darwin (19) host creators as carrying POSIX mode bits.
            let hostOS = entry.versionMadeBy >> 8
            let isUnixHost = (hostOS == 3 || hostOS == 19)
            let unixMode = isUnixHost ? UInt16((entry.externalAttributes >> 16) & 0xFFFF) : 0
            let fileType = unixMode & 0o170000
            if fileType == 0o120000
                || fileType == 0o010000
                || fileType == 0o020000
                || fileType == 0o060000
                || fileType == 0o140000 {
                throw PlayCoverError.appCorrupted
            }

            let isDirectory = isDirByName || (fileType == 0o040000)
            if isDirectory {
                let relKey = components.joined(separator: "/")
                let lowerRel = asciiLowercased(relKey)
                let lowerNorm = asciiLowercased(canonicalRootPrefix) + lowerRel
                if pathCounts[lowerNorm] != nil {
                    throw PlayCoverError.appCorrupted
                }
                dirLowerKeys.insert(lowerRel)
                _ = try ensureValidatedDirectoryCached(
                    rootPath: canonicalRootPath,
                    relativeComponents: components,
                    cache: &validatedDirs
                )
                continue
            }

            let parentComponents = Array(components.dropLast())
            let fileName = components[components.count - 1]
            let parentPath = try ensureValidatedDirectoryCached(
                rootPath: canonicalRootPath,
                relativeComponents: parentComponents,
                cache: &validatedDirs
            )
            let normalizedTargetPath = parentPath + "/" + fileName
            guard normalizedTargetPath.hasPrefix(canonicalRootPrefix) else {
                throw PlayCoverError.appCorrupted
            }
            let relKey = components.joined(separator: "/")
            let lowerRel = asciiLowercased(relKey)
            if dirLowerKeys.contains(lowerRel) {
                throw PlayCoverError.appCorrupted
            }

            var mode: mode_t = 0o644
            if isUnixHost && (unixMode & 0o111) != 0 {
                mode = 0o755
            }
            let checkMachO = entry.uncompressedSize > 28
                && !shouldExcludeMachOPath(normalizedTargetPath)
                && !hasNonExecutableAssetExtension(fileName)
            let lowerNorm = isCaseSensitiveFS ? normalizedTargetPath : asciiLowercased(normalizedTargetPath)
            pathCounts[lowerNorm, default: 0] += 1
            fileWorks.append(PreparedFileWork(
                entry: entry,
                parentPath: parentPath,
                fileName: fileName,
                normalizedPath: normalizedTargetPath,
                lowerNormPath: lowerNorm,
                mode: mode,
                checkMachOMagic: checkMachO
            ))
        }

        var largeWorks: [PreparedFileWork] = []
        var smallByParent: [String: [PreparedFileWork]] = [:]
        var sequentialDuplicates: [PreparedFileWork] = []
        largeWorks.reserveCapacity(fileWorks.count / 4)
        for work in fileWorks {
            if (pathCounts[work.lowerNormPath] ?? 0) > 1 {
                sequentialDuplicates.append(work)
            } else if work.entry.compressedSize >= largeWorkThresholdBytes {
                largeWorks.append(work)
            } else {
                smallByParent[work.parentPath, default: []].append(work)
            }
        }

        largeWorks.sort {
            if $0.entry.compressedSize != $1.entry.compressedSize {
                return $0.entry.compressedSize > $1.entry.compressedSize
            }
            return $0.entry.originalIndex < $1.entry.originalIndex
        }

        var tasks: [ExtractTask] = []
        tasks.reserveCapacity(largeWorks.count + smallByParent.count)
        for work in largeWorks {
            tasks.append(.large(work))
        }
        let sortedBuckets = smallByParent.map { parent, works -> (String, [PreparedFileWork]) in
            let byOffset = works.sorted { $0.entry.localHeaderOffset < $1.entry.localHeaderOffset }
            return (parent, byOffset)
        }.sorted { lhs, rhs in
            if lhs.1.count != rhs.1.count {
                return lhs.1.count > rhs.1.count
            }
            return (lhs.1.first?.entry.localHeaderOffset ?? 0) < (rhs.1.first?.entry.localHeaderOffset ?? 0)
        }
        for (parent, works) in sortedBuckets {
            tasks.append(.bucket(parentPath: parent, works: works))
        }

        let needsFchmod = probeNeedsFchmod(inRoot: canonicalRootPath)
        let sourceCtx = ArchiveSourceContext(
            fd: srcFD,
            fileSize: fileSize,
            mappedBase: mappedBase,
            needsFchmod: needsFchmod
        )
        let parallelTasks = tasks
        var machOByNormPath: [String: URL] = [:]
        let needsSrcBuf = (mappedBase == nil)
        if !parallelTasks.isEmpty {
            let maxWorkers = min(12, max(2, ProcessInfo.processInfo.activeProcessorCount))
            let workerCount = min(maxWorkers, parallelTasks.count)
            let nextIdx = Atomic<Int>(0)
            let hasError = Atomic<Bool>(false)
            let firstErr = Mutex<Error?>(nil)
            let perWorkerMachOs = (0..<workerCount).map { _ in WorkerSlot<[(String, String)]>([]) }

            DispatchQueue.concurrentPerform(iterations: workerCount) { workerID in
                let buffers = makeExtractBuffers(needsSrcBuf: needsSrcBuf)
                defer { freeExtractBuffers(buffers) }
                var localMachOs: [(String, String)] = []

                while !hasError.load(ordering: .relaxed) {
                    let idx = nextIdx.wrappingAdd(1, ordering: .relaxed).oldValue
                    if idx >= parallelTasks.count {
                        break
                    }
                    do {
                        switch parallelTasks[idx] {
                        case .large(let work):
                            if try extractFileWork(work, source: sourceCtx, buffers: buffers) {
                                localMachOs.append((work.lowerNormPath, work.normalizedPath))
                            }
                        case .bucket(let parentPath, let works):
                            let dirFD = Darwin.open(parentPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                            let usableDirFD: Int32? = (dirFD >= 0) ? dirFD : nil
                            defer {
                                if let usableDirFD {
                                    _ = Darwin.close(usableDirFD)
                                }
                            }
                            for work in works {
                                if hasError.load(ordering: .relaxed) { break }
                                if try extractFileWork(
                                    work,
                                    source: sourceCtx,
                                    buffers: buffers,
                                    dirFD: usableDirFD
                                ) {
                                    localMachOs.append((work.lowerNormPath, work.normalizedPath))
                                }
                            }
                        }
                    } catch {
                        hasError.store(true, ordering: .relaxed)
                        firstErr.withLock {
                            if $0 == nil {
                                $0 = error
                            }
                        }
                        break
                    }
                }
                perWorkerMachOs[workerID].value = localMachOs
            }

            if let err = firstErr.withLock({ $0 }) {
                throw err
            }
            for slot in perWorkerMachOs {
                for (lowerNorm, normPath) in slot.value {
                    machOByNormPath[lowerNorm] = URL(fileURLWithPath: normPath)
                }
            }
        }

        if !sequentialDuplicates.isEmpty {
            let buffers = makeExtractBuffers(needsSrcBuf: needsSrcBuf)
            defer { freeExtractBuffers(buffers) }
            for work in sequentialDuplicates {
                let isMachO = try extractFileWork(work, source: sourceCtx, buffers: buffers)
                if isMachO {
                    let mapKey = isCaseSensitiveFS ? work.normalizedPath : work.lowerNormPath
                    machOByNormPath[mapKey] = URL(fileURLWithPath: work.normalizedPath)
                } else {
                    let mapKey = isCaseSensitiveFS ? work.normalizedPath : work.lowerNormPath
                    machOByNormPath.removeValue(forKey: mapKey)
                }
            }
        }

        return machOByNormPath.values.sorted { $0.path < $1.path }
    }
}

nonisolated public class IPA {
    public let url: URL
    public private(set) var tmpDir: URL?

    public init(url: URL) {
        self.url = url
    }

    public func allocateTempDir(appropriateFor targetURL: URL? = nil) throws {
        releaseTempDir()
        let preferred = targetURL ?? AppsVM.appDirectory
        let baseURL: URL
        if FileManager.default.fileExists(atPath: preferred.path) {
            baseURL = preferred
        } else {
            baseURL = FileManager.default.temporaryDirectory
        }
        tmpDir = try FileManager.default.url(for: .itemReplacementDirectory,
                                             in: .userDomainMask,
                                             appropriateFor: baseURL,
                                             create: true)
    }

    public func releaseTempDir() {
        guard let workDir = tmpDir else {
            return
        }

        FileManager.default.delete(at: workDir)

        tmpDir = nil
    }

    public func removeQuarantine(_ execUrl: URL) throws {
        Shell.clearExtendedAttributes(at: execUrl)
    }

    public func unzip() throws -> BaseApp {
        guard let workDir = tmpDir else {
            throw PlayCoverError.appCorrupted
        }
        let extractedMachOs = try SafeIPAExtractor.extract(archiveURL: url, to: workDir)
        let app = try Installer.fromIPA(detectingAppNameInFolder: workDir.appendingPathComponent("Payload"))
        let appPrefix = app.url.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        let mainExecCanonical = app.executable.standardizedFileURL.resolvingSymlinksInPath()
        var filtered: [URL] = []
        filtered.reserveCapacity(extractedMachOs.count)
        var seen = Set<String>()
        seen.reserveCapacity(extractedMachOs.count + 1)
        for url in extractedMachOs {
            let rawPath = url.path
            let norm = rawPath.hasPrefix(appPrefix)
                ? rawPath
                : url.standardizedFileURL.resolvingSymlinksInPath().path
            if norm.hasPrefix(appPrefix), seen.insert(norm).inserted {
                filtered.append(url)
            }
        }
        let mainPath = mainExecCanonical.path
        if !seen.contains(mainPath), Installer.isMachOFile(at: app.executable) {
            filtered.insert(app.executable, at: 0)
        }
        app.validMachOs = filtered
        return app
    }

    static func uniqueExportedIPAURL(baseName: String, in directory: URL) -> URL {
        let fm = FileManager.default
        let primary = directory
            .appendingEscapedPathComponent(baseName)
            .appendingPathExtension("ipa")
        var st = Darwin.stat()
        if !fm.fileExists(atPath: primary.path) && Darwin.lstat(primary.path, &st) != 0 {
            return primary
        }
        var suffix = 2
        while true {
            let candidate = directory
                .appendingEscapedPathComponent("\(baseName) (\(suffix))")
                .appendingPathExtension("ipa")
            if !fm.fileExists(atPath: candidate.path) && Darwin.lstat(candidate.path, &st) != 0 {
                return candidate
            }
            suffix += 1
        }
    }

    private static let alreadyCompressedExtensions: Set<String> = [
        "png", "jpg", "jpeg", "webp", "heic", "mp4", "m4a", "mp3", "aac",
        "ogg", "zip", "gz", "zst", "lz4", "pak", "wem", "bnk", "car",
        "astc", "ktx", "pvr", "pdf", "woff2", "gif"
    ]

    private final class PackerFDWriter {
        let fd: Int32
        var offset: UInt64 = 0
        private var buffer: UnsafeMutablePointer<UInt8>
        private var buffered = 0
        private let capacity = 512 * 1024

        init(fd: Int32) {
            self.fd = fd
            self.buffer = .allocate(capacity: capacity)
        }

        deinit {
            buffer.deallocate()
        }

        func write(_ ptr: UnsafePointer<UInt8>, count: Int) throws {
            var remaining = count
            var src = ptr
            while remaining > 0 {
                let space = capacity - buffered
                if space == 0 {
                    try flush()
                }
                let copyCount = min(remaining, capacity - buffered)
                buffer.advanced(by: buffered).initialize(from: src, count: copyCount)
                buffered += copyCount
                offset += UInt64(copyCount)
                src = src.advanced(by: copyCount)
                remaining -= copyCount
                if buffered == capacity {
                    try flush()
                }
            }
        }

        func writeData(_ data: Data) throws {
            try data.withUnsafeBytes { raw in
                guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                try write(base, count: raw.count)
            }
        }

        func flush() throws {
            var written = 0
            while written < buffered {
                let n = Darwin.write(fd, buffer.advanced(by: written), buffered - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                if n == 0 {
                    throw POSIXError(.EIO)
                }
                written += n
            }
            buffered = 0
        }
    }

    private enum PackWorkKind: Sendable {
        case directory
        case symlink(targetData: Data)
        case regular(url: URL, size: UInt64, extAttrs: UInt32, shouldCompress: Bool)
    }

    private struct PackWorkItem: Sendable {
        let pathData: Data
        let kind: PackWorkKind
    }

    private struct PackedBatchResult: @unchecked Sendable {
        var method: UInt16 = 0
        var crc32: UInt32 = 0
        var uncompSize: UInt64 = 0
        var compData: Data = Data()
    }

    private static func appendUInt16LE(_ data: inout Data, _ value: UInt16) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func appendUInt32LE(_ data: inout Data, _ value: UInt32) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func appendUInt64LE(_ data: inout Data, _ value: UInt64) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func crc32OfData(_ data: Data) -> UInt32 {
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress, !raw.isEmpty else {
                return 0
            }
            return UInt32(truncatingIfNeeded: zlib.crc32(0, base, uInt(raw.count)))
        }
    }

    private static func encodeRawDeflate(
        _ rawData: Data,
        scratch: UnsafeMutableRawPointer?
    ) -> Data? {
        guard !rawData.isEmpty else { return nil }
        var output = Data(count: rawData.count + 64)
        let encoded = rawData.withUnsafeBytes { srcRaw -> Int in
            output.withUnsafeMutableBytes { dstRaw -> Int in
                guard let srcBase = srcRaw.bindMemory(to: UInt8.self).baseAddress,
                      let dstBase = dstRaw.bindMemory(to: UInt8.self).baseAddress else {
                    return 0
                }
                return compression_encode_buffer(
                    dstBase, dstRaw.count, srcBase, srcRaw.count, scratch, COMPRESSION_ZLIB
                )
            }
        }
        guard encoded > 0, encoded < rawData.count else {
            return nil
        }
        output.count = encoded
        return output
    }

    private struct LocalHeaderSpec {
        let method: UInt16
        let crc32: UInt32
        let compSize: UInt64
        let uncompSize: UInt64
        let pathData: Data
    }

    private static func makeLocalHeader(spec: LocalHeaderSpec, forceZip64: Bool = false) -> Data {
        let needsZip64 = forceZip64 || spec.compSize >= 0xFFFF_FFFF || spec.uncompSize >= 0xFFFF_FFFF
        var extra = Data()
        if needsZip64 {
            appendUInt16LE(&extra, 0x0001)
            appendUInt16LE(&extra, 16)
            appendUInt64LE(&extra, spec.uncompSize)
            appendUInt64LE(&extra, spec.compSize)
        }
        var header = Data(capacity: 30 + spec.pathData.count + extra.count)
        appendUInt32LE(&header, 0x0403_4B50)
        appendUInt16LE(&header, needsZip64 ? 45 : 20)
        appendUInt16LE(&header, 0x0800)
        appendUInt16LE(&header, spec.method)
        appendUInt16LE(&header, 0)
        appendUInt16LE(&header, 0)
        appendUInt32LE(&header, spec.crc32)
        appendUInt32LE(&header, needsZip64 ? 0xFFFF_FFFF : UInt32(spec.compSize))
        appendUInt32LE(&header, needsZip64 ? 0xFFFF_FFFF : UInt32(spec.uncompSize))
        appendUInt16LE(&header, UInt16(spec.pathData.count))
        appendUInt16LE(&header, UInt16(extra.count))
        header.append(spec.pathData)
        header.append(extra)
        return header
    }

    private struct CentralRecordSpec {
        let method: UInt16
        let crc32: UInt32
        let compSize: UInt64
        let uncompSize: UInt64
        let localOffset: UInt64
        let externalAttributes: UInt32
        let pathData: Data
    }

    private static func makeCentralHeader(spec: CentralRecordSpec) -> Data {
        let needUncomp = spec.uncompSize >= 0xFFFF_FFFF
        let needComp = spec.compSize >= 0xFFFF_FFFF
        let needOffset = spec.localOffset >= 0xFFFF_FFFF
        let needsZip64 = needUncomp || needComp || needOffset
        var z64Payload = Data()
        if needUncomp { appendUInt64LE(&z64Payload, spec.uncompSize) }
        if needComp { appendUInt64LE(&z64Payload, spec.compSize) }
        if needOffset { appendUInt64LE(&z64Payload, spec.localOffset) }
        var extra = Data()
        if needsZip64 {
            appendUInt16LE(&extra, 0x0001)
            appendUInt16LE(&extra, UInt16(z64Payload.count))
            extra.append(z64Payload)
        }
        var header = Data(capacity: 46 + spec.pathData.count + extra.count)
        appendUInt32LE(&header, 0x0201_4B50)
        appendUInt16LE(&header, (3 << 8) | 45)
        appendUInt16LE(&header, needsZip64 ? 45 : 20)
        appendUInt16LE(&header, 0x0800)
        appendUInt16LE(&header, spec.method)
        appendUInt16LE(&header, 0)
        appendUInt16LE(&header, 0)
        appendUInt32LE(&header, spec.crc32)
        appendUInt32LE(&header, needComp ? 0xFFFF_FFFF : UInt32(spec.compSize))
        appendUInt32LE(&header, needUncomp ? 0xFFFF_FFFF : UInt32(spec.uncompSize))
        appendUInt16LE(&header, UInt16(spec.pathData.count))
        appendUInt16LE(&header, UInt16(extra.count))
        appendUInt16LE(&header, 0)
        appendUInt16LE(&header, 0)
        appendUInt16LE(&header, 0)
        appendUInt32LE(&header, spec.externalAttributes)
        appendUInt32LE(&header, needOffset ? 0xFFFF_FFFF : UInt32(spec.localOffset))
        header.append(spec.pathData)
        header.append(extra)
        return header
    }

    private static func collectPackItems(payloadURL: URL) throws -> [PackWorkItem] {
        let fm = FileManager.default
        let payloadName = payloadURL.lastPathComponent
        let basePrefix = payloadURL.standardizedFileURL.path + "/"
        var items: [PackWorkItem] = [PackWorkItem(pathData: Data("\(payloadName)/".utf8), kind: .directory)]
        guard let enumerator = fm.enumerator(
            at: payloadURL,
            includingPropertiesForKeys: nil,
            options: []
        ) else {
            return items
        }
        for case let itemURL as URL in enumerator {
            var st = Darwin.stat()
            guard Darwin.lstat(itemURL.path, &st) == 0 else { continue }
            let stdPath = itemURL.standardizedFileURL.path
            guard stdPath.hasPrefix(basePrefix) else { continue }
            let rel = String(stdPath.dropFirst(basePrefix.count))
            let modeType = st.st_mode & S_IFMT
            if modeType == S_IFLNK {
                var linkBuf = [CChar](repeating: 0, count: 4096)
                let len = Darwin.readlink(itemURL.path, &linkBuf, linkBuf.count - 1)
                guard len >= 0 else { continue }
                let targetData = Data(linkBuf.prefix(len).map { UInt8(bitPattern: $0) })
                items.append(PackWorkItem(
                    pathData: Data("\(payloadName)/\(rel)".utf8),
                    kind: .symlink(targetData: targetData)
                ))
            } else if modeType == S_IFDIR {
                items.append(PackWorkItem(
                    pathData: Data("\(payloadName)/\(rel)/".utf8),
                    kind: .directory
                ))
            } else if modeType == S_IFREG {
                let perms: UInt32 = (st.st_mode & 0o111) != 0 ? 0o100755 : 0o100644
                let size = UInt64(max(0, st.st_size))
                let ext = itemURL.pathExtension.lowercased()
                let compress = size > 64 && !alreadyCompressedExtensions.contains(ext)
                items.append(PackWorkItem(
                    pathData: Data("\(payloadName)/\(rel)".utf8),
                    kind: .regular(url: itemURL, size: size, extAttrs: perms << 16, shouldCompress: compress)
                ))
            }
        }
        return items
    }

    private struct StoredRegularSpec {
        let url: URL
        let size: UInt64
        let extAttrs: UInt32
        let pathData: Data
    }

    private static func streamStoredRegularFile(
        spec: StoredRegularSpec,
        writer: PackerFDWriter,
        outFD: Int32,
        centralRecords: inout [CentralRecordSpec]
    ) throws {
        let srcFD = Darwin.open(spec.url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard srcFD >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { _ = Darwin.close(srcFD) }

        let chunkCap = 1024 * 1024
        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkCap)
        defer { buf.deallocate() }

        let reserveZip64 = spec.size >= 0xFFFF_FFFF
        try writer.flush()
        let localOffset = writer.offset
        let placeholderHeader = makeLocalHeader(
            spec: LocalHeaderSpec(
                method: 0, crc32: 0, compSize: 0, uncompSize: 0, pathData: spec.pathData
            ),
            forceZip64: reserveZip64
        )
        try writer.writeData(placeholderHeader)

        var crc: uLong = 0
        var actualBytes: UInt64 = 0
        while true {
            let n = Darwin.read(srcFD, buf, chunkCap)
            if n < 0 {
                if errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if n == 0 {
                break
            }
            crc = zlib.crc32(crc, buf, uInt(n))
            try writer.write(UnsafePointer(buf), count: n)
            actualBytes += UInt64(n)
        }
        try writer.flush()
        let finalCRC = UInt32(truncatingIfNeeded: crc)
        let finalizedHeader = makeLocalHeader(
            spec: LocalHeaderSpec(
                method: 0,
                crc32: finalCRC,
                compSize: actualBytes,
                uncompSize: actualBytes,
                pathData: spec.pathData
            ),
            forceZip64: reserveZip64
        )
        guard finalizedHeader.count == placeholderHeader.count else {
            throw PlayCoverError.appCorrupted
        }
        try finalizedHeader.withUnsafeBytes { hraw in
            guard let base = hraw.baseAddress else { return }
            var written = 0
            while written < finalizedHeader.count {
                let n = Darwin.pwrite(
                    outFD,
                    base.advanced(by: written),
                    finalizedHeader.count - written,
                    off_t(localOffset) + off_t(written)
                )
                if n < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                if n == 0 {
                    throw POSIXError(.EIO)
                }
                written += n
            }
        }
        centralRecords.append(CentralRecordSpec(
            method: 0,
            crc32: finalCRC,
            compSize: actualBytes,
            uncompSize: actualBytes,
            localOffset: localOffset,
            externalAttributes: spec.extAttrs,
            pathData: spec.pathData
        ))
    }

    func packIPABack(app: URL) throws -> URL {
        let payload = app.deletingLastPathComponent()
        let name = app.deletingPathExtension().lastPathComponent
        let documentsDir = getDocumentsDirectory()
        try FileManager.default.createDirectory(at: documentsDir, withIntermediateDirectories: true)
        let newIpa = Self.uniqueExportedIPAURL(baseName: name, in: documentsDir)

        let outFD = Darwin.open(newIpa.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o644))
        guard outFD >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var succeeded = false
        defer {
            _ = Darwin.close(outFD)
            if !succeeded {
                try? FileManager.default.removeItem(at: newIpa)
            }
        }

        let writer = PackerFDWriter(fd: outFD)
        let items = try Self.collectPackItems(payloadURL: payload)
        var centralRecords: [CentralRecordSpec] = []
        centralRecords.reserveCapacity(items.count)

        let inMemoryLimit: UInt64 = 32 * 1024 * 1024
        let batchByteLimit: UInt64 = 64 * 1024 * 1024
        var idx = 0

        while idx < items.count {
            let item = items[idx]
            switch item.kind {
            case .directory:
                let localOff = writer.offset
                try writer.writeData(Self.makeLocalHeader(spec: LocalHeaderSpec(
                    method: 0, crc32: 0, compSize: 0, uncompSize: 0, pathData: item.pathData
                )))
                centralRecords.append(CentralRecordSpec(
                    method: 0, crc32: 0, compSize: 0, uncompSize: 0,
                    localOffset: localOff, externalAttributes: (0o040755 as UInt32) << 16, pathData: item.pathData
                ))
                idx += 1

            case .symlink(let targetData):
                let crc = Self.crc32OfData(targetData)
                let len = UInt64(targetData.count)
                let localOff = writer.offset
                try writer.writeData(Self.makeLocalHeader(spec: LocalHeaderSpec(
                    method: 0, crc32: crc, compSize: len, uncompSize: len, pathData: item.pathData
                )))
                try writer.writeData(targetData)
                centralRecords.append(CentralRecordSpec(
                    method: 0, crc32: crc, compSize: len, uncompSize: len,
                    localOffset: localOff, externalAttributes: (0o120777 as UInt32) << 16, pathData: item.pathData
                ))
                idx += 1

            case .regular(let url, let size, let extAttrs, let compress)
                    where !compress || size > inMemoryLimit:
                try Self.streamStoredRegularFile(
                    spec: StoredRegularSpec(
                        url: url,
                        size: size,
                        extAttrs: extAttrs,
                        pathData: item.pathData
                    ),
                    writer: writer,
                    outFD: outFD,
                    centralRecords: &centralRecords
                )
                idx += 1

            case .regular:
                var batchIndices: [Int] = []
                var batchBytes: UInt64 = 0
                while idx < items.count {
                    guard case .regular(_, let size, _, let shouldCompress) = items[idx].kind,
                          shouldCompress, size <= inMemoryLimit else {
                        break
                    }
                    if !batchIndices.isEmpty && (batchBytes + size > batchByteLimit || batchIndices.count >= 128) {
                        break
                    }
                    batchIndices.append(idx)
                    batchBytes += size
                    idx += 1
                }

                let resultsBox = UnsafeMutableBufferPointer<PackedBatchResult>.allocate(
                    capacity: batchIndices.count
                )
                for rIdx in 0..<batchIndices.count {
                    resultsBox.initializeElement(at: rIdx, to: PackedBatchResult())
                }
                defer {
                    resultsBox.deinitialize()
                    resultsBox.deallocate()
                }
                let nextSlot = Atomic<Int>(0)
                let hasErr = Atomic<Bool>(false)
                let firstErr = Mutex<Error?>(nil)
                let ptrHolder = SafeSendableBuffer(ptr: resultsBox.baseAddress)
                let workerCount = min(batchIndices.count, min(12, max(2, ProcessInfo.processInfo.activeProcessorCount)))
                let scratchBytes = max(1, compression_encode_scratch_buffer_size(COMPRESSION_ZLIB))

                DispatchQueue.concurrentPerform(iterations: workerCount) { _ in
                    let scratch = UnsafeMutableRawPointer.allocate(byteCount: scratchBytes, alignment: 64)
                    defer { scratch.deallocate() }
                    while !hasErr.load(ordering: .relaxed) {
                        let slotIdx = nextSlot.wrappingAdd(1, ordering: .relaxed).oldValue
                        if slotIdx >= batchIndices.count {
                            break
                        }
                        let work = items[batchIndices[slotIdx]]
                        guard case .regular(let fileURL, _, _, _) = work.kind else { continue }
                        do {
                            let raw = try Data(contentsOf: fileURL)
                            let crc = Self.crc32OfData(raw)
                            let compressed = Self.encodeRawDeflate(raw, scratch: scratch)
                            var out = PackedBatchResult()
                            out.crc32 = crc
                            out.uncompSize = UInt64(raw.count)
                            if let compressed {
                                out.method = 8
                                out.compData = compressed
                            } else {
                                out.method = 0
                                out.compData = raw
                            }
                            if let base = ptrHolder.ptr {
                                base[slotIdx] = out
                            }
                        } catch {
                            hasErr.store(true, ordering: .relaxed)
                            firstErr.withLock { if $0 == nil { $0 = error } }
                            break
                        }
                    }
                }
                if let err = firstErr.withLock({ $0 }) {
                    throw err
                }
                for (slotIdx, itemIdx) in batchIndices.enumerated() {
                    let work = items[itemIdx]
                    guard case .regular(_, _, let extAttrs, _) = work.kind,
                          let base = ptrHolder.ptr else { continue }
                    let packed = base[slotIdx]
                    let localOff = writer.offset
                    let compLen = UInt64(packed.compData.count)
                    try writer.writeData(Self.makeLocalHeader(spec: LocalHeaderSpec(
                        method: packed.method,
                        crc32: packed.crc32,
                        compSize: compLen,
                        uncompSize: packed.uncompSize,
                        pathData: work.pathData
                    )))
                    try writer.writeData(packed.compData)
                    centralRecords.append(CentralRecordSpec(
                        method: packed.method,
                        crc32: packed.crc32,
                        compSize: compLen,
                        uncompSize: packed.uncompSize,
                        localOffset: localOff,
                        externalAttributes: extAttrs,
                        pathData: work.pathData
                    ))
                }
            }
        }

        let cdOffset = writer.offset
        for rec in centralRecords {
            try writer.writeData(Self.makeCentralHeader(spec: rec))
        }
        let cdSize = writer.offset - cdOffset
        let count64 = UInt64(centralRecords.count)
        let needsZ64 = count64 >= 0xFFFF || cdSize >= 0xFFFF_FFFF || cdOffset >= 0xFFFF_FFFF

        if needsZ64 {
            let z64Offset = writer.offset
            var z64 = Data(capacity: 56)
            Self.appendUInt32LE(&z64, 0x0606_4B50)
            Self.appendUInt64LE(&z64, 44)
            Self.appendUInt16LE(&z64, (3 << 8) | 45)
            Self.appendUInt16LE(&z64, 45)
            Self.appendUInt32LE(&z64, 0)
            Self.appendUInt32LE(&z64, 0)
            Self.appendUInt64LE(&z64, count64)
            Self.appendUInt64LE(&z64, count64)
            Self.appendUInt64LE(&z64, cdSize)
            Self.appendUInt64LE(&z64, cdOffset)
            try writer.writeData(z64)

            var loc = Data(capacity: 20)
            Self.appendUInt32LE(&loc, 0x0706_4B50)
            Self.appendUInt32LE(&loc, 0)
            Self.appendUInt64LE(&loc, z64Offset)
            Self.appendUInt32LE(&loc, 1)
            try writer.writeData(loc)
        }

        var eocd = Data(capacity: 22)
        Self.appendUInt32LE(&eocd, 0x0605_4B50)
        Self.appendUInt16LE(&eocd, 0)
        Self.appendUInt16LE(&eocd, 0)
        Self.appendUInt16LE(&eocd, count64 >= 0xFFFF ? 0xFFFF : UInt16(count64))
        Self.appendUInt16LE(&eocd, count64 >= 0xFFFF ? 0xFFFF : UInt16(count64))
        Self.appendUInt32LE(&eocd, cdSize >= 0xFFFF_FFFF ? 0xFFFF_FFFF : UInt32(cdSize))
        Self.appendUInt32LE(&eocd, cdOffset >= 0xFFFF_FFFF ? 0xFFFF_FFFF : UInt32(cdOffset))
        Self.appendUInt16LE(&eocd, 0)
        try writer.writeData(eocd)
        try writer.flush()

        succeeded = true
        return newIpa
    }

    private struct SafeSendableBuffer<T>: @unchecked Sendable {
        let ptr: UnsafeMutablePointer<T>?
    }

    private func getDocumentsDirectory() -> URL {
        let paths = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)
        let documentsDirectory = paths[0]
        return documentsDirectory
    }

    enum Application {
        case base(BaseApp)
        case store(SourceAppsData)
    }

    static func htmlIndicatesMacOSCompatibility(_ htmlString: String) -> Bool {
        let className = "information-list__item__definition__item__definition"
        let tagPattern = #"<([A-Za-z][A-Za-z0-9]*)\b[^>]*\bclass\s*=\s*"# +
            #"(?:"[^"]*\b\#(className)\b[^"]*"|'[^']*\b\#(className)\b[^']*')[^>]*>"#
        guard let definitionTagPattern = try? Regex(tagPattern).ignoresCase() else {
            return false
        }
        for match in htmlString.matches(of: definitionTagPattern) {
            guard let tagSub = match.output[1].substring else { continue }
            let tagName = String(tagSub)
            let contentStart = match.range.upperBound
            var depth = 1
            var cursor = contentStart
            let tail = htmlString[contentStart...]
            while cursor < htmlString.endIndex, depth > 0 {
                guard let lt = tail[cursor...].firstIndex(of: "<") else {
                    break
                }
                let afterLT = htmlString[lt...]
                if afterLT.starts(with: "</") {
                    if let closeMatch = afterLT.prefixMatch(of: /<\/([A-Za-z][A-Za-z0-9]*)\s*>/),
                       closeMatch.output.1.caseInsensitiveCompare(tagName) == .orderedSame {
                        depth -= 1
                        if depth == 0 {
                            let inner = String(htmlString[contentStart..<lt])
                            let plainText = inner
                                .replacing(/<[^>]+>/, with: " ")
                                .replacingOccurrences(of: "&amp;", with: "&")
                                .replacingOccurrences(of: "&nbsp;", with: " ")
                            if plainText.contains("macOS") {
                                return true
                            }
                            break
                        }
                        cursor = closeMatch.range.upperBound
                        continue
                    }
                } else if !afterLT.starts(with: "<!"),
                          let openMatch = afterLT.prefixMatch(of: /<([A-Za-z][A-Za-z0-9]*)\b[^>]*>/),
                          !afterLT[..<openMatch.range.upperBound].hasSuffix("/>"),
                          openMatch.output.1.caseInsensitiveCompare(tagName) == .orderedSame {
                    depth += 1
                    cursor = openMatch.range.upperBound
                    continue
                }
                cursor = htmlString.index(after: lt)
            }
        }
        return false
    }

    private static let macOSCompatSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 2.0
        cfg.timeoutIntervalForResource = 2.0
        return URLSession(configuration: cfg)
    }()

    private static let macOSCompatCache = Mutex<[String: (appID: Int, supportsMacOS: Bool, cachedAt: Date)]>([:])

    private static func checkMacOSCompatibility(appID: Int) async -> Bool? {
        let urlString = "https://apps.apple.com/us/app/id\(appID)"
        guard let url = URL(string: urlString) else {
            return nil
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 2.0

        do {
            let (data, response) = try await macOSCompatSession.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
                return nil
            }

            guard let htmlString = String(data: data, encoding: .utf8) else {
                return nil
            }
            return htmlIndicatesMacOSCompatibility(htmlString)
        } catch {
            return nil
        }
    }

    static func fetchOfficialMacOSCompatibility(bundleID: String) async -> (appID: Int, supportsMacOS: Bool) {
        guard Shell.isValidBundleIdentifier(bundleID) else {
            return (0, false)
        }
        if let cached = macOSCompatCache.withLock({ $0[bundleID] }),
           Date().timeIntervalSince(cached.cachedAt) < 86_400 {
            return (cached.appID, cached.supportsMacOS)
        }
        var components = URLComponents(string: "https://itunes.apple.com/lookup")
        components?.queryItems = [URLQueryItem(name: "bundleId", value: bundleID)]
        guard let lookupURL = components?.url else {
            return (0, false)
        }
        var lookupReq = URLRequest(url: lookupURL)
        lookupReq.timeoutInterval = 2.0
        guard let (lookupData, lookupResp) = try? await macOSCompatSession.data(for: lookupReq),
              (lookupResp as? HTTPURLResponse)?.statusCode == 200,
              let itunes = try? JSONDecoder().decode(ITunesResponse.self, from: lookupData),
              let appID = itunes.results.first?.trackId, appID > 0 else {
            return (0, false)
        }
        if let supports = await checkMacOSCompatibility(appID: appID) {
            macOSCompatCache.withLock { $0[bundleID] = (appID, supports, Date()) }
            return (appID, supports)
        }
        return (appID, false)
    }

    @MainActor
    func checkOfficialMacOS(
        app: Application,
        alertPresenter: AlertPresenter? = nil,
        installPreferences: InstallPreferences? = nil,
        precheckedResult: (appID: Int, supportsMacOS: Bool)? = nil
    ) async -> Bool {
        let prefs = installPreferences ?? InstallPreferences()
        guard prefs.showAppStorePopup else {
            return false
        }
        let appID: Int
        let supportMacOS: Bool
        if let precheckedResult {
            appID = precheckedResult.appID
            supportMacOS = precheckedResult.supportsMacOS
        } else {
            switch app {
            case .base(let base):
                let fetched = await Self.fetchOfficialMacOSCompatibility(bundleID: base.info.bundleIdentifier)
                appID = fetched.appID
                supportMacOS = fetched.supportsMacOS
            case .store(let store):
                let appLookup = store.itunesLookup
                let stringArray = appLookup.components(separatedBy: CharacterSet.decimalDigits.inverted)
                let resolvedID = Int(stringArray.last ?? "0") ?? 0
                guard resolvedID > 0 else {
                    return false
                }
                appID = resolvedID
                supportMacOS = await Self.checkMacOSCompatibility(appID: resolvedID) ?? false
            }
        }
        if supportMacOS {
            let presenter = alertPresenter ?? AlertPresenter()
            let response = await presenter.present(
                PlayCoverAlertRequest(
                    title: NSLocalizedString("alert.appstore", comment: ""),
                    message: String(format: NSLocalizedString("macos.version", comment: "")),
                    style: .informational,
                    buttons: [
                        PlayCoverAlertButton(title: NSLocalizedString("alert.install.anyway", comment: "")),
                        PlayCoverAlertButton(title: NSLocalizedString("alert.open.appstore", comment: "")),
                        PlayCoverAlertButton(title: NSLocalizedString("button.Cancel", comment: ""), isCancel: true)
                    ],
                    suppressionTitle: NSLocalizedString("alert.supression", comment: "String"),
                    defaultCancelIndex: 2
                )
            )
            switch response.buttonIndex {
            case 0:
                if response.suppressionChecked {
                    prefs.showAppStorePopup = false
                }
                return false
            case 1:
                if appID != 0 {
                    guard let urlApp = URL(string: "itms-apps://apps.apple.com/app/id\(appID)") else {
                        return true
                    }
                    _ = NSWorkspace.shared.open(urlApp)
                }
                return true
            default:
                return true
            }
        }
        return false
    }
}
