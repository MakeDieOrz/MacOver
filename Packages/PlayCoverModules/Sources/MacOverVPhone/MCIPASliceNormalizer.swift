//
//  MCIPASliceNormalizer.swift
//  MacOverVPhone
//

import Compression
import Darwin
import Foundation
import PlayCoverCore
import Synchronization
import zlib

public struct MCPreparedIPA: Sendable {
    public let url: URL
    public let temporaryDirectoryURL: URL?
    public let thinnedBinaries: [String]
    public let removedWatchEntries: [String]
    public let savedBytes: Int64

    public init(
        url: URL,
        temporaryDirectoryURL: URL?,
        thinnedBinaries: [String],
        removedWatchEntries: [String],
        savedBytes: Int64
    ) {
        self.url = url
        self.temporaryDirectoryURL = temporaryDirectoryURL
        self.thinnedBinaries = thinnedBinaries
        self.removedWatchEntries = removedWatchEntries
        self.savedBytes = savedBytes
    }

    public func cleanup() {
        guard let temporaryDirectoryURL else { return }
        try? FileManager.default.removeItem(at: temporaryDirectoryURL)
    }
}

/// Inspects an `.ipa` archive for multi-arch Fat / non-64-bit / non-`arm64` Mach-O binaries
/// and surgically produces a temporary `arm64`-only `.ipa` compatible with `vphoned`'s re-signer.
public enum MCIPASliceNormalizer {
    private static let fatMagic: UInt32 = 0xCAFE_BABE
    private static let fatMagic64: UInt32 = 0xCAFE_BABF
    private static let mhMagic: UInt32 = 0xFEED_FACE
    private static let mhCigam: UInt32 = 0xCEFA_EDFE
    private static let mhMagic64: UInt32 = 0xFEED_FACF
    private static let mhCigam64: UInt32 = 0xCFFA_EDFE
    private static let cpuTypeARM64: UInt32 = 0x0100_000C
    private static let cpuSubtypeMask: UInt32 = 0x00FF_FFFF
    private static let cpuSubtypeARM64E: UInt32 = 0x0000_0002
    private static let maxInflatedEntryBytes: UInt64 = 2 * 1024 * 1024 * 1024
    private static let maxTotalExtractedBytes: UInt64 = 4 * 1024 * 1024 * 1024

    private static let ignoredExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "heic", "svg", "pdf", "mp3", "mp4", "wav", "m4a",
        "mov", "json", "plist", "strings", "stringsdict", "nib", "storyboardc", "car", "ttf",
        "otf", "woff", "woff2", "html", "htm", "css", "js", "txt", "md", "xml", "yaml", "yml",
        "csv", "db", "sqlite", "sql", "pem", "cer", "der", "crt", "mobileprovision", "mom",
        "momd", "omo", "metallib", "zip", "gz", "tar", "pak", "dat", "cfg", "ini", "log",
        "lproj", "xcassets", "proto", "glsl", "lua", "py", "sh", "rb", "swiftmodule",
        "swiftdoc", "h", "m", "mm", "c", "cpp", "modulemap", "backup",
        "bytes", "ab", "wem", "bnk", "ress", "resource", "unity3d", "assets",
        "uasset", "uexp", "ubulk", "usm", "acb", "awb", "pck", "ktx", "astc", "pvr",
        "caf", "ogg", "bin", "shader", "mat", "prefab", "anim"
    ]

    struct FatSlice: Equatable, Sendable {
        let cpuType: UInt32
        let cpuSubtype: UInt32
        let offset: UInt64
        let size: UInt64
    }

    enum MachOHeaderDisposition: Equatable, Sendable {
        case notMachO
        case compatible64BitARM64
        case needsThinningToARM64(FatSlice)
        case incompatibleNoARM64(String)
    }

    // MARK: - Public Entry Points

    public struct AnalyzedIPA: Sendable {
        let ipaURL: URL
        let entries: [ZipEntry]
        let analysis: ArchiveAnalysis
        var needsNormalization: Bool {
            !analysis.targetsToThin.isEmpty || !analysis.watchPrefixesToStrip.isEmpty
        }
    }

    public static func analyze(ipaURL: URL) throws -> AnalyzedIPA {
        let reader = try ZipArchiveReader(url: ipaURL)
        let options = ZipReadOptions(rejectSymlinkEntries: true, validatePaths: true)
        guard let entries = try? reader.readCentralDirectory(options: options), !entries.isEmpty else {
            return AnalyzedIPA(
                ipaURL: ipaURL,
                entries: [],
                analysis: ArchiveAnalysis(targetsToThin: [], watchPrefixesToStrip: [])
            )
        }
        let analysis = try analyzeArchiveEntries(entries, reader: reader)
        return AnalyzedIPA(ipaURL: ipaURL, entries: entries, analysis: analysis)
    }

    public static func materialize(from analyzed: AnalyzedIPA) throws -> MCPreparedIPA {
        guard analyzed.needsNormalization else {
            return passthrough(analyzed.ipaURL)
        }
        let reader = try ZipArchiveReader(url: analyzed.ipaURL)
        return try materializeNormalizedIPA(
            from: analyzed.ipaURL,
            reader: reader,
            allEntries: analyzed.entries,
            analysis: analyzed.analysis
        )
    }

    public static func prepareInstallableIPA(from ipaURL: URL) throws -> MCPreparedIPA {
        let analyzed = try analyze(ipaURL: ipaURL)
        return try materialize(from: analyzed)
    }

    // MARK: - Mach-O Inspection

    static func inspectMachOHeader(_ prefix: Data, totalFileSize: UInt64) -> MachOHeaderDisposition {
        guard prefix.count >= 16 else { return .notMachO }
        let magicBE = readUInt32BE(prefix, at: 0)
        let magicLE = readUInt32LE(prefix, at: 0)

        if magicBE == fatMagic || magicBE == fatMagic64 {
            return inspectFatHeader(
                prefix,
                isFat64: magicBE == fatMagic64,
                totalFileSize: totalFileSize
            )
        }
        if magicLE == mhMagic64 {
            let cpuType = readUInt32LE(prefix, at: 4)
            if cpuType == cpuTypeARM64 {
                return .compatible64BitARM64
            }
            return .incompatibleNoARM64("64-bit cpu=\(String(format: "0x%x", cpuType)), expected arm64")
        }
        if magicLE == mhMagic || magicLE == mhCigam || magicLE == mhCigam64 {
            return .incompatibleNoARM64("32-bit or non-arm64 Mach-O")
        }
        return .notMachO
    }

    private static func inspectFatHeader(
        _ prefix: Data,
        isFat64: Bool,
        totalFileSize: UInt64
    ) -> MachOHeaderDisposition {
        let nfat = readUInt32BE(prefix, at: 4)
        guard nfat >= 1, nfat <= 20 else { return .notMachO }

        let entrySize = isFat64 ? 32 : 20
        var slices: [FatSlice] = []
        slices.reserveCapacity(Int(nfat))

        for index in 0..<Int(nfat) {
            let base = 8 + index * entrySize
            guard base + entrySize <= prefix.count else { break }
            let cpu = readUInt32BE(prefix, at: base)
            let sub = readUInt32BE(prefix, at: base + 4)
            let offset: UInt64 = isFat64
                ? readUInt64BE(prefix, at: base + 8)
                : UInt64(readUInt32BE(prefix, at: base + 8))
            let size: UInt64 = isFat64
                ? readUInt64BE(prefix, at: base + 16)
                : UInt64(readUInt32BE(prefix, at: base + 12))
            let (sliceEnd, overflow) = offset.addingReportingOverflow(size)
            guard !overflow, size >= 32, offset <= totalFileSize, sliceEnd <= totalFileSize else {
                return .notMachO
            }
            slices.append(FatSlice(cpuType: cpu, cpuSubtype: sub, offset: offset, size: size))
        }
        guard !slices.isEmpty else { return .notMachO }
        if slices.allSatisfy({ $0.cpuType == cpuTypeARM64 }) {
            return .compatible64BitARM64
        }

        let arm64Slices = slices.filter { $0.cpuType == cpuTypeARM64 }
        if let preferred = arm64Slices.first(where: { ($0.cpuSubtype & cpuSubtypeMask) != cpuSubtypeARM64E })
            ?? arm64Slices.first {
            return .needsThinningToARM64(preferred)
        }
        return .incompatibleNoARM64("universal binary lacks arm64 slice")
    }

    // MARK: - Archive Analysis & Surgical Rewriting

    struct ArchiveAnalysis: Sendable {
        let targetsToThin: [(entryIndex: Int, entry: ZipEntry, slice: FatSlice)]
        let watchPrefixesToStrip: Set<String>
    }

    private struct SendableMutablePtr<T>: @unchecked Sendable {
        let ptr: UnsafeMutablePointer<T>
    }

    private static func passthrough(_ ipaURL: URL) -> MCPreparedIPA {
        MCPreparedIPA(
            url: ipaURL,
            temporaryDirectoryURL: nil,
            thinnedBinaries: [],
            removedWatchEntries: [],
            savedBytes: 0
        )
    }

    private static func analyzeArchiveEntries(
        _ entries: [ZipEntry],
        reader: ZipArchiveReader
    ) throws -> ArchiveAnalysis {
        let candidateIndices = entries.indices.filter { isCandidateMachOEntry(entries[$0]) }
        guard !candidateIndices.isEmpty else {
            return ArchiveAnalysis(targetsToThin: [], watchPrefixesToStrip: [])
        }

        let count = candidateIndices.count
        let rawResults = UnsafeMutablePointer<MachOHeaderDisposition?>.allocate(capacity: count)
        rawResults.initialize(repeating: nil, count: count)
        defer {
            rawResults.deinitialize(count: count)
            rawResults.deallocate()
        }
        let resultPtr = SendableMutablePtr(ptr: rawResults)

        let inspectCandidate: @Sendable (Int) -> Void = { slotIdx in
            let entry = entries[candidateIndices[slotIdx]]
            guard let prefix = reader.extractPrefix(for: entry, maxBytes: 4096) else {
                resultPtr.ptr[slotIdx] = .notMachO
                return
            }
            resultPtr.ptr[slotIdx] = inspectMachOHeader(prefix, totalFileSize: entry.uncompressedSize)
        }

        if count > 1 {
            DispatchQueue.concurrentPerform(iterations: count, execute: inspectCandidate)
        } else {
            inspectCandidate(0)
        }

        var targetsToThin: [(entryIndex: Int, entry: ZipEntry, slice: FatSlice)] = []
        var watchPrefixes: Set<String> = []

        for (slotIdx, entryIdx) in candidateIndices.enumerated() {
            let entry = entries[entryIdx]
            switch rawResults[slotIdx] ?? .notMachO {
            case .notMachO, .compatible64BitARM64:
                break
            case let .needsThinningToARM64(slice):
                if isWatchBinaryPath(entry.path), let prefixDir = watchBundleDirectory(for: entry.path) {
                    watchPrefixes.insert(prefixDir)
                } else {
                    targetsToThin.append((entryIdx, entry, slice))
                }
            case let .incompatibleNoARM64(reason):
                if isWatchBinaryPath(entry.path), let prefixDir = watchBundleDirectory(for: entry.path) {
                    watchPrefixes.insert(prefixDir)
                } else {
                    throw MCRuntimeError.invalidArguments(
                        "IPA contains unsupported binary '\(entry.path)' (\(reason))."
                    )
                }
            }
        }
        return ArchiveAnalysis(targetsToThin: targetsToThin, watchPrefixesToStrip: watchPrefixes)
    }

    private static func isCandidateMachOEntry(_ entry: ZipEntry) -> Bool {
        guard entry.path.hasPrefix("Payload/"),
              !entry.path.hasSuffix("/"),
              entry.uncompressedSize >= 32,
              !entry.path.contains("/_CodeSignature/"),
              (entry.posixMode & 0o170000) != 0o120000 else {
            return false
        }
        let ext = URL(fileURLWithPath: entry.path).pathExtension.lowercased()
        return ext.isEmpty || !ignoredExtensions.contains(ext)
    }

    private static func isWatchBinaryPath(_ path: String) -> Bool {
        path.contains(".app/Watch/")
    }

    private static func watchBundleDirectory(for path: String) -> String? {
        guard let range = path.range(of: ".app/Watch/") else { return nil }
        return String(path[..<range.upperBound])
    }

    private struct ThinnedEntryPayload: Sendable {
        let compressionMethod: UInt16
        let crc32: UInt32
        let compressedSize: UInt64
        let uncompressedSize: UInt64
        let inMemoryData: Data?
        let fileURL: URL?
    }

    private static func validateSafeEntryPath(_ entryPath: String) throws {
        do {
            _ = try ZipPathSafety.sanitizedRelativeComponents(for: entryPath)
        } catch let err as ZipArchiveError {
            throw MCRuntimeError.invalidArguments(err.localizedDescription)
        }
    }

    private static func madeByAttribute(for entry: ZipEntry, externalAttributes: UInt32) -> UInt16 {
        let hasUnix = (externalAttributes >> 16) != 0
        let hostOS = entry.versionMadeBy >> 8
        if hostOS == 3 || hostOS == 19 || !hasUnix {
            return entry.versionMadeBy
        }
        return UInt16((3 << 8) | Int(entry.versionMadeBy & 0xFF))
    }

    private static func materializeNormalizedIPA(
        from ipaURL: URL,
        reader: ZipArchiveReader,
        allEntries: [ZipEntry],
        analysis: ArchiveAnalysis
    ) throws -> MCPreparedIPA {
        let fileManager = FileManager.default
        let tempDir = fileManager.temporaryDirectory
            .appendingPathComponent("macover-ipa-thin-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(
            at: tempDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        do {
            var totalExtractedBytes: UInt64 = 0
            var savedBytes: Int64 = 0

            for target in analysis.targetsToThin {
                try validateSafeEntryPath(target.entry.path)
                let (nextTotal, totalOverflow) = totalExtractedBytes.addingReportingOverflow(
                    target.entry.uncompressedSize
                )
                guard !totalOverflow, nextTotal <= maxTotalExtractedBytes else {
                    throw MCRuntimeError.invalidArguments("IPA extraction exceeded total safety size limit.")
                }
                totalExtractedBytes = nextTotal
                if target.entry.uncompressedSize >= target.slice.size {
                    let diff = target.entry.uncompressedSize - target.slice.size
                    savedBytes += Int64(min(diff, UInt64(Int64.max)))
                }
            }

            var thinnedByIndex: [Int: ThinnedEntryPayload] = [:]
            if !analysis.targetsToThin.isEmpty {
                let targetCount = analysis.targetsToThin.count
                let rawResults = UnsafeMutablePointer<Result<ThinnedEntryPayload, Error>?>.allocate(
                    capacity: targetCount
                )
                rawResults.initialize(repeating: nil, count: targetCount)
                defer {
                    rawResults.deinitialize(count: targetCount)
                    rawResults.deallocate()
                }
                let resultPtr = SendableMutablePtr(ptr: rawResults)
                let targets = analysis.targetsToThin
                let inMemoryBudgetBytes: UInt64 = 64 * 1024 * 1024
                let inMemoryReserved = Mutex<UInt64>(0)

                let thinWorker: @Sendable (Int) -> Void = { idx in
                    if Task.isCancelled {
                        resultPtr.ptr[idx] = .failure(CancellationError())
                        return
                    }
                    let target = targets[idx]
                    do {
                        let estimated = target.slice.size
                        let shouldSpill: Bool = inMemoryReserved.withLock { total in
                            if estimated > 16_777_216 || total + estimated > inMemoryBudgetBytes {
                                return true
                            }
                            total += estimated
                            return false
                        }
                        let spillURL = shouldSpill
                            ? tempDir.appendingPathComponent("thinned-\(idx).bin")
                            : nil
                        let payload = try extractAndCompressARM64Slice(
                            entry: target.entry,
                            slice: target.slice,
                            reader: reader,
                            spillFileURL: spillURL
                        )
                        resultPtr.ptr[idx] = .success(payload)
                    } catch {
                        resultPtr.ptr[idx] = .failure(error)
                    }
                }

                if targetCount > 1 {
                    DispatchQueue.concurrentPerform(iterations: targetCount, execute: thinWorker)
                } else {
                    thinWorker(0)
                }

                for idx in 0..<targetCount {
                    guard let res = rawResults[idx] else { continue }
                    thinnedByIndex[targets[idx].entryIndex] = try res.get()
                }
            }

            let outputIPAURL = tempDir.appendingPathComponent(ipaURL.lastPathComponent)
            let outFD = Darwin.open(
                outputIPAURL.path,
                O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC,
                0o600
            )
            guard outFD >= 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            var outClosed = false
            defer {
                if !outClosed {
                    _ = Darwin.close(outFD)
                }
            }

            let writer = ZipArchiveWriter(fd: outFD)
            var removedWatchEntries: [String] = []
            let copyCap = 1_048_576
            let copyBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: copyCap)
            defer { copyBuffer.deallocate() }

            for (entryIndex, entry) in allEntries.enumerated() {
                try Task.checkCancellation()
                if !analysis.watchPrefixesToStrip.isEmpty,
                   analysis.watchPrefixesToStrip.contains(where: { entry.path.hasPrefix($0) }) {
                    removedWatchEntries.append(entry.path)
                    continue
                }

                let cleanFlag = entry.generalPurposeFlag & ~UInt16(0x0008)

                if let thinned = thinnedByIndex.removeValue(forKey: entryIndex) {
                    let verNeeded = thinned.compressionMethod == 8
                        ? max(entry.versionNeeded, 20)
                        : entry.versionNeeded
                    let rawPerms = entry.posixMode & 0o777
                    let finalExtAttrs = rawPerms == 0
                        ? (UInt32(0o100755) << 16) | (entry.externalAttributes & 0xFFFF)
                        : entry.externalAttributes
                    let rec = ZipCentralRecord(
                        versionMadeBy: madeByAttribute(for: entry, externalAttributes: finalExtAttrs),
                        versionNeeded: verNeeded,
                        generalPurposeFlag: cleanFlag,
                        compressionMethod: thinned.compressionMethod,
                        modTime: entry.modTime,
                        modDate: entry.modDate,
                        crc32: thinned.crc32,
                        compressedSize: thinned.compressedSize,
                        uncompressedSize: thinned.uncompressedSize,
                        localHeaderOffset: writer.bytesWritten,
                        externalAttributes: finalExtAttrs,
                        pathData: entry.pathData
                    )
                    _ = try writer.writeLocalHeader(for: rec)
                    if let mem = thinned.inMemoryData {
                        try writer.write(mem)
                    } else if let fileURL = thinned.fileURL {
                        try copyFromFile(at: fileURL, into: writer, buffer: copyBuffer, capacity: copyCap)
                        try? fileManager.removeItem(at: fileURL)
                    }
                    writer.appendRecord(rec)
                } else {
                    let dataOffset: UInt64
                    do {
                        dataOffset = try reader.resolveDataOffset(for: entry)
                    } catch {
                        throw MCRuntimeError.invalidArguments("Corrupt local ZIP header for '\(entry.path)'.")
                    }
                    let verNeeded = entry.compressionMethod == 8
                        ? max(entry.versionNeeded, 20)
                        : entry.versionNeeded
                    let rec = ZipCentralRecord(
                        versionMadeBy: madeByAttribute(for: entry, externalAttributes: entry.externalAttributes),
                        versionNeeded: verNeeded,
                        generalPurposeFlag: cleanFlag,
                        compressionMethod: entry.compressionMethod,
                        modTime: entry.modTime,
                        modDate: entry.modDate,
                        crc32: entry.crc32,
                        compressedSize: entry.compressedSize,
                        uncompressedSize: entry.uncompressedSize,
                        localHeaderOffset: writer.bytesWritten,
                        externalAttributes: entry.externalAttributes,
                        pathData: entry.pathData
                    )
                    _ = try writer.writeLocalHeader(for: rec)
                    try copyReaderBytes(
                        reader: reader,
                        slice: (offset: dataOffset, count: entry.compressedSize),
                        into: writer,
                        buffer: copyBuffer,
                        capacity: copyCap
                    )
                    writer.appendRecord(rec)
                }
            }

            try writer.finish()

            if Darwin.close(outFD) != 0 {
                let err = errno
                outClosed = true
                throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
            }
            outClosed = true

            return MCPreparedIPA(
                url: outputIPAURL,
                temporaryDirectoryURL: tempDir,
                thinnedBinaries: analysis.targetsToThin.map(\.entry.path),
                removedWatchEntries: removedWatchEntries,
                savedBytes: savedBytes
            )
        } catch {
            try? fileManager.removeItem(at: tempDir)
            throw error
        }
    }

    private static func extractAndCompressARM64Slice(
        entry: ZipEntry,
        slice: FatSlice,
        reader: ZipArchiveReader,
        spillFileURL: URL?
    ) throws -> ThinnedEntryPayload {
        let dataOffset: UInt64
        do {
            dataOffset = try reader.resolveDataOffset(for: entry)
        } catch {
            throw MCRuntimeError.invalidArguments("Corrupt local ZIP header for '\(entry.path)'.")
        }
        guard slice.size >= 32 else {
            throw MCRuntimeError.invalidArguments("Invalid arm64 slice size in '\(entry.path)'.")
        }

        let sliceStart = slice.offset
        let sliceEnd = slice.offset + slice.size

        let dummyEnc = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        defer { dummyEnc.deallocate() }
        var enc = compression_stream(
            dst_ptr: dummyEnc,
            dst_size: 0,
            src_ptr: dummyEnc,
            src_size: 0,
            state: nil
        )
        guard compression_stream_init(&enc, COMPRESSION_STREAM_ENCODE, COMPRESSION_ZLIB)
            != COMPRESSION_STATUS_ERROR else {
            throw MCRuntimeError.invalidArguments("Failed to initialize zlib compressor for '\(entry.path)'.")
        }
        defer { compression_stream_destroy(&enc) }

        var spillFD: Int32 = -1
        if let spillFileURL {
            spillFD = Darwin.open(
                spillFileURL.path,
                O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC,
                0o600
            )
            guard spillFD >= 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        defer {
            if spillFD >= 0 {
                _ = Darwin.close(spillFD)
            }
        }

        var memCompressed = Data()
        if spillFD < 0 {
            memCompressed.reserveCapacity(Int(min(slice.size, 8 * 1024 * 1024)))
        }

        let outBufSize = 262_144
        let outBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: outBufSize)
        defer { outBuf.deallocate() }

        var runningCRC: UInt32 = 0
        var totalCompressed: UInt64 = 0
        var uncompressedOffset: UInt64 = 0
        var verifiedMagic = false
        var headerBytes: [UInt8] = []
        headerBytes.reserveCapacity(4)

        func feedSliceChunk(_ ptr: UnsafePointer<UInt8>, count: Int) throws {
            guard count > 0 else { return }
            let chunkStart = uncompressedOffset
            let chunkEnd = chunkStart + UInt64(count)
            uncompressedOffset = chunkEnd

            guard chunkEnd > sliceStart && chunkStart < sliceEnd else { return }
            let takeStart = chunkStart < sliceStart ? Int(sliceStart - chunkStart) : 0
            let takeEnd = chunkEnd > sliceEnd ? Int(sliceEnd - chunkStart) : count
            let takeLen = takeEnd - takeStart
            guard takeLen > 0 else { return }
            let slicePtr = ptr.advanced(by: takeStart)

            if !verifiedMagic {
                let needed = 4 - headerBytes.count
                let copyHeaderCount = min(needed, takeLen)
                for i in 0..<copyHeaderCount {
                    headerBytes.append(slicePtr[i])
                }
                if headerBytes.count == 4 {
                    let magic = UInt32(headerBytes[0])
                        | (UInt32(headerBytes[1]) << 8)
                        | (UInt32(headerBytes[2]) << 16)
                        | (UInt32(headerBytes[3]) << 24)
                    guard magic == mhMagic64 else {
                        throw MCRuntimeError.invalidArguments("Extracted arm64 slice is not 64-bit Mach-O.")
                    }
                    verifiedMagic = true
                }
            }

            runningCRC = ZipBinaryIO.crc32Update(runningCRC, ptr: slicePtr, count: takeLen)
            try pumpCompressionEncode(
                stream: &enc,
                input: slicePtr,
                inputLen: takeLen,
                flags: 0,
                outBuf: outBuf,
                outBufSize: outBufSize,
                spillFD: spillFD,
                memCompressed: &memCompressed,
                totalCompressed: &totalCompressed
            )
        }

        if entry.compressionMethod == 0 {
            guard entry.compressedSize <= maxInflatedEntryBytes,
                  sliceStart + slice.size <= entry.compressedSize else {
                throw MCRuntimeError.invalidArguments("ZIP entry '\(entry.path)' exceeds size limit.")
            }
            let bufSize = 524_288
            let readBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: bufSize)
            defer { readBuf.deallocate() }
            uncompressedOffset = sliceStart
            var remaining = slice.size
            var curOff = dataOffset + sliceStart
            while remaining > 0 {
                let want = Int(min(remaining, UInt64(bufSize)))
                let n = try reader.readPartial(into: readBuf, maxCount: want, offset: curOff)
                guard n > 0 else {
                    throw MCRuntimeError.invalidArguments("Unexpected EOF reading stored ZIP entry.")
                }
                try feedSliceChunk(readBuf, count: n)
                remaining -= UInt64(n)
                curOff += UInt64(n)
            }
        } else if entry.compressionMethod == 8 {
            do {
                try reader.streamExtract(entry: entry, maxOutputBytes: maxInflatedEntryBytes) { ptr, count in
                    try feedSliceChunk(ptr, count: count)
                    return uncompressedOffset < sliceEnd
                }
            } catch let err as ZipArchiveError {
                throw MCRuntimeError.invalidArguments(err.localizedDescription)
            }
        } else {
            throw MCRuntimeError.invalidArguments(
                "Unsupported ZIP compression method \(entry.compressionMethod) for '\(entry.path)'."
            )
        }

        guard verifiedMagic, uncompressedOffset >= sliceEnd else {
            throw MCRuntimeError.invalidArguments("Extracted arm64 slice in '\(entry.path)' was truncated.")
        }

        var emptyByte: UInt8 = 0
        try withUnsafePointer(to: &emptyByte) { emptyPtr in
            try pumpCompressionEncode(
                stream: &enc,
                input: emptyPtr,
                inputLen: 0,
                flags: Int32(COMPRESSION_STREAM_FINALIZE.rawValue),
                outBuf: outBuf,
                outBufSize: outBufSize,
                spillFD: spillFD,
                memCompressed: &memCompressed,
                totalCompressed: &totalCompressed
            )
        }

        return ThinnedEntryPayload(
            compressionMethod: 8,
            crc32: UInt32(truncatingIfNeeded: runningCRC),
            compressedSize: totalCompressed,
            uncompressedSize: slice.size,
            inMemoryData: spillFD < 0 ? memCompressed : nil,
            fileURL: spillFD < 0 ? nil : spillFileURL
        )
    }

    // swiftlint:disable:next function_parameter_count
    private static func pumpCompressionEncode(
        stream: inout compression_stream,
        input: UnsafePointer<UInt8>,
        inputLen: Int,
        flags: Int32,
        outBuf: UnsafeMutablePointer<UInt8>,
        outBufSize: Int,
        spillFD: Int32,
        memCompressed: inout Data,
        totalCompressed: inout UInt64
    ) throws {
        stream.src_ptr = input
        stream.src_size = inputLen

        while true {
            stream.dst_ptr = outBuf
            stream.dst_size = outBufSize
            let status = compression_stream_process(&stream, flags)
            if status == COMPRESSION_STATUS_ERROR {
                throw MCRuntimeError.invalidArguments("Compression deflate failed while thinning Mach-O slice.")
            }
            let produced = outBufSize - stream.dst_size
            if produced > 0 {
                if spillFD >= 0 {
                    var written = 0
                    while written < produced {
                        let n = Darwin.write(spillFD, outBuf.advanced(by: written), produced - written)
                        if n < 0 {
                            if errno == EINTR { continue }
                            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                        }
                        if n == 0 { throw POSIXError(.EIO) }
                        written += n
                    }
                } else {
                    memCompressed.append(outBuf, count: produced)
                }
                totalCompressed += UInt64(produced)
            }
            if flags != 0 && status == COMPRESSION_STATUS_END {
                break
            }
            if flags == 0 && stream.src_size == 0 && produced < outBufSize {
                break
            }
            if produced == 0 && stream.src_size == 0 && flags == 0 {
                break
            }
        }
    }

    private static func copyFromFile(
        at url: URL,
        into writer: ZipArchiveWriter,
        buffer: UnsafeMutablePointer<UInt8>,
        capacity: Int
    ) throws {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { _ = Darwin.close(fd) }
        while true {
            let n = Darwin.read(fd, buffer, capacity)
            if n < 0 {
                if errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if n == 0 { break }
            try writer.write(UnsafePointer(buffer), count: n)
        }
    }

    private static func copyReaderBytes(
        reader: ZipArchiveReader,
        slice: (offset: UInt64, count: UInt64),
        into writer: ZipArchiveWriter,
        buffer: UnsafeMutablePointer<UInt8>,
        capacity: Int
    ) throws {
        var remaining = slice.count
        var curOffset = slice.offset
        while remaining > 0 {
            let want = Int(min(remaining, UInt64(capacity)))
            let n = try reader.readPartial(into: buffer, maxCount: want, offset: curOffset)
            guard n > 0 else {
                throw MCRuntimeError.invalidArguments("Unexpected EOF copying ZIP entry payload.")
            }
            try writer.write(UnsafePointer(buffer), count: n)
            remaining -= UInt64(n)
            curOffset += UInt64(n)
        }
    }

    static func validatedStageURL(forEntryPath entryPath: String, in stageDir: URL) throws -> URL {
        guard !entryPath.isEmpty,
              !entryPath.hasPrefix("/"),
              !entryPath.contains("\\"),
              !entryPath.contains("\0") else {
            throw MCRuntimeError.invalidArguments("Unsafe ZIP entry path '\(entryPath)'.")
        }
        let segments = entryPath.split(separator: "/", omittingEmptySubsequences: false)
        guard !segments.contains(".."), !segments.contains(".") else {
            throw MCRuntimeError.invalidArguments("ZIP entry path traversal rejected: '\(entryPath)'.")
        }
        let canonicalStage = stageDir.standardizedFileURL.resolvingSymlinksInPath()
        let stagePrefix = canonicalStage.path.hasSuffix("/") ? canonicalStage.path : canonicalStage.path + "/"
        var candidate = canonicalStage
        for segment in segments where !segment.isEmpty {
            candidate.appendPathComponent(String(segment))
        }
        let canonicalCandidate = candidate.standardizedFileURL.resolvingSymlinksInPath()
        guard canonicalCandidate.path.hasPrefix(stagePrefix) else {
            throw MCRuntimeError.invalidArguments("ZIP entry escapes staging directory: '\(entryPath)'.")
        }
        return canonicalCandidate
    }

    private static func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        ZipBinaryIO.u32(data, at: offset)
    }

    private static func readUInt32BE(_ data: Data, at offset: Int) -> UInt32 {
        (UInt32(data[offset]) << 24)
            | (UInt32(data[offset + 1]) << 16)
            | (UInt32(data[offset + 2]) << 8)
            | UInt32(data[offset + 3])
    }

    private static func readUInt64BE(_ data: Data, at offset: Int) -> UInt64 {
        (UInt64(readUInt32BE(data, at: offset)) << 32) | UInt64(readUInt32BE(data, at: offset + 4))
    }
}

private extension UInt64 {
    func checkedSubtract(_ rhs: UInt64) -> UInt64? {
        self >= rhs ? self - rhs : nil
    }
}
