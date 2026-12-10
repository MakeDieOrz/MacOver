//
//  MCIPASliceNormalizer.swift
//  MacOverVPhone
//

import Compression
import Darwin
import Foundation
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

    struct ZipEntry: Sendable {
        let path: String
        let pathData: Data
        let versionMadeBy: UInt16
        let versionNeeded: UInt16
        let generalPurposeFlag: UInt16
        let compressionMethod: UInt16
        let modTime: UInt16
        let modDate: UInt16
        let crc32: UInt32
        let compressedSize: UInt64
        let uncompressedSize: UInt64
        let externalAttributes: UInt32
        let localHeaderOffset: UInt64
        let posixMode: UInt16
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
        let attrs = try FileManager.default.attributesOfItem(atPath: ipaURL.path)
        let fileSize = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        guard fileSize >= 22 else {
            return AnalyzedIPA(
                ipaURL: ipaURL,
                entries: [],
                analysis: ArchiveAnalysis(targetsToThin: [], watchPrefixesToStrip: [])
            )
        }

        let handle = try FileHandle(forReadingFrom: ipaURL)
        defer { try? handle.close() }

        guard let entries = readZipEntries(from: handle, fileSize: fileSize), !entries.isEmpty else {
            return AnalyzedIPA(
                ipaURL: ipaURL,
                entries: [],
                analysis: ArchiveAnalysis(targetsToThin: [], watchPrefixesToStrip: [])
            )
        }
        let analysis = try analyzeArchiveEntries(entries, handle: handle)
        return AnalyzedIPA(ipaURL: ipaURL, entries: entries, analysis: analysis)
    }

    public static func materialize(from analyzed: AnalyzedIPA) throws -> MCPreparedIPA {
        guard analyzed.needsNormalization else {
            return passthrough(analyzed.ipaURL)
        }
        let handle = try FileHandle(forReadingFrom: analyzed.ipaURL)
        defer { try? handle.close() }
        return try materializeNormalizedIPA(
            from: analyzed.ipaURL,
            sourceHandle: handle,
            allEntries: analyzed.entries,
            analysis: analyzed.analysis
        )
    }

    public static func prepareInstallableIPA(from ipaURL: URL) throws -> MCPreparedIPA {
        let analyzed = try analyze(ipaURL: ipaURL)
        return try materialize(from: analyzed)
    }

    public static func thinFatBinaryData(
        _ data: Data,
        displayPath: String = "binary"
    ) throws -> (data: Data, wasThinned: Bool) {
        switch inspectMachOHeader(data, totalFileSize: UInt64(data.count)) {
        case .notMachO, .compatible64BitARM64:
            return (data, false)
        case let .needsThinningToARM64(slice):
            let (endU64, endOverflow) = slice.offset.addingReportingOverflow(slice.size)
            guard !endOverflow,
                  let start = Int(exactly: slice.offset),
                  let end = Int(exactly: endU64),
                  start >= 0,
                  end <= data.count,
                  slice.size >= 32 else {
                throw MCRuntimeError.invalidArguments("Corrupt Fat arm64 slice bounds in \(displayPath).")
            }
            let sliceData = Data(data[start..<end])
            guard readUInt32LE(sliceData, at: 0) == mhMagic64 else {
                throw MCRuntimeError.invalidArguments("Extracted slice in \(displayPath) is not 64-bit Mach-O.")
            }
            return (sliceData, true)
        case let .incompatibleNoARM64(reason):
            throw MCRuntimeError.invalidArguments(
                "Binary '\(displayPath)' cannot run in vphone (\(reason))."
            )
        }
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
        handle: FileHandle
    ) throws -> ArchiveAnalysis {
        let candidateIndices = entries.indices.filter { isCandidateMachOEntry(entries[$0]) }
        guard !candidateIndices.isEmpty else {
            return ArchiveAnalysis(targetsToThin: [], watchPrefixesToStrip: [])
        }

        let sourceFD = handle.fileDescriptor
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
            guard let prefix = peekEntryPrefix(entry: entry, fd: sourceFD, maxBytes: 4096) else {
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

    private struct EmittedCDEntry {
        let entry: ZipEntry
        let compressionMethod: UInt16
        let crc32: UInt32
        let compressedSize: UInt64
        let uncompressedSize: UInt64
        let localHeaderOffset: UInt64
        let externalAttributes: UInt32
    }

    private final class BufferedFDWriter {
        let fd: Int32
        var bytesWritten: UInt64 = 0
        private var buffer: UnsafeMutablePointer<UInt8>
        private let capacity: Int
        private var count = 0

        init(fd: Int32, capacity: Int = 1_048_576) {
            self.fd = fd
            self.capacity = capacity
            self.buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
        }

        deinit {
            buffer.deallocate()
        }

        func write(_ bytes: UnsafeRawPointer, count len: Int) throws {
            guard len > 0 else { return }
            if len >= capacity {
                try flush()
                try Self.writeAllFD(fd: fd, ptr: bytes, count: len)
                bytesWritten += UInt64(len)
                return
            }
            if count + len > capacity {
                try flush()
            }
            UnsafeMutableRawPointer(buffer.advanced(by: count)).copyMemory(from: bytes, byteCount: len)
            count += len
            bytesWritten += UInt64(len)
        }

        func write(_ data: Data) throws {
            try data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                try write(base, count: raw.count)
            }
        }

        func flush() throws {
            guard count > 0 else { return }
            try Self.writeAllFD(fd: fd, ptr: buffer, count: count)
            count = 0
        }

        private static func writeAllFD(fd: Int32, ptr: UnsafeRawPointer, count: Int) throws {
            var offset = 0
            while offset < count {
                let n = Darwin.write(fd, ptr.advanced(by: offset), count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                if n == 0 {
                    throw POSIXError(.EIO)
                }
                offset += n
            }
        }
    }

    private static func validateSafeEntryPath(_ entryPath: String) throws {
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
    }

    private static func materializeNormalizedIPA(
        from ipaURL: URL,
        sourceHandle: FileHandle,
        allEntries: [ZipEntry],
        analysis: ArchiveAnalysis
    ) throws -> MCPreparedIPA {
        let fileManager = FileManager.default
        let tempDir = fileManager.temporaryDirectory
            .appendingPathComponent("macover-ipa-thin-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: tempDir, withIntermediateDirectories: true)

        do {
            let sourceFD = sourceHandle.fileDescriptor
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

                let thinWorker: @Sendable (Int) -> Void = { idx in
                    let target = targets[idx]
                    do {
                        let spillURL = target.slice.size > 16_777_216
                            ? tempDir.appendingPathComponent("thinned-\(idx).bin")
                            : nil
                        let payload = try extractAndCompressARM64Slice(
                            entry: target.entry,
                            slice: target.slice,
                            sourceFD: sourceFD,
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
                0o644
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

            let writer = BufferedFDWriter(fd: outFD)
            var emittedEntries: [EmittedCDEntry] = []
            emittedEntries.reserveCapacity(allEntries.count)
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

                let localOffset = writer.bytesWritten
                let cleanFlag = entry.generalPurposeFlag & ~UInt16(0x0008)

                if let thinned = thinnedByIndex[entryIndex] {
                    let needsZip64LFH = thinned.compressedSize >= 0xFFFF_FFFF || thinned.uncompressedSize >= 0xFFFF_FFFF
                    let lfhExtra = needsZip64LFH
                        ? makeZip64LFHExtra(uncompSize: thinned.uncompressedSize, compSize: thinned.compressedSize)
                        : Data()
                    var verNeeded = entry.versionNeeded
                    if thinned.compressionMethod == 8 {
                        verNeeded = max(verNeeded, 20)
                    }
                    if needsZip64LFH {
                        verNeeded = max(verNeeded, 45)
                    }
                    try writer.write(makeLocalFileHeader(
                        versionNeeded: verNeeded,
                        flag: cleanFlag,
                        method: thinned.compressionMethod,
                        modTime: entry.modTime,
                        modDate: entry.modDate,
                        crc32: thinned.crc32,
                        compSize: thinned.compressedSize,
                        uncompSize: thinned.uncompressedSize,
                        pathData: entry.pathData,
                        extraData: lfhExtra
                    ))
                    if let mem = thinned.inMemoryData {
                        try writer.write(mem)
                    } else if let fileURL = thinned.fileURL {
                        try copyFromFile(at: fileURL, into: writer, buffer: copyBuffer, capacity: copyCap)
                        try? fileManager.removeItem(at: fileURL)
                    }
                    let rawPerms = entry.posixMode & 0o777
                    let finalExtAttrs: UInt32
                    if rawPerms == 0 {
                        finalExtAttrs = (UInt32(0o100755) << 16) | (entry.externalAttributes & 0xFFFF)
                    } else {
                        finalExtAttrs = entry.externalAttributes
                    }
                    emittedEntries.append(EmittedCDEntry(
                        entry: entry,
                        compressionMethod: thinned.compressionMethod,
                        crc32: thinned.crc32,
                        compressedSize: thinned.compressedSize,
                        uncompressedSize: thinned.uncompressedSize,
                        localHeaderOffset: localOffset,
                        externalAttributes: finalExtAttrs
                    ))
                } else {
                    guard let dataOffset = resolveEntryDataOffset(entry: entry, fd: sourceFD) else {
                        throw MCRuntimeError.invalidArguments("Corrupt local ZIP header for '\(entry.path)'.")
                    }
                    let needsZip64LFH = entry.compressedSize >= 0xFFFF_FFFF || entry.uncompressedSize >= 0xFFFF_FFFF
                    let lfhExtra = needsZip64LFH
                        ? makeZip64LFHExtra(uncompSize: entry.uncompressedSize, compSize: entry.compressedSize)
                        : Data()
                    let verNeeded = needsZip64LFH ? max(entry.versionNeeded, 45) : entry.versionNeeded
                    try writer.write(makeLocalFileHeader(
                        versionNeeded: verNeeded,
                        flag: cleanFlag,
                        method: entry.compressionMethod,
                        modTime: entry.modTime,
                        modDate: entry.modDate,
                        crc32: entry.crc32,
                        compSize: entry.compressedSize,
                        uncompSize: entry.uncompressedSize,
                        pathData: entry.pathData,
                        extraData: lfhExtra
                    ))
                    try copyFDBytes(
                        range: FDByteRange(fd: sourceFD, offset: dataOffset, totalBytes: entry.compressedSize),
                        into: writer,
                        buffer: copyBuffer,
                        capacity: copyCap
                    )
                    emittedEntries.append(EmittedCDEntry(
                        entry: entry,
                        compressionMethod: entry.compressionMethod,
                        crc32: entry.crc32,
                        compressedSize: entry.compressedSize,
                        uncompressedSize: entry.uncompressedSize,
                        localHeaderOffset: localOffset,
                        externalAttributes: entry.externalAttributes
                    ))
                }
            }

            let cdOffset = writer.bytesWritten
            for item in emittedEntries {
                try writer.write(makeCentralDirectoryHeader(item))
            }
            let cdSize = writer.bytesWritten - cdOffset
            let entryCount = UInt64(emittedEntries.count)
            let needsZip64EOCD = entryCount >= 0xFFFF || cdSize >= 0xFFFF_FFFF || cdOffset >= 0xFFFF_FFFF

            if needsZip64EOCD {
                let z64EOCDOffset = writer.bytesWritten
                try writer.write(makeZip64EOCD(entryCount: entryCount, cdSize: cdSize, cdOffset: cdOffset))
                try writer.write(makeZip64EOCDLocator(z64EOCDOffset: z64EOCDOffset))
            }
            try writer.write(makeEOCD(entryCount: entryCount, cdSize: cdSize, cdOffset: cdOffset))
            try writer.flush()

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
        sourceFD: Int32,
        spillFileURL: URL?
    ) throws -> ThinnedEntryPayload {
        guard let dataOffset = resolveEntryDataOffset(entry: entry, fd: sourceFD) else {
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

        var runningCRC = UInt(zlib.crc32(0, nil, 0))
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

            runningCRC = UInt(zlib.crc32(uLong(runningCRC), slicePtr, uInt(takeLen)))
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
                let n = preadExactOrPartial(fd: sourceFD, buf: readBuf, count: want, offset: curOff)
                guard n > 0 else {
                    throw MCRuntimeError.invalidArguments("Unexpected EOF reading stored ZIP entry.")
                }
                try feedSliceChunk(readBuf, count: n)
                remaining -= UInt64(n)
                curOff += UInt64(n)
            }
        } else if entry.compressionMethod == 8 {
            let dummy = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
            defer { dummy.deallocate() }
            var inf = compression_stream(
                dst_ptr: dummy,
                dst_size: 0,
                src_ptr: dummy,
                src_size: 0,
                state: nil
            )
            guard compression_stream_init(&inf, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB)
                != COMPRESSION_STATUS_ERROR else {
                throw MCRuntimeError.invalidArguments("Failed to initialize zlib decoder.")
            }
            defer { compression_stream_destroy(&inf) }

            let inCap = 262_144
            let dstCap = 262_144
            let inBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: inCap)
            let dstBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: dstCap)
            defer {
                inBuf.deallocate()
                dstBuf.deallocate()
            }

            var remaining = entry.compressedSize
            var curOff = dataOffset
            var totalInflated: UInt64 = 0
            var status = COMPRESSION_STATUS_OK

            while status == COMPRESSION_STATUS_OK && uncompressedOffset < sliceEnd {
                let want = Int(min(remaining, UInt64(inCap)))
                var readCount = 0
                if want > 0 {
                    readCount = preadExactOrPartial(fd: sourceFD, buf: inBuf, count: want, offset: curOff)
                    guard readCount > 0 else {
                        throw MCRuntimeError.invalidArguments("Unexpected EOF reading deflated ZIP entry.")
                    }
                    remaining -= UInt64(readCount)
                    curOff += UInt64(readCount)
                }
                let flags = remaining == 0 ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
                inf.src_ptr = UnsafePointer(inBuf)
                inf.src_size = readCount

                while status == COMPRESSION_STATUS_OK
                        && uncompressedOffset < sliceEnd
                        && (inf.src_size > 0 || remaining == 0) {
                    let beforeSrcSize = inf.src_size
                    inf.dst_ptr = dstBuf
                    inf.dst_size = dstCap
                    status = compression_stream_process(&inf, flags)
                    let produced = dstCap - inf.dst_size
                    if produced > 0 {
                        let (nextTotal, overflow) = totalInflated.addingReportingOverflow(UInt64(produced))
                        guard !overflow, nextTotal <= maxInflatedEntryBytes else {
                            throw MCRuntimeError.invalidArguments("Deflated ZIP entry exceeded safety size limit.")
                        }
                        totalInflated = nextTotal
                        try feedSliceChunk(dstBuf, count: produced)
                    }
                    if status == COMPRESSION_STATUS_ERROR {
                        throw MCRuntimeError.invalidArguments("Corrupt deflate stream inside IPA.")
                    }
                    if produced == 0 && inf.src_size == 0 {
                        break
                    }
                    if produced == 0 && inf.src_size == beforeSrcSize {
                        throw MCRuntimeError.invalidArguments("Truncated or corrupt deflate stream inside IPA.")
                    }
                }
                if remaining == 0 && readCount == 0 {
                    break
                }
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
        into writer: BufferedFDWriter,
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
            try writer.write(buffer, count: n)
        }
    }

    private struct FDByteRange {
        let fd: Int32
        let offset: UInt64
        let totalBytes: UInt64
    }

    private static func copyFDBytes(
        range: FDByteRange,
        into writer: BufferedFDWriter,
        buffer: UnsafeMutablePointer<UInt8>,
        capacity: Int
    ) throws {
        var remaining = range.totalBytes
        var curOffset = range.offset
        while remaining > 0 {
            let want = Int(min(remaining, UInt64(capacity)))
            let n = preadExactOrPartial(fd: range.fd, buf: buffer, count: want, offset: curOffset)
            guard n > 0 else {
                throw MCRuntimeError.invalidArguments("Unexpected EOF copying ZIP entry payload.")
            }
            try writer.write(buffer, count: n)
            remaining -= UInt64(n)
            curOffset += UInt64(n)
        }
    }

    // swiftlint:disable:next function_parameter_count
    private static func makeLocalFileHeader(
        versionNeeded: UInt16,
        flag: UInt16,
        method: UInt16,
        modTime: UInt16,
        modDate: UInt16,
        crc32: UInt32,
        compSize: UInt64,
        uncompSize: UInt64,
        pathData: Data,
        extraData: Data
    ) -> Data {
        var data = Data(capacity: 30 + pathData.count + extraData.count)
        appendUInt32LE(&data, 0x0403_4B50)
        appendUInt16LE(&data, versionNeeded)
        appendUInt16LE(&data, flag)
        appendUInt16LE(&data, method)
        appendUInt16LE(&data, modTime)
        appendUInt16LE(&data, modDate)
        appendUInt32LE(&data, crc32)
        let needsZip64LFH = compSize >= 0xFFFF_FFFF || uncompSize >= 0xFFFF_FFFF
        appendUInt32LE(&data, needsZip64LFH ? 0xFFFF_FFFF : UInt32(compSize))
        appendUInt32LE(&data, needsZip64LFH ? 0xFFFF_FFFF : UInt32(uncompSize))
        appendUInt16LE(&data, UInt16(pathData.count))
        appendUInt16LE(&data, UInt16(extraData.count))
        data.append(pathData)
        data.append(extraData)
        return data
    }

    private static func makeZip64LFHExtra(uncompSize: UInt64, compSize: UInt64) -> Data {
        var data = Data(capacity: 20)
        appendUInt16LE(&data, 0x0001)
        appendUInt16LE(&data, 16)
        appendUInt64LE(&data, uncompSize)
        appendUInt64LE(&data, compSize)
        return data
    }

    private static func makeCentralDirectoryHeader(_ item: EmittedCDEntry) -> Data {
        let needsUncomp64 = item.uncompressedSize >= 0xFFFF_FFFF
        let needsComp64 = item.compressedSize >= 0xFFFF_FFFF
        let needsOff64 = item.localHeaderOffset >= 0xFFFF_FFFF

        var z64Payload = Data()
        if needsUncomp64 { appendUInt64LE(&z64Payload, item.uncompressedSize) }
        if needsComp64 { appendUInt64LE(&z64Payload, item.compressedSize) }
        if needsOff64 { appendUInt64LE(&z64Payload, item.localHeaderOffset) }

        var extraData = Data()
        if !z64Payload.isEmpty {
            extraData.reserveCapacity(4 + z64Payload.count)
            appendUInt16LE(&extraData, 0x0001)
            appendUInt16LE(&extraData, UInt16(z64Payload.count))
            extraData.append(z64Payload)
        }

        let entry = item.entry
        var verNeeded = entry.versionNeeded
        if item.compressionMethod == 8 {
            verNeeded = max(verNeeded, 20)
        }
        if !z64Payload.isEmpty {
            verNeeded = max(verNeeded, 45)
        }
        let cleanFlag = entry.generalPurposeFlag & ~UInt16(0x0008)
        let hasUnixAttributes = (item.externalAttributes >> 16) != 0
        let hostOS = entry.versionMadeBy >> 8
        let madeBy: UInt16
        if hostOS == 3 || hostOS == 19 || !hasUnixAttributes {
            madeBy = entry.versionMadeBy
        } else {
            madeBy = UInt16((3 << 8) | Int(entry.versionMadeBy & 0xFF))
        }

        var data = Data(capacity: 46 + entry.pathData.count + extraData.count)
        appendUInt32LE(&data, 0x0201_4B50)
        appendUInt16LE(&data, madeBy)
        appendUInt16LE(&data, verNeeded)
        appendUInt16LE(&data, cleanFlag)
        appendUInt16LE(&data, item.compressionMethod)
        appendUInt16LE(&data, entry.modTime)
        appendUInt16LE(&data, entry.modDate)
        appendUInt32LE(&data, item.crc32)
        appendUInt32LE(&data, needsComp64 ? 0xFFFF_FFFF : UInt32(item.compressedSize))
        appendUInt32LE(&data, needsUncomp64 ? 0xFFFF_FFFF : UInt32(item.uncompressedSize))
        appendUInt16LE(&data, UInt16(entry.pathData.count))
        appendUInt16LE(&data, UInt16(extraData.count))
        appendUInt16LE(&data, 0) // comment length
        appendUInt16LE(&data, 0) // disk number start
        appendUInt16LE(&data, 0) // internal file attributes
        appendUInt32LE(&data, item.externalAttributes)
        appendUInt32LE(&data, needsOff64 ? 0xFFFF_FFFF : UInt32(item.localHeaderOffset))
        data.append(entry.pathData)
        data.append(extraData)
        return data
    }

    private static func makeZip64EOCD(entryCount: UInt64, cdSize: UInt64, cdOffset: UInt64) -> Data {
        var data = Data(capacity: 56)
        appendUInt32LE(&data, 0x0606_4B50)
        appendUInt64LE(&data, 44)
        appendUInt16LE(&data, 45)
        appendUInt16LE(&data, 45)
        appendUInt32LE(&data, 0)
        appendUInt32LE(&data, 0)
        appendUInt64LE(&data, entryCount)
        appendUInt64LE(&data, entryCount)
        appendUInt64LE(&data, cdSize)
        appendUInt64LE(&data, cdOffset)
        return data
    }

    private static func makeZip64EOCDLocator(z64EOCDOffset: UInt64) -> Data {
        var data = Data(capacity: 20)
        appendUInt32LE(&data, 0x0706_4B50)
        appendUInt32LE(&data, 0)
        appendUInt64LE(&data, z64EOCDOffset)
        appendUInt32LE(&data, 1)
        return data
    }

    private static func makeEOCD(entryCount: UInt64, cdSize: UInt64, cdOffset: UInt64) -> Data {
        var data = Data(capacity: 22)
        appendUInt32LE(&data, 0x0605_4B50)
        appendUInt16LE(&data, 0)
        appendUInt16LE(&data, 0)
        let count16: UInt16 = entryCount >= 0xFFFF ? 0xFFFF : UInt16(entryCount)
        appendUInt16LE(&data, count16)
        appendUInt16LE(&data, count16)
        appendUInt32LE(&data, cdSize >= 0xFFFF_FFFF ? 0xFFFF_FFFF : UInt32(cdSize))
        appendUInt32LE(&data, cdOffset >= 0xFFFF_FFFF ? 0xFFFF_FFFF : UInt32(cdOffset))
        appendUInt16LE(&data, 0)
        return data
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

    // MARK: - Pure-Swift ZIP Central Directory & Stream Deflate

    private static func readZipEntries(from handle: FileHandle, fileSize: UInt64) -> [ZipEntry]? {
        let maxTail = min(fileSize, 65_557)
        guard maxTail >= 22,
              let tailStart = fileSize.checkedSubtract(maxTail),
              let tail = readSlice(from: handle, offset: tailStart, count: Int(maxTail)),
              let eocdLocal = locateEOCD(in: tail) else {
            return nil
        }

        var entryCount = UInt64(readUInt16LE(tail, at: eocdLocal + 10))
        var cdSize = UInt64(readUInt32LE(tail, at: eocdLocal + 12))
        var cdOffset = UInt64(readUInt32LE(tail, at: eocdLocal + 16))

        let eocdAbsOff = tailStart + UInt64(eocdLocal)
        if entryCount == 0xFFFF || cdSize == 0xFFFF_FFFF || cdOffset == 0xFFFF_FFFF,
           eocdAbsOff >= 20 {
            let locSlice: Data?
            if eocdLocal >= 20 {
                locSlice = tail.subdata(in: (eocdLocal - 20)..<eocdLocal)
            } else {
                locSlice = readSlice(from: handle, offset: eocdAbsOff - 20, count: 20)
            }
            if let loc = locSlice,
               loc.count == 20,
               readUInt32LE(loc, at: 0) == 0x0706_4B50 {
                let z64Offset = readUInt64LE(loc, at: 8)
                if let z64 = readSlice(from: handle, offset: z64Offset, count: 56),
                   z64.count == 56,
                   readUInt32LE(z64, at: 0) == 0x0606_4B50 {
                    entryCount = readUInt64LE(z64, at: 32)
                    cdSize = readUInt64LE(z64, at: 40)
                    cdOffset = readUInt64LE(z64, at: 48)
                }
            }
        }

        let (cdEnd, cdOverflow) = cdOffset.addingReportingOverflow(cdSize)
        guard !cdOverflow,
              cdEnd <= fileSize,
              let exactCDSize = Int(exactly: cdSize),
              let exactEntryCount = Int(exactly: entryCount),
              let cdData = readSlice(from: handle, offset: cdOffset, count: exactCDSize) else {
            return nil
        }
        return parseCentralDirectory(cdData, expectedCount: exactEntryCount)
    }

    private static func locateEOCD(in tail: Data) -> Int? {
        guard tail.count >= 22 else { return nil }
        var offset = tail.count - 22
        while offset >= 0 {
            if tail[offset] == 0x50,
               readUInt32LE(tail, at: offset) == 0x0605_4B50 {
                let commentLen = Int(readUInt16LE(tail, at: offset + 20))
                if offset + 22 + commentLen == tail.count {
                    return offset
                }
            }
            if offset == 0 { break }
            offset -= 1
        }
        return nil
    }

    private static func parseCentralDirectory(_ data: Data, expectedCount: Int) -> [ZipEntry] {
        var entries: [ZipEntry] = []
        entries.reserveCapacity(min(expectedCount, 16_384))
        var cursor = 0

        while cursor + 46 <= data.count {
            guard readUInt32LE(data, at: cursor) == 0x0201_4B50 else { break }
            let versionMadeBy = readUInt16LE(data, at: cursor + 4)
            let versionNeeded = readUInt16LE(data, at: cursor + 6)
            let generalPurposeFlag = readUInt16LE(data, at: cursor + 8)
            let method = readUInt16LE(data, at: cursor + 10)
            let modTime = readUInt16LE(data, at: cursor + 12)
            let modDate = readUInt16LE(data, at: cursor + 14)
            let crc32 = readUInt32LE(data, at: cursor + 16)
            var compSize = UInt64(readUInt32LE(data, at: cursor + 20))
            var uncompSize = UInt64(readUInt32LE(data, at: cursor + 24))
            let nameLen = Int(readUInt16LE(data, at: cursor + 28))
            let extraLen = Int(readUInt16LE(data, at: cursor + 30))
            let commentLen = Int(readUInt16LE(data, at: cursor + 32))
            let extAttrs = readUInt32LE(data, at: cursor + 38)
            var localOff = UInt64(readUInt32LE(data, at: cursor + 42))

            let nameStart = cursor + 46
            let extraStart = nameStart + nameLen
            let nextCursor = extraStart + extraLen + commentLen
            guard nextCursor <= data.count else { break }

            if compSize == 0xFFFF_FFFF || uncompSize == 0xFFFF_FFFF || localOff == 0xFFFF_FFFF {
                applyZip64Extra(
                    Data(data[extraStart..<(extraStart + extraLen)]),
                    uncompSize: &uncompSize,
                    compSize: &compSize,
                    localOffset: &localOff
                )
            }

            let pathData = Data(data[nameStart..<extraStart])
            let path = String(data: pathData, encoding: .utf8) ?? ""
            entries.append(ZipEntry(
                path: path,
                pathData: pathData,
                versionMadeBy: versionMadeBy,
                versionNeeded: versionNeeded,
                generalPurposeFlag: generalPurposeFlag,
                compressionMethod: method,
                modTime: modTime,
                modDate: modDate,
                crc32: crc32,
                compressedSize: compSize,
                uncompressedSize: uncompSize,
                externalAttributes: extAttrs,
                localHeaderOffset: localOff,
                posixMode: UInt16((extAttrs >> 16) & 0xFFFF)
            ))
            cursor = nextCursor
        }
        return entries
    }

    private static func applyZip64Extra(
        _ extra: Data,
        uncompSize: inout UInt64,
        compSize: inout UInt64,
        localOffset: inout UInt64
    ) {
        var pos = 0
        while pos + 4 <= extra.count {
            let tag = readUInt16LE(extra, at: pos)
            let fieldSize = Int(readUInt16LE(extra, at: pos + 2))
            let fieldStart = pos + 4
            guard fieldStart + fieldSize <= extra.count else { break }
            if tag == 0x0001 {
                var off = fieldStart
                if uncompSize == 0xFFFF_FFFF, off + 8 <= fieldStart + fieldSize {
                    uncompSize = readUInt64LE(extra, at: off)
                    off += 8
                }
                if compSize == 0xFFFF_FFFF, off + 8 <= fieldStart + fieldSize {
                    compSize = readUInt64LE(extra, at: off)
                    off += 8
                }
                if localOffset == 0xFFFF_FFFF, off + 8 <= fieldStart + fieldSize {
                    localOffset = readUInt64LE(extra, at: off)
                }
                return
            }
            pos = fieldStart + fieldSize
        }
    }

    private static func resolveEntryDataOffset(entry: ZipEntry, fd: Int32) -> UInt64? {
        guard let lfh = preadSlice(fd: fd, offset: entry.localHeaderOffset, count: 30),
              lfh.count == 30,
              readUInt32LE(lfh, at: 0) == 0x0403_4B50 else {
            return nil
        }
        let nameLen = UInt64(readUInt16LE(lfh, at: 26))
        let extraLen = UInt64(readUInt16LE(lfh, at: 28))
        let (off1, o1) = entry.localHeaderOffset.addingReportingOverflow(30)
        let (off2, o2) = off1.addingReportingOverflow(nameLen)
        let (off3, o3) = off2.addingReportingOverflow(extraLen)
        guard !o1, !o2, !o3 else { return nil }
        return off3
    }

    private static func peekEntryPrefix(
        entry: ZipEntry,
        fd: Int32,
        maxBytes: Int
    ) -> Data? {
        guard let dataOffset = resolveEntryDataOffset(entry: entry, fd: fd) else {
            return nil
        }
        if entry.compressionMethod == 0 {
            let count = Int(min(UInt64(maxBytes), entry.compressedSize))
            return preadSlice(fd: fd, offset: dataOffset, count: count)
        }
        guard entry.compressionMethod == 8 else { return nil }
        let readCount = Int(min(entry.compressedSize, 16_384))
        guard let compressed = preadSlice(fd: fd, offset: dataOffset, count: readCount),
              !compressed.isEmpty else {
            return nil
        }
        return inflatePrefix(compressed, maxOutputBytes: maxBytes)
    }

    private static func preadExactOrPartial(
        fd: Int32,
        buf: UnsafeMutablePointer<UInt8>,
        count: Int,
        offset: UInt64
    ) -> Int {
        guard count >= 0,
              let baseOff = Int64(exactly: offset),
              let endOff = Int64(exactly: offset + UInt64(count)),
              endOff >= baseOff else {
            return -1
        }
        var total = 0
        while total < count {
            let n = Darwin.pread(fd, buf.advanced(by: total), count - total, off_t(baseOff + Int64(total)))
            if n < 0 {
                if errno == EINTR { continue }
                return total > 0 ? total : -1
            }
            if n == 0 { break }
            total += n
        }
        return total
    }

    private static func preadSlice(fd: Int32, offset: UInt64, count: Int) -> Data? {
        guard count > 0 else { return Data() }
        var data = Data(count: count)
        let bytesRead = data.withUnsafeMutableBytes { raw -> Int in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return preadExactOrPartial(fd: fd, buf: base, count: count, offset: offset)
        }
        guard bytesRead > 0 else { return nil }
        if bytesRead < count {
            data.removeSubrange(bytesRead..<count)
        }
        return data
    }

    private static func inflatePrefix(_ compressed: Data, maxOutputBytes: Int) -> Data? {
        let dummySrc = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        let dummyDst = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        defer {
            dummySrc.deallocate()
            dummyDst.deallocate()
        }
        var stream = compression_stream(
            dst_ptr: dummyDst,
            dst_size: 0,
            src_ptr: dummySrc,
            src_size: 0,
            state: nil
        )
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB)
            != COMPRESSION_STATUS_ERROR else {
            return nil
        }
        defer { compression_stream_destroy(&stream) }

        var output = Data(count: maxOutputBytes)
        var written = 0
        compressed.withUnsafeBytes { rawIn in
            guard let inBase = rawIn.bindMemory(to: UInt8.self).baseAddress else { return }
            stream.src_ptr = inBase
            stream.src_size = compressed.count
            output.withUnsafeMutableBytes { rawOut in
                guard let outBase = rawOut.bindMemory(to: UInt8.self).baseAddress else { return }
                stream.dst_ptr = outBase
                stream.dst_size = maxOutputBytes
                _ = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                written = maxOutputBytes - stream.dst_size
            }
        }
        guard written > 0 else { return nil }
        output.removeSubrange(written..<output.count)
        return output
    }

    // MARK: - Integer Decoding Helpers

    private static func readSlice(from handle: FileHandle, offset: UInt64, count: Int) -> Data? {
        guard count > 0 else { return Data() }
        do {
            try handle.seek(toOffset: offset)
            return try handle.read(upToCount: count)
        } catch {
            return nil
        }
    }

    private static func readUInt16LE(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    private static func readUInt64LE(_ data: Data, at offset: Int) -> UInt64 {
        UInt64(readUInt32LE(data, at: offset)) | (UInt64(readUInt32LE(data, at: offset + 4)) << 32)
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
