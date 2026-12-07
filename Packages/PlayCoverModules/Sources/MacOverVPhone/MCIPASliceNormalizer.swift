//
//  MCIPASliceNormalizer.swift
//  MacOverVPhone
//

import Compression
import Darwin
import Foundation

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
        "swiftdoc", "h", "m", "mm", "c", "cpp", "modulemap", "backup"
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
        let compressionMethod: UInt16
        let compressedSize: UInt64
        let uncompressedSize: UInt64
        let localHeaderOffset: UInt64
        let posixMode: UInt16
    }

    // MARK: - Public Entry Points

    public static func prepareInstallableIPA(from ipaURL: URL) throws -> MCPreparedIPA {
        let attrs = try FileManager.default.attributesOfItem(atPath: ipaURL.path)
        let fileSize = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        guard fileSize >= 22 else {
            return passthrough(ipaURL)
        }

        let handle = try FileHandle(forReadingFrom: ipaURL)
        defer { try? handle.close() }

        guard let entries = readZipEntries(from: handle, fileSize: fileSize), !entries.isEmpty else {
            return passthrough(ipaURL)
        }

        let analysis = try analyzeArchiveEntries(entries, handle: handle)
        if analysis.targetsToThin.isEmpty && analysis.watchPrefixesToStrip.isEmpty {
            return passthrough(ipaURL)
        }

        return try materializeNormalizedIPA(
            from: ipaURL,
            sourceHandle: handle,
            allEntries: entries,
            analysis: analysis
        )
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

    private struct ArchiveAnalysis {
        let targetsToThin: [(entry: ZipEntry, slice: FatSlice)]
        let watchPrefixesToStrip: Set<String>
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
        var targetsToThin: [(entry: ZipEntry, slice: FatSlice)] = []
        var watchPrefixes: Set<String> = []

        for entry in entries {
            guard isCandidateMachOEntry(entry) else { continue }
            guard let prefix = peekEntryPrefix(entry: entry, from: handle, maxBytes: 4096) else {
                continue
            }
            switch inspectMachOHeader(prefix, totalFileSize: entry.uncompressedSize) {
            case .notMachO, .compatible64BitARM64:
                break
            case let .needsThinningToARM64(slice):
                if isWatchBinaryPath(entry.path), let prefixDir = watchBundleDirectory(for: entry.path) {
                    watchPrefixes.insert(prefixDir)
                } else {
                    targetsToThin.append((entry, slice))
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
            let outputIPAURL = tempDir.appendingPathComponent(ipaURL.lastPathComponent)
            try fileManager.copyItem(at: ipaURL, to: outputIPAURL)

            let stageDir = tempDir.appendingPathComponent("stage", isDirectory: true)
            var savedBytes: Int64 = 0

            if !analysis.targetsToThin.isEmpty {
                try fileManager.createDirectory(at: stageDir, withIntermediateDirectories: true)
                let rawURL = tempDir.appendingPathComponent("raw-extract.bin")
                var totalExtractedBytes: UInt64 = 0
                for target in analysis.targetsToThin {
                    let stagedURL = try validatedStageURL(forEntryPath: target.entry.path, in: stageDir)
                    let (nextTotal, totalOverflow) = totalExtractedBytes.addingReportingOverflow(
                        target.entry.uncompressedSize
                    )
                    guard !totalOverflow, nextTotal <= maxTotalExtractedBytes else {
                        throw MCRuntimeError.invalidArguments("IPA extraction exceeded total safety size limit.")
                    }
                    try? fileManager.removeItem(at: rawURL)
                    try extractEntryToFile(entry: target.entry, from: sourceHandle, destinationURL: rawURL)
                    totalExtractedBytes = nextTotal
                    try extractARM64SliceFromFile(
                        sourceURL: rawURL,
                        slice: target.slice,
                        destinationURL: stagedURL,
                        posixMode: target.entry.posixMode
                    )
                    try? fileManager.removeItem(at: rawURL)
                    if target.entry.uncompressedSize >= target.slice.size {
                        let diff = target.entry.uncompressedSize - target.slice.size
                        savedBytes += Int64(min(diff, UInt64(Int64.max)))
                    }
                }

                let relPaths = analysis.targetsToThin.map(\.entry.path)
                try runZipUpdate(archiveURL: outputIPAURL, paths: relPaths, workingDirectory: stageDir)
                try? fileManager.removeItem(at: stageDir)
            }

            var removedWatchEntries: [String] = []
            if !analysis.watchPrefixesToStrip.isEmpty {
                removedWatchEntries = allEntries.map(\.path).filter { entryPath in
                    analysis.watchPrefixesToStrip.contains { entryPath.hasPrefix($0) }
                }
                if !removedWatchEntries.isEmpty {
                    try runZipDelete(archiveURL: outputIPAURL, paths: removedWatchEntries)
                }
            }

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

    private static func extractARM64SliceFromFile(
        sourceURL: URL,
        slice: FatSlice,
        destinationURL: URL,
        posixMode: UInt16
    ) throws {
        let fileManager = FileManager.default
        try fileManager.createDirectory(
            at: destinationURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let inHandle = try FileHandle(forReadingFrom: sourceURL)
        defer { try? inHandle.close() }

        try inHandle.seek(toOffset: slice.offset)
        let magicData = try inHandle.read(upToCount: 4) ?? Data()
        guard magicData.count == 4, readUInt32LE(magicData, at: 0) == mhMagic64 else {
            throw MCRuntimeError.invalidArguments("Extracted arm64 slice is not 64-bit Mach-O.")
        }

        fileManager.createFile(atPath: destinationURL.path, contents: nil)
        let outHandle = try FileHandle(forWritingTo: destinationURL)
        defer { try? outHandle.close() }

        try outHandle.write(contentsOf: magicData)
        var remaining = slice.size - 4
        let chunkSize = 1_048_576
        while remaining > 0 {
            let toRead = Int(min(remaining, UInt64(chunkSize)))
            guard let chunk = try inHandle.read(upToCount: toRead), !chunk.isEmpty else {
                throw MCRuntimeError.invalidArguments("Unexpected EOF extracting arm64 slice.")
            }
            try outHandle.write(contentsOf: chunk)
            remaining -= UInt64(chunk.count)
        }

        let rawPerms = posixMode & 0o777
        let perms = rawPerms == 0 ? UInt16(0o755) : rawPerms
        try? fileManager.setAttributes([.posixPermissions: NSNumber(value: perms)], ofItemAtPath: destinationURL.path)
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

    private static func runZipUpdate(archiveURL: URL, paths: [String], workingDirectory: URL) throws {
        for batch in chunked(paths, size: 100) {
            try runZipCommand(
                arguments: ["-q", "-y", "-1", archiveURL.path] + batch,
                workingDirectory: workingDirectory
            )
        }
    }

    private static func runZipDelete(archiveURL: URL, paths: [String]) throws {
        for batch in chunked(paths, size: 200) {
            let escaped = batch.map(escapeZipPattern)
            try runZipCommand(
                arguments: ["-q", "-d", archiveURL.path] + escaped,
                workingDirectory: nil
            )
        }
    }

    private static func runZipCommand(arguments: [String], workingDirectory: URL?) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        proc.arguments = arguments
        proc.currentDirectoryURL = workingDirectory
        let errPipe = Pipe()
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = errPipe
        try proc.run()
        try? errPipe.fileHandleForWriting.close()
        let errData = (try? errPipe.fileHandleForReading.readToEnd()) ?? Data()
        try? errPipe.fileHandleForReading.close()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            let errText = String(data: errData, encoding: .utf8) ?? ""
            throw MCRuntimeError.commandFailed(binary: "zip", exitCode: proc.terminationStatus, stderr: errText)
        }
    }

    private static func escapeZipPattern(_ raw: String) -> String {
        var result = ""
        result.reserveCapacity(raw.count)
        for ch in raw {
            if ch == "[" || ch == "]" || ch == "*" || ch == "?" || ch == "\\" {
                result.append("\\")
            }
            result.append(ch)
        }
        return result
    }

    private static func chunked<T>(_ items: [T], size: Int) -> [[T]] {
        guard size > 0, !items.isEmpty else { return [] }
        return stride(from: 0, to: items.count, by: size).map {
            Array(items[$0..<min($0 + size, items.count)])
        }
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

        if entryCount == 0xFFFF || cdSize == 0xFFFF_FFFF || cdOffset == 0xFFFF_FFFF,
           eocdLocal >= 20,
           readUInt32LE(tail, at: eocdLocal - 20) == 0x0706_4B50 {
            let z64Offset = readUInt64LE(tail, at: eocdLocal - 12)
            if let z64 = readSlice(from: handle, offset: z64Offset, count: 56),
               z64.count == 56,
               readUInt32LE(z64, at: 0) == 0x0606_4B50 {
                entryCount = readUInt64LE(z64, at: 32)
                cdSize = readUInt64LE(z64, at: 40)
                cdOffset = readUInt64LE(z64, at: 48)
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
            let method = readUInt16LE(data, at: cursor + 10)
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

            let path = String(data: data[nameStart..<extraStart], encoding: .utf8) ?? ""
            entries.append(ZipEntry(
                path: path,
                compressionMethod: method,
                compressedSize: compSize,
                uncompressedSize: uncompSize,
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

    private static func resolveEntryDataOffset(entry: ZipEntry, from handle: FileHandle) -> UInt64? {
        guard let lfh = readSlice(from: handle, offset: entry.localHeaderOffset, count: 30),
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
        from handle: FileHandle,
        maxBytes: Int
    ) -> Data? {
        guard let dataOffset = resolveEntryDataOffset(entry: entry, from: handle) else {
            return nil
        }
        if entry.compressionMethod == 0 {
            let count = Int(min(UInt64(maxBytes), entry.compressedSize))
            return readSlice(from: handle, offset: dataOffset, count: count)
        }
        guard entry.compressionMethod == 8 else { return nil }
        let readCount = Int(min(entry.compressedSize, 16_384))
        guard let compressed = readSlice(from: handle, offset: dataOffset, count: readCount),
              !compressed.isEmpty else {
            return nil
        }
        return inflatePrefix(compressed, maxOutputBytes: maxBytes)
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

    private static func extractEntryToFile(
        entry: ZipEntry,
        from handle: FileHandle,
        destinationURL: URL
    ) throws {
        guard let dataOffset = resolveEntryDataOffset(entry: entry, from: handle) else {
            throw MCRuntimeError.invalidArguments("Corrupt local ZIP header for '\(entry.path)'.")
        }
        let fileManager = FileManager.default
        try fileManager.createDirectory(
            at: destinationURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        fileManager.createFile(atPath: destinationURL.path, contents: nil)
        let outHandle = try FileHandle(forWritingTo: destinationURL)
        defer { try? outHandle.close() }

        try handle.seek(toOffset: dataOffset)
        if entry.compressionMethod == 0 {
            guard entry.compressedSize <= maxInflatedEntryBytes else {
                throw MCRuntimeError.invalidArguments("ZIP entry '\(entry.path)' exceeds size limit.")
            }
            try copyBytes(from: handle, to: outHandle, totalBytes: entry.compressedSize)
            return
        }
        guard entry.compressionMethod == 8 else {
            throw MCRuntimeError.invalidArguments(
                "Unsupported ZIP compression method \(entry.compressionMethod) for '\(entry.path)'."
            )
        }
        try inflateStream(from: handle, to: outHandle, compressedBytes: entry.compressedSize)
    }

    private static func copyBytes(
        from inHandle: FileHandle,
        to outHandle: FileHandle,
        totalBytes: UInt64
    ) throws {
        guard totalBytes <= maxInflatedEntryBytes else {
            throw MCRuntimeError.invalidArguments("Stored ZIP entry exceeds maximum size limit.")
        }
        var remaining = totalBytes
        while remaining > 0 {
            let chunkSize = Int(min(remaining, 1_048_576))
            guard let chunk = try inHandle.read(upToCount: chunkSize), !chunk.isEmpty else {
                throw MCRuntimeError.invalidArguments("Unexpected EOF copying stored ZIP entry.")
            }
            try outHandle.write(contentsOf: chunk)
            remaining -= UInt64(chunk.count)
        }
    }

    private static func inflateStream(
        from inHandle: FileHandle,
        to outHandle: FileHandle,
        compressedBytes: UInt64
    ) throws {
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
            throw MCRuntimeError.invalidArguments("Failed to initialize zlib decoder.")
        }
        defer { compression_stream_destroy(&stream) }

        let dstCap = 262_144
        let dstBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: dstCap)
        defer { dstBuffer.deallocate() }

        var remaining = compressedBytes
        var totalWritten: UInt64 = 0
        var status = COMPRESSION_STATUS_OK

        while status == COMPRESSION_STATUS_OK {
            let toRead = Int(min(remaining, 262_144))
            let chunk: Data
            if toRead > 0 {
                guard let readData = try inHandle.read(upToCount: toRead), !readData.isEmpty else {
                    throw MCRuntimeError.invalidArguments("Unexpected EOF reading deflated ZIP entry.")
                }
                chunk = readData
            } else {
                chunk = Data()
            }
            remaining -= UInt64(chunk.count)
            let flags = remaining == 0 ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0

            try chunk.withUnsafeBytes { rawIn in
                let inBase = rawIn.bindMemory(to: UInt8.self).baseAddress ?? UnsafePointer(dummySrc)
                stream.src_ptr = inBase
                stream.src_size = chunk.count

                while status == COMPRESSION_STATUS_OK && (stream.src_size > 0 || remaining == 0) {
                    stream.dst_ptr = dstBuffer
                    stream.dst_size = dstCap
                    status = compression_stream_process(&stream, flags)
                    let produced = dstCap - stream.dst_size
                    if produced > 0 {
                        let (nextTotal, overflow) = totalWritten.addingReportingOverflow(UInt64(produced))
                        guard !overflow, nextTotal <= maxInflatedEntryBytes else {
                            throw MCRuntimeError.invalidArguments("Deflated ZIP entry exceeded safety size limit.")
                        }
                        totalWritten = nextTotal
                        let outSlice = Data(bytesNoCopy: dstBuffer, count: produced, deallocator: .none)
                        try outHandle.write(contentsOf: outSlice)
                    }
                    if status == COMPRESSION_STATUS_ERROR {
                        throw MCRuntimeError.invalidArguments("Corrupt deflate stream inside IPA.")
                    }
                    if produced == 0 && stream.src_size == 0 {
                        break
                    }
                }
            }
            if remaining == 0 && chunk.isEmpty {
                break
            }
        }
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
