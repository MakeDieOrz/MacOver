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

    private struct PreparedFileWork: Sendable {
        let entry: ZipEntry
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

    private static func sanitizedRelativeComponents(
        for rawName: String
    ) throws -> (components: [String], isDirectory: Bool) {
        guard rawName.utf8.count <= maxEntryPathLength,
              !rawName.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            throw PlayCoverError.appCorrupted
        }
        do {
            return try ZipPathSafety.sanitizedRelativeComponents(for: rawName)
        } catch {
            throw PlayCoverError.appCorrupted
        }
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
        let reader: ZipArchiveReader
        let needsFchmod: Bool
    }

    private static func extractFileWork(
        _ work: PreparedFileWork,
        source: ArchiveSourceContext,
        dirFD: Int32? = nil
    ) throws -> Bool {
        let entry = work.entry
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

        var headerBytes: [UInt8] = []
        if work.checkMachOMagic {
            headerBytes.reserveCapacity(32)
        }
        do {
            try source.reader.streamExtract(
                entry: entry,
                maxOutputBytes: min(entry.uncompressedSize, maxSingleFileBytes),
                verifyCRC32: true
            ) { ptr, count in
                if work.checkMachOMagic && headerBytes.count < 32 && count > 0 {
                    let take = min(32 - headerBytes.count, count)
                    for idx in 0..<take {
                        headerBytes.append(ptr[idx])
                    }
                }
                try writeAll(ptr, count: count, to: outFD)
                return true
            }
        } catch is ZipArchiveError {
            throw PlayCoverError.appCorrupted
        }

        if source.needsFchmod || !createdFresh {
            _ = Darwin.fchmod(outFD, work.mode)
        }
        extractionSucceeded = true

        if work.checkMachOMagic {
            return isLikelyMachOHeader(headerBytes, count: headerBytes.count)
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
        guard let reader = try? ZipArchiveReader(url: archiveURL),
              let entries = try? reader.readCentralDirectory(),
              let plistEntry = entries.first(where: { entry in
                  guard entry.uncompressedSize > 0, entry.uncompressedSize <= 4 * 1024 * 1024 else { return false }
                  let parts = entry.path.split(separator: "/", omittingEmptySubsequences: false)
                  return parts.count == 3
                      && parts[0] == "Payload"
                      && parts[1].hasSuffix(".app")
                      && parts[2] == "Info.plist"
              }),
              plistEntry.compressedSize <= 8 * 1024 * 1024,
              let plistData = try? reader.extractData(for: plistEntry, maxBytes: 4 * 1024 * 1024),
              let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any],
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
        let reader: ZipArchiveReader
        let entries: [ZipEntry]
        do {
            reader = try ZipArchiveReader(url: archiveURL, enableMmap: false)
            entries = try reader.readCentralDirectory(options: ZipReadOptions(
                maxEntryCount: maxEntryCount,
                maxCentralDirectoryBytes: maxCentralDirectoryBytes,
                allowISOLatin1Names: true
            ))
        } catch {
            throw PlayCoverError.appCorrupted
        }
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
            let (components, isDirByName) = try sanitizedRelativeComponents(for: entry.path)
            if components.isEmpty {
                continue
            }

            // Reject symlinks and special Unix file types (FIFO, char/block devices, sockets)
            // Treat both UNIX (3) and OSX/Darwin (19) host creators as carrying POSIX mode bits.
            let isUnixHost = entry.hasUnixAttributes
            let unixMode = entry.posixMode
            if entry.isSpecialUnixFile {
                throw PlayCoverError.appCorrupted
            }
            let fileType = isUnixHost ? (unixMode & 0o170000) : 0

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
            return $0.entry.index < $1.entry.index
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
            reader: reader,
            needsFchmod: needsFchmod
        )
        let parallelTasks = tasks
        var machOByNormPath: [String: URL] = [:]
        if !parallelTasks.isEmpty {
            let maxWorkers = min(12, max(2, ProcessInfo.processInfo.activeProcessorCount))
            let workerCount = min(maxWorkers, parallelTasks.count)
            let nextIdx = Atomic<Int>(0)
            let hasError = Atomic<Bool>(false)
            let firstErr = Mutex<Error?>(nil)
            let perWorkerMachOs = (0..<workerCount).map { _ in WorkerSlot<[(String, String)]>([]) }

            DispatchQueue.concurrentPerform(iterations: workerCount) { workerID in
                var localMachOs: [(String, String)] = []

                while !hasError.load(ordering: .relaxed) {
                    let idx = nextIdx.wrappingAdd(1, ordering: .relaxed).oldValue
                    if idx >= parallelTasks.count {
                        break
                    }
                    do {
                        switch parallelTasks[idx] {
                        case .large(let work):
                            if try extractFileWork(work, source: sourceCtx) {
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
            for work in sequentialDuplicates {
                let isMachO = try extractFileWork(work, source: sourceCtx)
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
        writer: ZipArchiveWriter,
        outFD: Int32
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
        let placeholderRecord = ZipCentralRecord(
            compressionMethod: 0, crc32: 0, compressedSize: 0, uncompressedSize: 0,
            localHeaderOffset: writer.bytesWritten, externalAttributes: spec.extAttrs, pathData: spec.pathData
        )
        let localOffset = try writer.writeLocalHeader(for: placeholderRecord, forceZip64: reserveZip64)
        let placeholderSize = ZipArchiveWriter.encodeLocalHeader(
            for: placeholderRecord, forceZip64: reserveZip64
        ).count

        var crc: UInt32 = 0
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
            crc = ZipBinaryIO.crc32Update(crc, ptr: UnsafePointer(buf), count: n)
            try writer.write(UnsafePointer(buf), count: n)
            actualBytes += UInt64(n)
        }
        try writer.flush()
        let finalRecord = ZipCentralRecord(
            compressionMethod: 0, crc32: crc, compressedSize: actualBytes, uncompressedSize: actualBytes,
            localHeaderOffset: localOffset, externalAttributes: spec.extAttrs, pathData: spec.pathData
        )
        let finalizedHeader = ZipArchiveWriter.encodeLocalHeader(for: finalRecord, forceZip64: reserveZip64)
        guard finalizedHeader.count == placeholderSize else {
            throw PlayCoverError.appCorrupted
        }
        try POSIXFileIO.pwriteAll(fd: outFD, data: finalizedHeader, offset: localOffset)
        writer.appendRecord(finalRecord)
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

        let writer = ZipArchiveWriter(fd: outFD)
        let items = try Self.collectPackItems(payloadURL: payload)

        let inMemoryLimit: UInt64 = 32 * 1024 * 1024
        let batchByteLimit: UInt64 = 64 * 1024 * 1024
        var idx = 0

        while idx < items.count {
            let item = items[idx]
            switch item.kind {
            case .directory:
                let rec = ZipCentralRecord(
                    compressionMethod: 0, crc32: 0, compressedSize: 0, uncompressedSize: 0,
                    localHeaderOffset: writer.bytesWritten,
                    externalAttributes: (0o040755 as UInt32) << 16, pathData: item.pathData
                )
                _ = try writer.writeLocalHeader(for: rec)
                writer.appendRecord(rec)
                idx += 1

            case .symlink(let targetData):
                let crc = ZipBinaryIO.crc32(targetData)
                let len = UInt64(targetData.count)
                let rec = ZipCentralRecord(
                    compressionMethod: 0, crc32: crc, compressedSize: len, uncompressedSize: len,
                    localHeaderOffset: writer.bytesWritten,
                    externalAttributes: (0o120777 as UInt32) << 16, pathData: item.pathData
                )
                _ = try writer.writeLocalHeader(for: rec)
                try writer.write(targetData)
                writer.appendRecord(rec)
                idx += 1

            case .regular(let url, let size, let extAttrs, let compress)
                    where !compress || size > inMemoryLimit:
                try Self.streamStoredRegularFile(
                    spec: StoredRegularSpec(url: url, size: size, extAttrs: extAttrs, pathData: item.pathData),
                    writer: writer,
                    outFD: outFD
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
                            let crc = ZipBinaryIO.crc32(raw)
                            let compressed = ZipBinaryIO.deflateRaw(raw, scratch: scratch)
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
                    let rec = ZipCentralRecord(
                        compressionMethod: packed.method,
                        crc32: packed.crc32,
                        compressedSize: UInt64(packed.compData.count),
                        uncompressedSize: packed.uncompSize,
                        localHeaderOffset: writer.bytesWritten,
                        externalAttributes: extAttrs,
                        pathData: work.pathData
                    )
                    _ = try writer.writeLocalHeader(for: rec)
                    try writer.write(packed.compData)
                    writer.appendRecord(rec)
                }
            }
        }

        try writer.finish()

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
