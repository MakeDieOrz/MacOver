//
//  InlineSyscallPatcher.swift
//  PlayCoverMachO
//

import CryptoKit
import Darwin
import Foundation
import MachO
import PlayCoverCore
import Synchronization

public struct SVCPatchSite: Codable, Equatable, Sendable {
    public let sliceOffset: UInt64
    public let fileOffset: UInt64
    public let vmAddress: UInt64
    public let vmOffset: UInt64

    public init(sliceOffset: UInt64, fileOffset: UInt64, vmAddress: UInt64, vmOffset: UInt64) {
        self.sliceOffset = sliceOffset
        self.fileOffset = fileOffset
        self.vmAddress = vmAddress
        self.vmOffset = vmOffset
    }
}

public struct SVCPatchedFile: Codable, Equatable, Sendable {
    public let relativePath: String
    public let originalSHA256: String
    public let patchedSHA256: String
    public let sites: [SVCPatchSite]

    public init(relativePath: String, originalSHA256: String, patchedSHA256: String, sites: [SVCPatchSite]) {
        self.relativePath = relativePath
        self.originalSHA256 = originalSHA256
        self.patchedSHA256 = patchedSHA256
        self.sites = sites
    }
}

public struct SVCPatchManifest: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 2

    public let schemaVersion: Int
    public let bundleIdentifier: String
    public let originalInstruction: UInt32
    public let patchInstruction: UInt32
    public let files: [SVCPatchedFile]

    public init(
        schemaVersion: Int = SVCPatchManifest.currentSchemaVersion,
        bundleIdentifier: String,
        originalInstruction: UInt32 = InlineSyscallPatcher.svcInstruction,
        patchInstruction: UInt32 = InlineSyscallPatcher.brkInstruction,
        files: [SVCPatchedFile]
    ) {
        self.schemaVersion = schemaVersion
        self.bundleIdentifier = bundleIdentifier
        self.originalInstruction = originalInstruction
        self.patchInstruction = patchInstruction
        self.files = files
    }
}

public enum InlineSyscallPatcher {
    public static let svcInstruction: UInt32 = 0xD400_1001
    public static let brkInstruction: UInt32 = 0xD42A_0E80

    public struct ReconcileResult: Equatable, Sendable {
        public let modified: Bool
        public let modifiedBinaryURLs: [URL]
        public let patchedSiteCount: Int

        public init(modified: Bool, modifiedBinaryURLs: [URL], patchedSiteCount: Int) {
            self.modified = modified
            self.modifiedBinaryURLs = modifiedBinaryURLs
            self.patchedSiteCount = patchedSiteCount
        }
    }

    private struct InstructionSection {
        let fileStart: UInt64
        let fileEnd: UInt64
        let vmAddress: UInt64
    }

    private static let excludedBundleComponents: Set<String> = [
        "PlayTools.framework",
        "AKInterface.bundle",
        "UserPlugins",
        "_CodeSignature"
    ]

    public static func reconcile(
        appBundleURL: URL,
        bundleIdentifier: String,
        manifestURL: URL,
        enabled: Bool
    ) throws -> ReconcileResult {
        if enabled {
            return try applyPatches(
                appBundleURL: appBundleURL,
                bundleIdentifier: bundleIdentifier,
                manifestURL: manifestURL
            )
        }
        return try revertPatches(appBundleURL: appBundleURL, manifestURL: manifestURL)
    }

    private static let maxManifestBytes = 4 * 1024 * 1024
    private static let maxManifestFiles = 1024
    private static let maxManifestSites = 262_144

    private struct SVCScannedFileStamp: Codable, Equatable, Sendable {
        let relativePath: String
        let inode: UInt64
        let size: Int64
        let mtimeSec: Int
        let mtimeNSec: Int
    }

    private struct SVCScanCache: Codable, Equatable {
        static let currentSchemaVersion = 2

        let schemaVersion: Int
        let bundleIdentifier: String
        let hasPatchedSites: Bool
        let manifestSHA256: String?
        let scannedFiles: [SVCScannedFileStamp]
    }

    public static func scanCacheURL(for manifestURL: URL, bundleIdentifier: String) -> URL {
        manifestURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Caches/SVCScanCache", isDirectory: true)
            .appendingPathComponent("\(bundleIdentifier).json")
    }

    private static func candidateStamps(
        for candidateFiles: [(relativePath: String, url: URL)]
    ) -> [SVCScannedFileStamp] {
        candidateFiles.compactMap { candidate in
            var st = stat()
            guard stat(candidate.url.path, &st) == 0 else { return nil }
            return SVCScannedFileStamp(
                relativePath: candidate.relativePath,
                inode: UInt64(st.st_ino),
                size: Int64(st.st_size),
                mtimeSec: Int(st.st_mtimespec.tv_sec),
                mtimeNSec: Int(st.st_mtimespec.tv_nsec)
            )
        }
    }

    private static func loadScanCacheIfValid(
        at cacheURL: URL,
        bundleIdentifier: String,
        expectedStamps: [SVCScannedFileStamp]
    ) -> SVCScanCache? {
        guard !expectedStamps.isEmpty,
              let data = try? Data(contentsOf: cacheURL),
              let cache = try? JSONDecoder().decode(SVCScanCache.self, from: data),
              cache.schemaVersion == SVCScanCache.currentSchemaVersion,
              cache.bundleIdentifier == bundleIdentifier,
              cache.scannedFiles == expectedStamps else {
            return nil
        }
        return cache
    }

    private static func saveScanCache(
        at cacheURL: URL,
        bundleIdentifier: String,
        hasPatchedSites: Bool,
        manifestData: Data?,
        candidateFiles: [(relativePath: String, url: URL)]
    ) {
        let stamps = candidateStamps(for: candidateFiles)
        guard stamps.count == candidateFiles.count else { return }
        let cache = SVCScanCache(
            schemaVersion: SVCScanCache.currentSchemaVersion,
            bundleIdentifier: bundleIdentifier,
            hasPatchedSites: hasPatchedSites,
            manifestSHA256: manifestData.map(sha256Hex),
            scannedFiles: stamps
        )
        let dir = cacheURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let encoded = try? JSONEncoder().encode(cache) {
            try? encoded.write(to: cacheURL, options: .atomic)
        }
    }

    private static func verifyAllSitesFD(
        at url: URL,
        sites: [SVCPatchSite],
        expectedWord: UInt32
    ) -> Bool {
        guard !sites.isEmpty else { return false }
        if sites.count > 256 {
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return false }
            return verifyAllSites(in: data, sites: sites, expectedWord: expectedWord)
        }
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { _ = Darwin.close(fd) }
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0, st.st_size >= 0 else { return false }
        let fileSize = UInt64(st.st_size)
        var wordLE: UInt32 = 0
        for site in sites {
            guard site.fileOffset <= fileSize,
                  fileSize - site.fileOffset >= 4,
                  let siteOff = Int64(exactly: site.fileOffset) else {
                return false
            }
            var got = 0
            let readOK = withUnsafeMutableBytes(of: &wordLE) { raw -> Bool in
                guard let base = raw.baseAddress else { return false }
                while got < 4 {
                    let n = Darwin.pread(fd, base.advanced(by: got), 4 - got, off_t(siteOff + Int64(got)))
                    if n < 0 {
                        if errno == EINTR { continue }
                        return false
                    }
                    if n == 0 { return false }
                    got += n
                }
                return true
            }
            guard readOK, UInt32(littleEndian: wordLE) == expectedWord else {
                return false
            }
        }
        return true
    }

    private static func verifyManifestOffsetsOnly(
        appBundleURL: URL,
        candidateFiles: [(relativePath: String, url: URL)],
        manifest: SVCPatchManifest
    ) throws -> Bool {
        let candidatesByPath = Dictionary(uniqueKeysWithValues: candidateFiles.map { ($0.relativePath, $0.url) })
        for entry in manifest.files {
            guard let targetURL = candidatesByPath[entry.relativePath] ??
                resolveSafeBundleChildURL(appBundleURL: appBundleURL, relativePath: entry.relativePath),
                (try? isRegularNonSymlinkFile(at: targetURL)) == true,
                verifyAllSitesFD(at: targetURL, sites: entry.sites, expectedWord: manifest.patchInstruction) else {
                return false
            }
        }
        return true
    }

    private static let nonMachOExtensions: Set<String> = [
        "png", "jpg", "jpeg", "webp", "gif", "bmp", "tiff", "ico", "heic",
        "plist", "strings", "stringsdict", "xcstrings", "nib", "storyboardc", "car",
        "json", "txt", "md", "xml", "html", "htm", "css", "js", "map", "yaml", "yml",
        "ttf", "otf", "woff", "woff2", "mp3", "mp4", "m4v", "mov", "wav", "caf", "ogg", "m4a", "aac",
        "pdf", "svg", "zip", "gz", "tar", "metallib", "air",
        "bytes", "ab", "wem", "bnk", "ress", "resource", "unity3d", "assets",
        "uasset", "uexp", "ubulk", "usm", "acb", "awb", "pck", "ktx", "astc", "pvr",
        "bin", "dat", "db", "sqlite", "wal", "shm", "shader", "mat", "prefab", "anim"
    ]

    public static func refreshScanCacheAfterSigning(
        appBundleURL: URL,
        bundleIdentifier: String,
        manifestURL: URL
    ) {
        let cacheURL = scanCacheURL(for: manifestURL, bundleIdentifier: bundleIdentifier)
        guard let candidateFiles = try? collectCandidateMachOFiles(in: appBundleURL) else {
            return
        }
        let existingManifest = try? loadValidManifestIfPresent(at: manifestURL)
        let rawManifestData = try? Data(contentsOf: manifestURL)
        if let existingManifest, existingManifest.bundleIdentifier == bundleIdentifier, let rawManifestData {
            saveScanCache(
                at: cacheURL,
                bundleIdentifier: bundleIdentifier,
                hasPatchedSites: true,
                manifestData: rawManifestData,
                candidateFiles: candidateFiles
            )
        } else if existingManifest == nil {
            saveScanCache(
                at: cacheURL,
                bundleIdentifier: bundleIdentifier,
                hasPatchedSites: false,
                manifestData: nil,
                candidateFiles: candidateFiles
            )
        }
    }

    private static func applyPatches(
        appBundleURL: URL,
        bundleIdentifier: String,
        manifestURL: URL
    ) throws -> ReconcileResult {
        let rawManifestData = try? Data(contentsOf: manifestURL)
        let existingManifest: SVCPatchManifest?
        do {
            existingManifest = try loadValidManifestIfPresent(at: manifestURL)
        } catch is DecodingError {
            PlayCoverDiagnostics.log(
                "Corrupt SVC patch manifest at \(manifestURL.path); regenerating during enable.",
                isError: true
            )
            try? removeManifestIfExists(at: manifestURL)
            existingManifest = nil
        }
        let candidateFiles = try collectCandidateMachOFiles(in: appBundleURL)
        let cacheURL = scanCacheURL(for: manifestURL, bundleIdentifier: bundleIdentifier)
        let currentStamps = candidateStamps(for: candidateFiles)
        if currentStamps.count == candidateFiles.count,
           let scanCache = loadScanCacheIfValid(
               at: cacheURL,
               bundleIdentifier: bundleIdentifier,
               expectedStamps: currentStamps
           ) {
            if !scanCache.hasPatchedSites && existingManifest == nil {
                return ReconcileResult(modified: false, modifiedBinaryURLs: [], patchedSiteCount: 0)
            }
            if scanCache.hasPatchedSites,
               let existingManifest,
               existingManifest.bundleIdentifier == bundleIdentifier,
               let rawManifestData,
               sha256Hex(rawManifestData) == scanCache.manifestSHA256,
               try verifyManifestOffsetsOnly(
                   appBundleURL: appBundleURL,
                   candidateFiles: candidateFiles,
                   manifest: existingManifest
               ) {
                let totalSites = existingManifest.files.reduce(0) { $0 + $1.sites.count }
                return ReconcileResult(modified: false, modifiedBinaryURLs: [], patchedSiteCount: totalSites)
            }
        }

        var existingByPath: [String: SVCPatchedFile] = [:]
        var needsSchemaUpgrade = false
        if let existingManifest, existingManifest.bundleIdentifier == bundleIdentifier {
            needsSchemaUpgrade = (existingManifest.schemaVersion < SVCPatchManifest.currentSchemaVersion)
            for entry in existingManifest.files {
                existingByPath[entry.relativePath] = entry
            }
        }

        struct StagedSparsePatch {
            let url: URL
            let writes: [(fileOffset: UInt64, word: UInt32)]
            let reverts: [(fileOffset: UInt64, word: UInt32)]
        }

        enum CandidateResult {
            case untouched
            case processed(manifestEntry: SVCPatchedFile?, patch: StagedSparsePatch?)
        }

        struct SendableSlotBuffer<T>: @unchecked Sendable {
            let ptr: UnsafeMutablePointer<T>
        }

        let count = candidateFiles.count
        let rawSlotPtr = UnsafeMutablePointer<Result<CandidateResult, Error>?>.allocate(capacity: count)
        rawSlotPtr.initialize(repeating: nil, count: count)
        defer {
            rawSlotPtr.deinitialize(count: count)
            rawSlotPtr.deallocate()
        }
        let slotBuffer = SendableSlotBuffer(ptr: rawSlotPtr)
        let snapshotExistingByPath = existingByPath
        let snapshotNeedsSchemaUpgrade = needsSchemaUpgrade

        let processCandidate: @Sendable (Int) -> Void = { index in
            let slotResults = slotBuffer.ptr
            let candidate = candidateFiles[index]
            do {
                let mappedData = try Data(contentsOf: candidate.url, options: .mappedIfSafe)
                let existingEntry = snapshotExistingByPath[candidate.relativePath]

                if let existingEntry, !existingEntry.sites.isEmpty,
                   verifyAllSites(in: mappedData, sites: existingEntry.sites, expectedWord: brkInstruction) {
                    if snapshotNeedsSchemaUpgrade {
                        var mutableData = Data(mappedData)
                        try writeWord(svcInstruction, to: &mutableData, sites: existingEntry.sites)
                        let filteredSites = try scanInstructionSites(in: mutableData, matching: svcInstruction)
                        if filteredSites.isEmpty {
                            let reverts = existingEntry.sites.map { ($0.fileOffset, brkInstruction) }
                            let writes = existingEntry.sites.map { ($0.fileOffset, svcInstruction) }
                            slotResults[index] = .success(.processed(
                                manifestEntry: nil,
                                patch: StagedSparsePatch(url: candidate.url, writes: writes, reverts: reverts)
                            ))
                            return
                        }
                        let hashes = streamingSHA256Pair(in: mutableData, allSites: filteredSites)
                        let newOffsets = Set(filteredSites.map(\.fileOffset))
                        let oldOffsets = Set(existingEntry.sites.map(\.fileOffset))
                        var writes: [(UInt64, UInt32)] = []
                        var reverts: [(UInt64, UInt32)] = []
                        for site in existingEntry.sites where !newOffsets.contains(site.fileOffset) {
                            writes.append((site.fileOffset, svcInstruction))
                            reverts.append((site.fileOffset, brkInstruction))
                        }
                        for site in filteredSites where !oldOffsets.contains(site.fileOffset) {
                            writes.append((site.fileOffset, brkInstruction))
                            reverts.append((site.fileOffset, svcInstruction))
                        }
                        let entry = SVCPatchedFile(
                            relativePath: candidate.relativePath,
                            originalSHA256: hashes.originalSHA256,
                            patchedSHA256: hashes.patchedSHA256,
                            sites: filteredSites
                        )
                        let patch = writes.isEmpty ? nil : StagedSparsePatch(
                            url: candidate.url,
                            writes: writes,
                            reverts: reverts
                        )
                        slotResults[index] = .success(.processed(manifestEntry: entry, patch: patch))
                        return
                    }

                    let newSites = try scanInstructionSites(in: mappedData, matching: svcInstruction)
                    if newSites.isEmpty {
                        slotResults[index] = .success(.processed(manifestEntry: existingEntry, patch: nil))
                        return
                    }
                    var seenFileOffsets = Set<UInt64>(minimumCapacity: existingEntry.sites.count + newSites.count)
                    let combinedSites = (existingEntry.sites + newSites)
                        .sorted { $0.fileOffset < $1.fileOffset }
                        .filter { seenFileOffsets.insert($0.fileOffset).inserted }
                    let hashes = streamingSHA256Pair(in: mappedData, allSites: combinedSites)
                    let writes = newSites.map { ($0.fileOffset, brkInstruction) }
                    let reverts = newSites.map { ($0.fileOffset, svcInstruction) }
                    let entry = SVCPatchedFile(
                        relativePath: candidate.relativePath,
                        originalSHA256: hashes.originalSHA256,
                        patchedSHA256: hashes.patchedSHA256,
                        sites: combinedSites
                    )
                    slotResults[index] = .success(.processed(
                        manifestEntry: entry,
                        patch: StagedSparsePatch(url: candidate.url, writes: writes, reverts: reverts)
                    ))
                    return
                }

                let newSites = try scanInstructionSites(in: mappedData, matching: svcInstruction)
                guard !newSites.isEmpty else {
                    slotResults[index] = .success(.untouched)
                    return
                }

                let hashes = streamingSHA256Pair(in: mappedData, allSites: newSites)
                let writes = newSites.map { ($0.fileOffset, brkInstruction) }
                let reverts = newSites.map { ($0.fileOffset, svcInstruction) }
                let entry = SVCPatchedFile(
                    relativePath: candidate.relativePath,
                    originalSHA256: hashes.originalSHA256,
                    patchedSHA256: hashes.patchedSHA256,
                    sites: newSites
                )
                slotResults[index] = .success(.processed(
                    manifestEntry: entry,
                    patch: StagedSparsePatch(url: candidate.url, writes: writes, reverts: reverts)
                ))
            } catch {
                slotResults[index] = .failure(error)
            }
        }

        if count > 1 {
            DispatchQueue.concurrentPerform(iterations: count, execute: processCandidate)
        } else if count == 1 {
            processCandidate(0)
        }

        var nextEntries: [SVCPatchedFile] = []
        var stagedPatches: [StagedSparsePatch] = []
        for index in 0..<count {
            guard let slot = rawSlotPtr[index] else { continue }
            switch try slot.get() {
            case .untouched:
                break
            case let .processed(manifestEntry, patch):
                if let manifestEntry {
                    nextEntries.append(manifestEntry)
                }
                if let patch {
                    stagedPatches.append(patch)
                }
            }
        }

        if nextEntries.isEmpty {
            if !stagedPatches.isEmpty {
                var backups: [(url: URL, data: Data)] = []
                do {
                    for item in stagedPatches {
                        let beforeData = try Data(contentsOf: item.url, options: .mappedIfSafe)
                        backups.append((url: item.url, data: beforeData))
                        try patchFileSparseAtomically(at: item.url, patches: item.writes)
                    }
                } catch {
                    for backup in backups.reversed() {
                        try? backup.data.write(to: backup.url, options: .atomic)
                    }
                    throw error
                }
            }
            try removeManifestIfExists(at: manifestURL)
            saveScanCache(
                at: cacheURL,
                bundleIdentifier: bundleIdentifier,
                hasPatchedSites: false,
                manifestData: nil,
                candidateFiles: candidateFiles
            )
            let committed = stagedPatches.map(\.url)
            return ReconcileResult(
                modified: !committed.isEmpty,
                modifiedBinaryURLs: committed,
                patchedSiteCount: 0
            )
        }

        let updatedManifest = SVCPatchManifest(
            bundleIdentifier: bundleIdentifier,
            files: nextEntries.sorted { $0.relativePath < $1.relativePath }
        )

        if stagedPatches.isEmpty,
           !needsSchemaUpgrade,
           let existingManifest,
           existingManifest == updatedManifest,
           let rawManifestData {
            saveScanCache(
                at: cacheURL,
                bundleIdentifier: bundleIdentifier,
                hasPatchedSites: true,
                manifestData: rawManifestData,
                candidateFiles: candidateFiles
            )
            let totalSites = updatedManifest.files.reduce(0) { $0 + $1.sites.count }
            return ReconcileResult(modified: false, modifiedBinaryURLs: [], patchedSiteCount: totalSites)
        }

        let encodedManifest = try encodeValidatedManifest(updatedManifest)
        let previousManifestData = rawManifestData
        if existingManifest != updatedManifest {
            try writeManifestData(encodedManifest, to: manifestURL)
        }

        var committedPatches: [StagedSparsePatch] = []
        do {
            for item in stagedPatches {
                try patchFileSparseAtomically(at: item.url, patches: item.writes)
                committedPatches.append(item)
            }
        } catch {
            for item in committedPatches {
                try? patchFileSparseAtomically(at: item.url, patches: item.reverts)
            }
            if let previousManifestData {
                try? writeManifestData(previousManifestData, to: manifestURL)
            } else {
                try? removeManifestIfExists(at: manifestURL)
            }
            try? removeManifestIfExists(at: cacheURL)
            throw error
        }

        saveScanCache(
            at: cacheURL,
            bundleIdentifier: bundleIdentifier,
            hasPatchedSites: true,
            manifestData: encodedManifest,
            candidateFiles: candidateFiles
        )

        let totalSites = updatedManifest.files.reduce(0) { $0 + $1.sites.count }
        return ReconcileResult(
            modified: !committedPatches.isEmpty,
            modifiedBinaryURLs: committedPatches.map(\.url),
            patchedSiteCount: totalSites
        )
    }

    private static func revertPatches(
        appBundleURL: URL,
        manifestURL: URL
    ) throws -> ReconcileResult {
        let manifest: SVCPatchManifest?
        do {
            manifest = try loadValidManifestIfPresent(at: manifestURL)
        } catch is DecodingError {
            PlayCoverDiagnostics.log(
                "Corrupt SVC patch manifest at \(manifestURL.path); removing manifest during disable.",
                isError: true
            )
            try? removeManifestIfExists(at: manifestURL)
            return ReconcileResult(modified: false, modifiedBinaryURLs: [], patchedSiteCount: 0)
        }
        guard let manifest else {
            return ReconcileResult(modified: false, modifiedBinaryURLs: [], patchedSiteCount: 0)
        }

        let cacheURL = scanCacheURL(for: manifestURL, bundleIdentifier: manifest.bundleIdentifier)

        var modifiedURLs: [URL] = []
        let origWord = manifest.originalInstruction
        let patchWord = manifest.patchInstruction

        for fileEntry in manifest.files {
            guard !fileEntry.sites.isEmpty,
                  let targetURL = resolveSafeBundleChildURL(
                      appBundleURL: appBundleURL,
                      relativePath: fileEntry.relativePath
                  ),
                  (try? isRegularNonSymlinkFile(at: targetURL)) == true else {
                continue
            }

            let data = try Data(contentsOf: targetURL, options: .mappedIfSafe)
            if verifyAllSites(in: data, sites: fileEntry.sites, expectedWord: origWord) {
                continue
            }

            let allPatched = verifyAllSites(in: data, sites: fileEntry.sites, expectedWord: patchWord)
            if !allPatched {
                let currentFP = fastFingerprint(in: data, sites: fileEntry.sites)
                if currentFP == fileEntry.originalSHA256 {
                    continue
                }
                let currentFullSHA = sha256Hex(data)
                if currentFullSHA == fileEntry.originalSHA256 {
                    continue
                }
                // Mixed partial/re-signed check: only revert sites that still hold patchWord when every remaining
                // site holds origWord so we never corrupt an unrelated updated binary.
                guard verifySitesInSet(
                    in: data,
                    sites: fileEntry.sites,
                    allowedA: patchWord,
                    allowedB: origWord
                ), hasAnySite(in: data, sites: fileEntry.sites, expectedWord: patchWord) else {
                    continue
                }
            }

            let patches = fileEntry.sites.map { ($0.fileOffset, origWord) }
            try patchFileSparseAtomically(at: targetURL, patches: patches)
            modifiedURLs.append(targetURL)
        }

        try removeManifestIfExists(at: manifestURL)
        try? removeManifestIfExists(at: cacheURL)
        return ReconcileResult(
            modified: !modifiedURLs.isEmpty,
            modifiedBinaryURLs: modifiedURLs,
            patchedSiteCount: 0
        )
    }

    // MARK: - Bundle Enumeration

    private static func collectCandidateMachOFiles(
        in appBundleURL: URL
    ) throws -> [(relativePath: String, url: URL)] {
        let resolvedBundleURL = appBundleURL.standardizedFileURL.resolvingSymlinksInPath()
        let rootComps = resolvedBundleURL.pathComponents
        var found: [String: URL] = [:]

        if let mainExecURL = resolveMainExecutableURL(in: resolvedBundleURL),
           (try? isRegularNonSymlinkFile(at: mainExecURL)) == true,
           hasMachOMagicPrefix(at: mainExecURL),
           let rel = relativePath(of: mainExecURL, rootComps: rootComps) {
            found[rel] = mainExecURL
        }

        let scanRoots = [
            resolvedBundleURL.appendingPathComponent("Frameworks", isDirectory: true),
            resolvedBundleURL.appendingPathComponent("PlugIns", isDirectory: true),
            resolvedBundleURL.appendingPathComponent("Contents/Frameworks", isDirectory: true),
            resolvedBundleURL.appendingPathComponent("Contents/PlugIns", isDirectory: true)
        ]

        let fm = FileManager.default
        let resourceKeys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .isDirectoryKey]

        for root in scanRoots {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue,
                  (try? !isSymbolicLink(at: root)) ?? false else {
                continue
            }
            guard let enumerator = fm.enumerator(
                at: root,
                includingPropertiesForKeys: Array(resourceKeys),
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }
            while let item = enumerator.nextObject() as? URL {
                let values = try? item.resourceValues(forKeys: resourceKeys)
                if values?.isSymbolicLink == true {
                    if values?.isDirectory == true {
                        enumerator.skipDescendants()
                    }
                    continue
                }
                if excludedBundleComponents.contains(item.lastPathComponent) {
                    if values?.isDirectory == true {
                        enumerator.skipDescendants()
                    }
                    continue
                }
                guard values?.isRegularFile == true else {
                    continue
                }
                let ext = item.pathExtension.lowercased()
                if !ext.isEmpty && nonMachOExtensions.contains(ext) {
                    continue
                }
                guard let rel = relativePath(of: item, rootComps: rootComps),
                      !pathContainsExcludedComponent(rel),
                      hasMachOMagicPrefix(at: item) else {
                    continue
                }
                found[rel] = item
            }
        }

        return found.keys.sorted().compactMap { key in
            found[key].map { (relativePath: key, url: $0) }
        }
    }

    private static func resolveMainExecutableURL(in bundleURL: URL) -> URL? {
        let directInfo = bundleURL.appendingPathComponent("Info.plist")
        let contentsInfo = bundleURL.appendingPathComponent("Contents/Info.plist")
        for (plistURL, execBase) in [(directInfo, bundleURL),
                                     (contentsInfo, bundleURL.appendingPathComponent("Contents/MacOS"))] {
            if let dict = NSDictionary(contentsOf: plistURL),
               let name = dict["CFBundleExecutable"] as? String,
               !name.isEmpty,
               !name.contains("..") {
                return execBase.appendingPathComponent(name)
            }
        }
        if let bundle = Bundle(url: bundleURL), let execURL = bundle.executableURL {
            return execURL
        }
        return nil
    }

    private static func relativePath(of url: URL, rootComps: [String]) -> String? {
        let childComps = url.standardizedFileURL.pathComponents
        guard childComps.count > rootComps.count,
              Array(childComps.prefix(rootComps.count)) == rootComps else {
            return nil
        }
        return childComps.dropFirst(rootComps.count).joined(separator: "/")
    }

    private static func resolveSafeBundleChildURL(appBundleURL: URL, relativePath: String) -> URL? {
        guard !relativePath.isEmpty,
              !relativePath.hasPrefix("/") else {
            return nil
        }
        let parts = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.isEmpty,
              !parts.contains("."),
              !parts.contains(".."),
              !parts.contains(where: { excludedBundleComponents.contains(String($0)) }) else {
            return nil
        }
        let resolvedRoot = appBundleURL.standardizedFileURL.resolvingSymlinksInPath()
        let candidate = parts.reduce(resolvedRoot) { acc, part in
            acc.appendingPathComponent(String(part), isDirectory: false)
        }
        guard self.relativePath(of: candidate, rootComps: resolvedRoot.pathComponents) == relativePath else {
            return nil
        }
        return candidate
    }

    private static func pathContainsExcludedComponent(_ relativePath: String) -> Bool {
        relativePath.split(separator: "/").contains { excludedBundleComponents.contains(String($0)) }
    }

    private static func isSymbolicLink(at url: URL) throws -> Bool {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFLNK
    }

    private static func isRegularNonSymlinkFile(at url: URL) throws -> Bool {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFREG
    }

    private static func hasMachOMagicPrefix(at url: URL) -> Bool {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { _ = Darwin.close(fd) }
        var rawWord: UInt32 = 0
        let bytesRead = withUnsafeMutableBytes(of: &rawWord) { buf -> ssize_t in
            guard let base = buf.baseAddress else { return -1 }
            return Darwin.read(fd, base, 4)
        }
        guard bytesRead == 4 else { return false }
        let leWord = UInt32(littleEndian: rawWord)
        if leWord == MH_MAGIC_64 {
            return true
        }
        let beWord = UInt32(bigEndian: rawWord)
        return beWord == FAT_MAGIC || beWord == FAT_MAGIC_64
    }

    // MARK: - Mach-O Parsing & Instruction Scanning

    private static func scanInstructionSites(in data: Data, matching targetWord: UInt32) throws -> [SVCPatchSite] {
        guard data.count >= MemoryLayout<mach_header_64>.size else {
            return []
        }

        let slices = try arm64Slices(in: data)
        guard !slices.isEmpty else {
            return []
        }

        var sites: [SVCPatchSite] = []
        for slice in slices {
            try scanSlice(
                in: data,
                sliceOffset: slice.offset,
                sliceSize: slice.size,
                matching: targetWord,
                into: &sites
            )
        }
        return sites
    }

    private static func arm64Slices(in data: Data) throws -> [(offset: UInt64, size: UInt64)] {
        guard data.count >= 4 else { return [] }
        let leMagic = loadUInt32LE(from: data, at: 0)
        if leMagic == MH_MAGIC_64 {
            return [(0, UInt64(data.count))]
        }

        let beMagic = loadUInt32BE(from: data, at: 0)
        guard beMagic == FAT_MAGIC || beMagic == FAT_MAGIC_64 else {
            return []
        }

        guard let header = loadStruct(fat_header.self, from: data, at: 0) else {
            return []
        }
        let nfat = Int(UInt32(bigEndian: header.nfat_arch))
        guard nfat > 0, nfat <= 64 else {
            return []
        }

        let isFat64 = (beMagic == FAT_MAGIC_64)
        let archStride = isFat64 ? MemoryLayout<fat_arch_64>.size : MemoryLayout<fat_arch>.size
        let tableStart = MemoryLayout<fat_header>.size
        guard tableStart + nfat * archStride <= data.count else {
            return []
        }

        var candidates: [(offset: UInt64, size: UInt64, subtype: Int32)] = []
        var seenOffsets: Set<UInt64> = []
        for idx in 0..<nfat {
            let entryOffset = tableStart + idx * archStride
            let cpu: Int32
            let subcpu: Int32
            let sliceOff: UInt64
            let sliceSz: UInt64
            if isFat64 {
                guard let arch = loadStruct(fat_arch_64.self, from: data, at: entryOffset) else {
                    return []
                }
                cpu = Int32(bitPattern: UInt32(bigEndian: UInt32(bitPattern: arch.cputype)))
                subcpu = Int32(bitPattern: UInt32(bigEndian: UInt32(bitPattern: arch.cpusubtype)))
                sliceOff = UInt64(bigEndian: arch.offset)
                sliceSz = UInt64(bigEndian: arch.size)
            } else {
                guard let arch = loadStruct(fat_arch.self, from: data, at: entryOffset) else {
                    return []
                }
                cpu = Int32(bitPattern: UInt32(bigEndian: UInt32(bitPattern: arch.cputype)))
                subcpu = Int32(bitPattern: UInt32(bigEndian: UInt32(bitPattern: arch.cpusubtype)))
                sliceOff = UInt64(UInt32(bigEndian: arch.offset))
                sliceSz = UInt64(UInt32(bigEndian: arch.size))
            }

            guard cpu == CPU_TYPE_ARM64,
                  sliceSz >= UInt64(MemoryLayout<mach_header_64>.size),
                  sliceOff <= UInt64(data.count),
                  sliceSz <= UInt64(data.count) - sliceOff,
                  seenOffsets.insert(sliceOff).inserted else {
                continue
            }
            if let mh = loadStruct(mach_header_64.self, from: data, at: Int(sliceOff)),
               mh.magic == MH_MAGIC_64,
               mh.cputype == CPU_TYPE_ARM64 {
                let fatBaseSubtype = subcpu & 0x00FF_FFFF
                let headerBaseSubtype = mh.cpusubtype & 0x00FF_FFFF
                let baseSubtype = fatBaseSubtype != 0 ? fatBaseSubtype : headerBaseSubtype
                candidates.append((sliceOff, sliceSz, baseSubtype))
            }
        }
        guard !candidates.isEmpty else {
            return []
        }
        if let arm64All = candidates.first(where: { $0.subtype == CPU_SUBTYPE_ARM64_ALL }) {
            return [(arm64All.offset, arm64All.size)]
        }
        if let nonArm64e = candidates.first(where: { $0.subtype != CPU_SUBTYPE_ARM64E }) {
            return [(nonArm64e.offset, nonArm64e.size)]
        }
        let first = candidates[0]
        return [(first.offset, first.size)]
    }

    private static func scanSlice(
        in data: Data,
        sliceOffset: UInt64,
        sliceSize: UInt64,
        matching targetWord: UInt32,
        into sites: inout [SVCPatchSite]
    ) throws {
        guard sliceOffset + UInt64(MemoryLayout<mach_header_64>.size) <= UInt64(data.count),
              let mh = loadStruct(mach_header_64.self, from: data, at: Int(sliceOffset)),
              mh.magic == MH_MAGIC_64,
              mh.cputype == CPU_TYPE_ARM64 else {
            return
        }

        let headerSize = UInt64(MemoryLayout<mach_header_64>.size)
        let cmdsEnd = sliceOffset + headerSize + UInt64(mh.sizeofcmds)
        let sliceEnd = sliceOffset + sliceSize
        guard cmdsEnd <= sliceEnd, cmdsEnd <= UInt64(data.count) else {
            return
        }

        var textSegmentVMAddr: UInt64?
        var textSegmentVMSize: UInt64?
        var sections: [InstructionSection] = []
        var rawDataInCodeRanges: [Range<UInt64>] = []

        var cmdOffset = sliceOffset + headerSize
        for _ in 0..<mh.ncmds {
            guard cmdOffset + UInt64(MemoryLayout<load_command>.size) <= cmdsEnd,
                  let lc = loadStruct(load_command.self, from: data, at: Int(cmdOffset)),
                  lc.cmdsize >= UInt32(MemoryLayout<load_command>.size),
                  cmdOffset + UInt64(lc.cmdsize) <= cmdsEnd else {
                break
            }

            if lc.cmd == UInt32(LC_SEGMENT_64),
               lc.cmdsize >= UInt32(MemoryLayout<segment_command_64>.size),
               let seg = loadStruct(segment_command_64.self, from: data, at: Int(cmdOffset)) {
                let segName = extractSegmentName(seg.segname)
                if segName == "__TEXT" {
                    textSegmentVMAddr = seg.vmaddr
                    textSegmentVMSize = seg.vmsize

                    let sectHeaderSize = UInt64(MemoryLayout<section_64>.size)
                    var sectOffset = cmdOffset + UInt64(MemoryLayout<segment_command_64>.size)
                    let segCmdEnd = cmdOffset + UInt64(lc.cmdsize)
                    for _ in 0..<seg.nsects {
                        guard sectOffset + sectHeaderSize <= segCmdEnd,
                              let sec = loadStruct(section_64.self, from: data, at: Int(sectOffset)) else {
                            break
                        }
                        sectOffset += sectHeaderSize

                        let sectionType = sec.flags & UInt32(SECTION_TYPE)
                        let isZerofill = (sectionType == UInt32(S_ZEROFILL) || sectionType == UInt32(S_GB_ZEROFILL))
                        let instrMask = UInt32(S_ATTR_PURE_INSTRUCTIONS) | UInt32(S_ATTR_SOME_INSTRUCTIONS)
                        guard !isZerofill,
                              (sec.flags & instrMask) != 0,
                              sec.offset > 0,
                              sec.size >= 4 else {
                            continue
                        }

                        let fileStart = sliceOffset + UInt64(sec.offset)
                        guard fileStart <= sliceEnd,
                              sec.size <= sliceEnd - fileStart,
                              !sec.addr.addingReportingOverflow(sec.size).overflow else {
                            continue
                        }
                        sections.append(InstructionSection(
                            fileStart: fileStart,
                            fileEnd: fileStart + sec.size,
                            vmAddress: sec.addr
                        ))
                    }
                }
            } else if lc.cmd == UInt32(LC_DATA_IN_CODE),
                      lc.cmdsize >= UInt32(MemoryLayout<linkedit_data_command>.size),
                      let dic = loadStruct(linkedit_data_command.self, from: data, at: Int(cmdOffset)) {
                let entrySize = UInt64(MemoryLayout<data_in_code_entry>.size)
                let tableStart = sliceOffset + UInt64(dic.dataoff)
                let tableSize = UInt64(dic.datasize)
                if tableSize >= entrySize,
                   tableStart <= sliceEnd,
                   tableSize <= sliceEnd - tableStart {
                    let count = tableSize / entrySize
                    for i in 0..<count {
                        let off = Int(tableStart + i * entrySize)
                        guard let entry = loadStruct(data_in_code_entry.self, from: data, at: off),
                              entry.length > 0 else {
                            continue
                        }
                        let rangeStart = sliceOffset + UInt64(entry.offset)
                        let rangeEnd = rangeStart + UInt64(entry.length)
                        if rangeStart < sliceEnd {
                            rawDataInCodeRanges.append(rangeStart..<min(rangeEnd, sliceEnd))
                        }
                    }
                }
            }

            cmdOffset += UInt64(lc.cmdsize)
        }

        guard let baseTextVMAddr = textSegmentVMAddr,
              let baseTextVMSize = textSegmentVMSize,
              baseTextVMSize >= 4 else {
            return
        }
        let mergedDIC = mergeSortedRanges(rawDataInCodeRanges)
        let sortedSections = sections.sorted { $0.fileStart < $1.fileStart }

        struct CodeChunk: Sendable {
            let sectionIndex: Int
            let start: UInt64
            let end: UInt64
        }

        let maxChunkBytes: UInt64 = 2 * 1024 * 1024
        var codeChunks: [CodeChunk] = []
        codeChunks.reserveCapacity(sortedSections.count * 2)
        var totalCodeBytes: UInt64 = 0
        var dicIndex = 0
        for (secIdx, section) in sortedSections.enumerated() {
            let alignRem = section.fileStart & 3
            var cursor = alignRem == 0 ? section.fileStart : (section.fileStart + (4 - alignRem))
            while cursor + 4 <= section.fileEnd {
                while dicIndex < mergedDIC.count && mergedDIC[dicIndex].upperBound <= cursor {
                    dicIndex += 1
                }
                if dicIndex < mergedDIC.count &&
                    cursor + 4 > mergedDIC[dicIndex].lowerBound &&
                    cursor < mergedDIC[dicIndex].upperBound {
                    let skipTo = (mergedDIC[dicIndex].upperBound + 3) & ~UInt64(3)
                    cursor = max(cursor + 4, skipTo)
                    continue
                }
                let spanEnd: UInt64
                if dicIndex < mergedDIC.count && mergedDIC[dicIndex].lowerBound < section.fileEnd {
                    spanEnd = min(section.fileEnd, mergedDIC[dicIndex].lowerBound & ~UInt64(3))
                } else {
                    spanEnd = section.fileEnd
                }
                if spanEnd >= cursor + 4 {
                    var partStart = cursor
                    while partStart + 4 <= spanEnd {
                        let partEnd = min(spanEnd, partStart + maxChunkBytes) & ~UInt64(3)
                        if partEnd > partStart {
                            codeChunks.append(CodeChunk(sectionIndex: secIdx, start: partStart, end: partEnd))
                            totalCodeBytes += (partEnd - partStart)
                        }
                        if partEnd >= spanEnd { break }
                        partStart = partEnd
                    }
                }
                cursor = spanEnd
                if cursor + 4 <= section.fileEnd &&
                    dicIndex < mergedDIC.count && cursor + 4 > mergedDIC[dicIndex].lowerBound {
                    cursor += 4
                }
            }
        }

        guard !codeChunks.isEmpty else { return }

        struct SendableRawBase: @unchecked Sendable {
            let ptr: UnsafeRawPointer
        }

        let targetLE = targetWord.littleEndian
        let targetVec = SIMD4<UInt32>(repeating: targetLE)
        var rawCandidateSites: [(section: InstructionSection, cursor: UInt64)] = []

        data.withUnsafeBytes { (rawBuffer: UnsafeRawBufferPointer) in
            guard let base = rawBuffer.baseAddress else { return }
            let sendBase = SendableRawBase(ptr: base)

            @Sendable
            func scanChunk(_ chunk: CodeChunk) -> [UInt64] {
                var hits: [UInt64] = []
                let b = sendBase.ptr
                var cur = chunk.start
                let end = chunk.end
                while cur + 64 <= end {
                    let p = b.advanced(by: Int(cur))
                    let v0 = p.loadUnaligned(as: SIMD4<UInt32>.self)
                    let v1 = p.loadUnaligned(fromByteOffset: 16, as: SIMD4<UInt32>.self)
                    let v2 = p.loadUnaligned(fromByteOffset: 32, as: SIMD4<UInt32>.self)
                    let v3 = p.loadUnaligned(fromByteOffset: 48, as: SIMD4<UInt32>.self)
                    let m0 = v0 .== targetVec
                    let m1 = v1 .== targetVec
                    let m2 = v2 .== targetVec
                    let m3 = v3 .== targetVec
                    if any(m0 .| m1 .| m2 .| m3) {
                        if any(m0) {
                            for lane in 0..<4 where v0[lane] == targetLE { hits.append(cur + UInt64(lane) * 4) }
                        }
                        if any(m1) {
                            for lane in 0..<4 where v1[lane] == targetLE { hits.append(cur + 16 + UInt64(lane) * 4) }
                        }
                        if any(m2) {
                            for lane in 0..<4 where v2[lane] == targetLE { hits.append(cur + 32 + UInt64(lane) * 4) }
                        }
                        if any(m3) {
                            for lane in 0..<4 where v3[lane] == targetLE { hits.append(cur + 48 + UInt64(lane) * 4) }
                        }
                    }
                    cur += 64
                }
                while cur + 16 <= end {
                    let v = b.advanced(by: Int(cur)).loadUnaligned(as: SIMD4<UInt32>.self)
                    if any(v .== targetVec) {
                        for lane in 0..<4 where v[lane] == targetLE {
                            hits.append(cur + UInt64(lane) * 4)
                        }
                    }
                    cur += 16
                }
                while cur + 4 <= end {
                    let word = UInt32(littleEndian: b.advanced(by: Int(cur)).loadUnaligned(as: UInt32.self))
                    if word == targetWord {
                        hits.append(cur)
                    }
                    cur += 4
                }
                return hits
            }

            if codeChunks.count > 1 && totalCodeBytes >= 512 * 1024 {
                let perChunk = UnsafeMutablePointer<[UInt64]>.allocate(capacity: codeChunks.count)
                perChunk.initialize(repeating: [], count: codeChunks.count)
                defer {
                    perChunk.deinitialize(count: codeChunks.count)
                    perChunk.deallocate()
                }
                struct SendableChunkOut: @unchecked Sendable {
                    let ptr: UnsafeMutablePointer<[UInt64]>
                }
                let outBuf = SendableChunkOut(ptr: perChunk)
                let nextChunk = Atomic<Int>(0)
                let workers = min(codeChunks.count, min(8, max(2, ProcessInfo.processInfo.activeProcessorCount)))
                let snapshotChunks = codeChunks
                DispatchQueue.concurrentPerform(iterations: workers) { _ in
                    while true {
                        let idx = nextChunk.wrappingAdd(1, ordering: .relaxed).oldValue
                        if idx >= snapshotChunks.count { break }
                        let found = scanChunk(snapshotChunks[idx])
                        if !found.isEmpty {
                            outBuf.ptr[idx] = found
                        }
                    }
                }
                for (chunkIdx, chunk) in codeChunks.enumerated() where !perChunk[chunkIdx].isEmpty {
                    let sec = sortedSections[chunk.sectionIndex]
                    for cursor in perChunk[chunkIdx] {
                        rawCandidateSites.append((section: sec, cursor: cursor))
                    }
                }
            } else {
                for chunk in codeChunks {
                    let found = scanChunk(chunk)
                    if !found.isEmpty {
                        let sec = sortedSections[chunk.sectionIndex]
                        for cursor in found {
                            rawCandidateSites.append((section: sec, cursor: cursor))
                        }
                    }
                }
            }
        }

        guard !rawCandidateSites.isEmpty else { return }

        data.withUnsafeBytes { (rawBuffer: UnsafeRawBufferPointer) in
            guard let base = rawBuffer.baseAddress else { return }
            let sliceCtx = TextSegmentSliceContext(
                sliceOffset: sliceOffset,
                baseTextVMAddr: baseTextVMAddr,
                baseTextVMSize: baseTextVMSize
            )
            if targetWord != svcInstruction {
                for candidate in rawCandidateSites {
                    appendSiteIfInTextSegment(
                        section: candidate.section,
                        cursor: candidate.cursor,
                        context: sliceCtx,
                        into: &sites
                    )
                }
                return
            }

            var deferredChecks: [(candidateIndex: Int, windowStart: UInt64, windowEnd: UInt64)] = []
            var mustPatchFlags = [Bool](repeating: false, count: rawCandidateSites.count)

            for (idx, candidate) in rawCandidateSites.enumerated() {
                switch classifySVCSite(
                    base: base,
                    section: candidate.section,
                    svcCursor: candidate.cursor,
                    mergedDIC: mergedDIC
                ) {
                case .mustPatch:
                    mustPatchFlags[idx] = true
                case let .skipUnlessBranchTargets(windowStart, windowEnd):
                    deferredChecks.append((idx, windowStart, windowEnd))
                }
            }

            if !deferredChecks.isEmpty {
                let targeted = findBranchTargetedWindows(
                    base: base,
                    sections: sortedSections,
                    mergedDIC: mergedDIC,
                    windows: deferredChecks.map { ($0.windowStart, $0.windowEnd) }
                )
                for (wIdx, item) in deferredChecks.enumerated() where targeted[wIdx] {
                    mustPatchFlags[item.candidateIndex] = true
                }
            }

            for (idx, candidate) in rawCandidateSites.enumerated() where mustPatchFlags[idx] {
                appendSiteIfInTextSegment(
                    section: candidate.section,
                    cursor: candidate.cursor,
                    context: sliceCtx,
                    into: &sites
                )
            }
        }
    }

    private struct TextSegmentSliceContext {
        let sliceOffset: UInt64
        let baseTextVMAddr: UInt64
        let baseTextVMSize: UInt64
    }

    private static func appendSiteIfInTextSegment(
        section: InstructionSection,
        cursor: UInt64,
        context: TextSegmentSliceContext,
        into sites: inout [SVCPatchSite]
    ) {
        let deltaInSection = cursor - section.fileStart
        let (vmAddr, vmOverflow) = section.vmAddress.addingReportingOverflow(deltaInSection)
        guard !vmOverflow, vmAddr >= context.baseTextVMAddr else { return }
        let vmOffset = vmAddr - context.baseTextVMAddr
        if vmOffset <= context.baseTextVMSize - 4 {
            sites.append(SVCPatchSite(
                sliceOffset: context.sliceOffset,
                fileOffset: cursor,
                vmAddress: vmAddr,
                vmOffset: vmOffset
            ))
        }
    }

    private static let interceptedSyscallNumbers: Set<Int64> = [
        -47, -32, -31, 0,
        2, 4, 5, 6, 9, 10, 12, 13, 15, 16, 18, 26,
        30, 31, 32, 33, 34, 37, 39, 41, 43, 47, 49, 54,
        57, 58, 59, 66, 79, 90, 92, 98, 104, 121, 128, 133,
        136, 137, 138, 142, 149, 151, 154, 157, 158, 169, 170,
        188, 189, 190, 191, 192, 194, 196, 198, 200, 202,
        214, 216, 217, 218, 220, 221, 222, 223, 225, 228, 229,
        234, 235, 236, 237, 238, 239, 240, 241, 244, 274, 277,
        279, 280, 281, 282, 284, 292, 310, 336, 338, 339, 340,
        341, 342, 343, 344, 345, 346, 347, 348, 349, 353, 357,
        363, 364, 369, 374, 375, 380, 381, 397, 398, 399, 404,
        406, 409, 412, 413, 415, 425, 426, 427, 441, 442, 461,
        462, 463, 464, 465, 466, 467, 468, 469, 470, 471, 472,
        473, 474, 475, 476, 479, 483, 484, 488, 517, 524, 534,
        538, 539, 545, 551
    ]

    private static func isOffsetInDIC(_ offset: UInt64, mergedDIC: [Range<UInt64>]) -> Bool {
        var lo = 0
        var hi = mergedDIC.count
        while lo < hi {
            let mid = (lo + hi) / 2
            let range = mergedDIC[mid]
            if range.upperBound <= offset {
                lo = mid + 1
            } else if range.lowerBound > offset + 3 {
                hi = mid
            } else {
                return true
            }
        }
        return false
    }

    private static func isControlFlowOrBarrier(_ word: UInt32) -> Bool {
        if (word & 0x7C00_0000) == 0x1400_0000 || // B / BL
            (word & 0xFF00_0010) == 0x5400_0000 || // B.cond
            (word & 0x7E00_0000) == 0x3400_0000 || // CBZ / CBNZ
            (word & 0x7E00_0000) == 0x3600_0000 || // TBZ / TBNZ
            (word & 0xFE00_0000) == 0xD600_0000 || // BR / BLR / RET
            (word & 0xFF00_0000) == 0xD400_0000 { // SVC / HVC / SMC / BRK / HLT
            return true
        }
        return (word & 0xFF00_0000) == 0xD500_0000 && word != 0xD503_201F
    }

    private static func potentiallyWritesX16(_ word: UInt32) -> Bool {
        if word == 0xD503_201F { return false }
        // Load register (literal): LDR Wt/Xt, LDRSW Xt, PRFM literal, and SIMD/FP literal loads.
        // Only GP LDR/LDRSW write Rt (bits [4:0]); return early so imm19 in bits [23:5]
        // cannot falsely match rn/rt2/rs writeback masks below.
        if (word & 0x3B00_0000) == 0x1800_0000 {
            if (word & 0xC000_0000) == 0xC000_0000 || (word & 0x0400_0000) != 0 {
                return false
            }
            return (word & 0x1F) == 16
        }
        let isPureStore = ((word & 0x3B20_0000) == 0x3800_0000 && (word & 0x00C0_0000) == 0x0000_0000) ||
            ((word & 0x3BC0_0000) == 0x2800_0000 && (word & 0x0040_0000) == 0)
        if !isPureStore && (word & 0x1F) == 16 {
            return true
        }
        let rn = (word >> 5) & 0x1F
        let rt2 = (word >> 10) & 0x1F
        let rs = (word >> 16) & 0x1F

        // LDP / LDPSW write Rt2 in bits [14:10]
        if (word & 0x3E40_0000) == 0x2840_0000 && rt2 == 16 {
            return true
        }
        // LDXP / LDAXP write Rt2 in bits [14:10]
        if (word & 0xBFE0_0000) == 0x8860_0000 && rt2 == 16 {
            return true
        }
        // LDR / STR (GP + SIMD) immediate pre-index (11) / post-index (01) writeback to Rn in bits [9:5]
        if (word & 0x3B20_0400) == 0x3800_0400 && rn == 16 {
            return true
        }
        // LDP / STP / LDPSW (GP + SIMD) pre-index (011) / post-index (001) writeback to Rn in bits [9:5]
        if (word & 0x3A80_0000) == 0x2880_0000 && rn == 16 {
            return true
        }
        // SIMD LD1..LD4 / ST1..ST4 post-index writeback to Rn in bits [9:5]
        if (word & 0x3E80_0000) == 0x0C80_0000 && rn == 16 {
            return true
        }
        // STXR / STLXR / STXRB / STXRH / STXP / STLXP write status to Ws in bits [20:16]
        if (word & 0x3FC0_0000) == 0x0800_0000 && rs == 16 {
            return true
        }
        // CAS / CASA / CASL / CASAL / CASB / CASH write Rs in bits [20:16]
        if (word & 0x3FA0_7C00) == 0x08A0_7C00 && rs == 16 {
            return true
        }
        // CASP / CASPA / CASPL / CASPAL write pair (Rs, Rs+1) in bits [20:16]
        if (word & 0xBFA0_7C00) == 0x0820_7C00 && (rs == 16 || rs == 15) {
            return true
        }
        return false
    }

    private static func signExtend(_ value: UInt64, bits: Int) -> Int64 {
        let shift = 64 - bits
        return Int64(bitPattern: value << shift) >> shift
    }

    private static func branchTargetOffset(word: UInt32, pc: UInt64) -> UInt64? {
        let rawOffset: Int64
        if (word & 0x7C00_0000) == 0x1400_0000 {
            rawOffset = signExtend(UInt64(word & 0x03FF_FFFF), bits: 26) * 4
        } else if (word & 0xFF00_0010) == 0x5400_0000 || (word & 0x7E00_0000) == 0x3400_0000 {
            rawOffset = signExtend(UInt64((word >> 5) & 0x0007_FFFF), bits: 19) * 4
        } else if (word & 0x7E00_0000) == 0x3600_0000 {
            rawOffset = signExtend(UInt64((word >> 5) & 0x0000_3FFF), bits: 14) * 4
        } else {
            return nil
        }
        let target = Int64(bitPattern: pc) &+ rawOffset
        return target >= 0 ? UInt64(target) : nil
    }

    private enum SVCSiteClassification {
        case mustPatch
        case skipUnlessBranchTargets(windowStart: UInt64, windowEnd: UInt64)
    }

    private static func findBranchTargetedWindows(
        base: UnsafeRawPointer,
        sections: [InstructionSection],
        mergedDIC: [Range<UInt64>],
        windows: [(start: UInt64, end: UInt64)]
    ) -> [Bool] {
        var hits = [Bool](repeating: false, count: windows.count)
        guard !windows.isEmpty else { return hits }
        var minWin = UInt64.max
        var maxWin = 0 as UInt64
        for w in windows {
            if w.start < minWin { minWin = w.start }
            if w.end > maxWin { maxWin = w.end }
        }
        // ARM64 B/BL reach is +-128MB (B.cond/CBZ +-1MB, TBZ +-32KB).
        let maxBranchReach: UInt64 = 0x0800_0000
        let scanMin = minWin >= maxBranchReach ? (minWin - maxBranchReach) : 0
        let maxReachWithInstr = maxBranchReach + 4
        let scanMax = maxWin > UInt64.max - maxReachWithInstr ? UInt64.max : (maxWin + maxReachWithInstr)
        let shortReach: UInt64 = 0x0010_0004
        let shortMin = minWin >= shortReach ? (minWin - shortReach) : 0
        let shortMax = maxWin > UInt64.max - shortReach ? UInt64.max : (maxWin + shortReach)

        struct BranchChunk: Sendable {
            let start: UInt64
            let end: UInt64
            let onlyLongBranches: Bool
        }

        let maxChunkBytes: UInt64 = 2 * 1024 * 1024
        var chunks: [BranchChunk] = []
        var totalScanBytes: UInt64 = 0
        var dicIndex = 0

        for section in sections {
            guard section.fileEnd > scanMin, section.fileStart <= scanMax else {
                continue
            }
            let clampedStart = max(section.fileStart, scanMin)
            let clampedEnd = min(section.fileEnd, scanMax)
            let alignRem = clampedStart & 3
            var pos = alignRem == 0 ? clampedStart : (clampedStart + (4 - alignRem))

            while pos + 4 <= clampedEnd {
                while dicIndex < mergedDIC.count && mergedDIC[dicIndex].upperBound <= pos {
                    dicIndex += 1
                }
                if dicIndex < mergedDIC.count &&
                    pos + 4 > mergedDIC[dicIndex].lowerBound &&
                    pos < mergedDIC[dicIndex].upperBound {
                    let skipTo = (mergedDIC[dicIndex].upperBound + 3) & ~UInt64(3)
                    pos = max(pos + 4, skipTo)
                    continue
                }
                let spanEnd: UInt64
                if dicIndex < mergedDIC.count && mergedDIC[dicIndex].lowerBound < clampedEnd {
                    spanEnd = min(clampedEnd, mergedDIC[dicIndex].lowerBound & ~UInt64(3))
                } else {
                    spanEnd = clampedEnd
                }
                var cur = pos
                while cur + 4 <= spanEnd {
                    let subEnd: UInt64
                    let longOnly: Bool
                    if cur < shortMin {
                        subEnd = min(spanEnd, shortMin) & ~UInt64(3)
                        longOnly = true
                    } else if cur < shortMax {
                        subEnd = min(spanEnd, shortMax) & ~UInt64(3)
                        longOnly = false
                    } else {
                        subEnd = spanEnd & ~UInt64(3)
                        longOnly = true
                    }
                    let cappedEnd = min(subEnd, cur + maxChunkBytes) & ~UInt64(3)
                    if cappedEnd > cur {
                        chunks.append(BranchChunk(start: cur, end: cappedEnd, onlyLongBranches: longOnly))
                        totalScanBytes += (cappedEnd - cur)
                        cur = cappedEnd
                    } else {
                        break
                    }
                }
                pos = spanEnd
                if pos + 4 <= clampedEnd &&
                    dicIndex < mergedDIC.count && pos + 4 > mergedDIC[dicIndex].lowerBound {
                    pos += 4
                }
            }
        }
        guard !chunks.isEmpty else { return hits }

        let maskB = SIMD4<UInt32>(repeating: 0x7C00_0000)
        let patB = SIMD4<UInt32>(repeating: 0x1400_0000)
        let maskBCond = SIMD4<UInt32>(repeating: 0xFF00_0010)
        let patBCond = SIMD4<UInt32>(repeating: 0x5400_0000)
        let maskCTBZ = SIMD4<UInt32>(repeating: 0x7C00_0000)
        let patCTBZ = SIMD4<UInt32>(repeating: 0x3400_0000)

        struct SendableBranchCtx: @unchecked Sendable {
            let base: UnsafeRawPointer
        }
        let ctx = SendableBranchCtx(base: base)
        let snapshotWindows = windows
        let snapshotMinWin = minWin
        let snapshotMaxWin = maxWin

        @Sendable
        func scanBranchChunk(_ chunk: BranchChunk, workerHits: inout [Bool]) {
            let b = ctx.base
            var pos = chunk.start
            let end = chunk.end

            @inline(__always)
            func checkScalarWord(_ word: UInt32, at pc: UInt64) {
                if let target = branchTargetOffset(word: word, pc: pc),
                   target >= snapshotMinWin && target <= snapshotMaxWin {
                    for idx in snapshotWindows.indices where !workerHits[idx] {
                        if target >= snapshotWindows[idx].start && target <= snapshotWindows[idx].end {
                            workerHits[idx] = true
                        }
                    }
                }
            }

            if chunk.onlyLongBranches {
                while pos + 64 <= end {
                    let p = b.advanced(by: Int(pos))
                    let v0 = p.loadUnaligned(as: SIMD4<UInt32>.self)
                    let v1 = p.loadUnaligned(fromByteOffset: 16, as: SIMD4<UInt32>.self)
                    let v2 = p.loadUnaligned(fromByteOffset: 32, as: SIMD4<UInt32>.self)
                    let v3 = p.loadUnaligned(fromByteOffset: 48, as: SIMD4<UInt32>.self)
                    let m0 = (v0 & maskB) .== patB
                    let m1 = (v1 & maskB) .== patB
                    let m2 = (v2 & maskB) .== patB
                    let m3 = (v3 & maskB) .== patB
                    if any(m0 .| m1 .| m2 .| m3) {
                        for k in 0..<16 {
                            let lanePos = pos + UInt64(k) * 4
                            let w = UInt32(littleEndian: b.advanced(by: Int(lanePos)).loadUnaligned(as: UInt32.self))
                            if (w & 0x7C00_0000) == 0x1400_0000 {
                                checkScalarWord(w, at: lanePos)
                            }
                        }
                    }
                    pos += 64
                }
            } else {
                while pos + 64 <= end {
                    let p = b.advanced(by: Int(pos))
                    let v0 = p.loadUnaligned(as: SIMD4<UInt32>.self)
                    let v1 = p.loadUnaligned(fromByteOffset: 16, as: SIMD4<UInt32>.self)
                    let v2 = p.loadUnaligned(fromByteOffset: 32, as: SIMD4<UInt32>.self)
                    let v3 = p.loadUnaligned(fromByteOffset: 48, as: SIMD4<UInt32>.self)
                    let m0 = ((v0 & maskB) .== patB) .| ((v0 & maskBCond) .== patBCond) .| ((v0 & maskCTBZ) .== patCTBZ)
                    let m1 = ((v1 & maskB) .== patB) .| ((v1 & maskBCond) .== patBCond) .| ((v1 & maskCTBZ) .== patCTBZ)
                    let m2 = ((v2 & maskB) .== patB) .| ((v2 & maskBCond) .== patBCond) .| ((v2 & maskCTBZ) .== patCTBZ)
                    let m3 = ((v3 & maskB) .== patB) .| ((v3 & maskBCond) .== patBCond) .| ((v3 & maskCTBZ) .== patCTBZ)
                    if any(m0 .| m1 .| m2 .| m3) {
                        for k in 0..<16 {
                            let lanePos = pos + UInt64(k) * 4
                            let w = UInt32(littleEndian: b.advanced(by: Int(lanePos)).loadUnaligned(as: UInt32.self))
                            checkScalarWord(w, at: lanePos)
                        }
                    }
                    pos += 64
                }
            }
            while pos + 4 <= end {
                let w = UInt32(littleEndian: b.advanced(by: Int(pos)).loadUnaligned(as: UInt32.self))
                checkScalarWord(w, at: pos)
                pos += 4
            }
        }

        if chunks.count > 1 && totalScanBytes >= 512 * 1024 {
            let workerCount = min(chunks.count, min(8, max(2, ProcessInfo.processInfo.activeProcessorCount)))
            let hitsLock = Mutex<[Bool]>(hits)
            let nextChunk = Atomic<Int>(0)
            let snapshotChunks = chunks
            DispatchQueue.concurrentPerform(iterations: workerCount) { _ in
                var localHits = [Bool](repeating: false, count: snapshotWindows.count)
                while true {
                    let idx = nextChunk.wrappingAdd(1, ordering: .relaxed).oldValue
                    if idx >= snapshotChunks.count { break }
                    scanBranchChunk(snapshotChunks[idx], workerHits: &localHits)
                }
                hitsLock.withLock { shared in
                    for i in shared.indices where localHits[i] {
                        shared[i] = true
                    }
                }
            }
            hits = hitsLock.withLock { $0 }
        } else {
            for chunk in chunks {
                scanBranchChunk(chunk, workerHits: &hits)
            }
        }
        return hits
    }

    private static func classifySVCSite(
        base: UnsafeRawPointer,
        section: InstructionSection,
        svcCursor: UInt64,
        mergedDIC: [Range<UInt64>]
    ) -> SVCSiteClassification {
        let alignedStart = (section.fileStart + 3) & ~UInt64(3)
        var movks: [(shift: Int, imm16: UInt64, is64Bit: Bool)] = []
        var steps = 0
        var pos = svcCursor
        while steps < 16 && pos >= alignedStart + 4 {
            pos -= 4
            steps += 1
            if isOffsetInDIC(pos, mergedDIC: mergedDIC) {
                return .mustPatch
            }
            let w = UInt32(littleEndian: base.advanced(by: Int(pos)).loadUnaligned(as: UInt32.self))
            if isControlFlowOrBarrier(w) {
                return .mustPatch
            }
            let opMasked = w & 0x7F80_001F
            if opMasked == 0x7280_0010 { // MOVK w16/x16
                let hw = Int((w >> 21) & 0x3)
                let imm16 = UInt64((w >> 5) & 0xFFFF)
                let is64 = (w & 0x8000_0000) != 0
                if !is64 && hw >= 2 { return .mustPatch }
                movks.append((shift: hw * 16, imm16: imm16, is64Bit: is64))
                continue
            }
            if opMasked == 0x5280_0010 || opMasked == 0x1280_0010 { // MOVZ / MOVN w16/x16
                let isMovN = (opMasked == 0x1280_0010)
                let is64 = (w & 0x8000_0000) != 0
                let hw = Int((w >> 21) & 0x3)
                if !is64 && hw >= 2 { return .mustPatch }
                let imm16 = UInt64((w >> 5) & 0xFFFF)
                var val: UInt64 = imm16 << (hw * 16)
                if isMovN {
                    val = is64 ? ~val : (~val & 0xFFFF_FFFF)
                }
                for lane in movks.reversed() {
                    let mask = UInt64(0xFFFF) << lane.shift
                    val = (val & ~mask) | (lane.imm16 << lane.shift)
                    if !lane.is64Bit { val &= 0xFFFF_FFFF }
                }
                let signedVal = is64 ? Int64(bitPattern: val) : Int64(Int32(bitPattern: UInt32(val & 0xFFFF_FFFF)))
                let isIntercepted = interceptedSyscallNumbers.contains(signedVal) ||
                    interceptedSyscallNumbers.contains(Int64(Int32(truncatingIfNeeded: signedVal)))
                if isIntercepted {
                    return .mustPatch
                }
                return .skipUnlessBranchTargets(windowStart: pos + 4, windowEnd: svcCursor)
            }
            if potentiallyWritesX16(w) {
                return .mustPatch
            }
        }
        return .mustPatch
    }

    private static func mergeSortedRanges(_ ranges: [Range<UInt64>]) -> [Range<UInt64>] {
        guard !ranges.isEmpty else { return [] }
        let sorted = ranges.sorted {
            if $0.lowerBound != $1.lowerBound {
                return $0.lowerBound < $1.lowerBound
            }
            return $0.upperBound < $1.upperBound
        }
        var merged: [Range<UInt64>] = [sorted[0]]
        for next in sorted.dropFirst() {
            let lastIdx = merged.count - 1
            if next.lowerBound <= merged[lastIdx].upperBound {
                if next.upperBound > merged[lastIdx].upperBound {
                    merged[lastIdx] = merged[lastIdx].lowerBound..<next.upperBound
                }
            } else {
                merged.append(next)
            }
        }
        return merged
    }

    // MARK: - Site Verification & Binary/Manifest I/O

    private static func verifyAllSites(in data: Data, sites: [SVCPatchSite], expectedWord: UInt32) -> Bool {
        guard !sites.isEmpty else { return false }
        let limit = UInt64(data.count)
        for site in sites {
            guard site.fileOffset <= limit, limit - site.fileOffset >= 4 else {
                return false
            }
            if loadUInt32LE(from: data, at: Int(site.fileOffset)) != expectedWord {
                return false
            }
        }
        return true
    }

    private static func verifySitesInSet(
        in data: Data,
        sites: [SVCPatchSite],
        allowedA: UInt32,
        allowedB: UInt32
    ) -> Bool {
        guard !sites.isEmpty else { return false }
        let limit = UInt64(data.count)
        for site in sites {
            guard site.fileOffset <= limit, limit - site.fileOffset >= 4 else {
                return false
            }
            let word = loadUInt32LE(from: data, at: Int(site.fileOffset))
            if word != allowedA && word != allowedB {
                return false
            }
        }
        return true
    }

    private static func hasAnySite(in data: Data, sites: [SVCPatchSite], expectedWord: UInt32) -> Bool {
        let limit = UInt64(data.count)
        for site in sites {
            guard site.fileOffset <= limit, limit - site.fileOffset >= 4 else {
                continue
            }
            if loadUInt32LE(from: data, at: Int(site.fileOffset)) == expectedWord {
                return true
            }
        }
        return false
    }

    private static func updateLightweightHeaderAndUUID(
        hasher: inout SHA256,
        base: UnsafeRawPointer,
        count: Int
    ) {
        var sizeLE = UInt64(count).littleEndian
        withUnsafeBytes(of: &sizeLE) { hasher.update(bufferPointer: $0) }
        let hdrCount = min(4096, count)
        if hdrCount > 0 {
            hasher.update(bufferPointer: UnsafeRawBufferPointer(start: base, count: hdrCount))
        }
        guard count >= MemoryLayout<mach_header_64>.size else { return }
        let mh = base.loadUnaligned(as: mach_header_64.self)
        if mh.magic == MH_MAGIC_64 {
            let cmdsEnd = min(count, MemoryLayout<mach_header_64>.size + Int(mh.sizeofcmds))
            var off = MemoryLayout<mach_header_64>.size
            for _ in 0..<mh.ncmds {
                guard off + MemoryLayout<load_command>.size <= cmdsEnd else { break }
                let lc = base.loadUnaligned(fromByteOffset: off, as: load_command.self)
                guard lc.cmdsize >= UInt32(MemoryLayout<load_command>.size),
                      off + Int(lc.cmdsize) <= cmdsEnd else { break }
                if lc.cmd == UInt32(LC_UUID), off + 24 <= cmdsEnd {
                    hasher.update(bufferPointer: UnsafeRawBufferPointer(start: base.advanced(by: off), count: 24))
                    break
                }
                off += Int(lc.cmdsize)
            }
        }
    }

    private static func fastFingerprint(in data: Data, sites: [SVCPatchSite]) -> String {
        let sortedSites = sites.sorted { $0.fileOffset < $1.fileOffset }
        var hasher = SHA256()
        data.withUnsafeBytes { (rawBuffer: UnsafeRawBufferPointer) in
            guard let base = rawBuffer.baseAddress else { return }
            updateLightweightHeaderAndUUID(hasher: &hasher, base: base, count: data.count)
            for site in sortedSites {
                let off = Int(site.fileOffset)
                guard off >= 0, off + 4 <= data.count else { continue }
                let winStart = max(0, off - 28)
                let winEnd = min(data.count, off + 36)
                hasher.update(
                    bufferPointer: UnsafeRawBufferPointer(
                        start: base.advanced(by: winStart),
                        count: winEnd - winStart
                    )
                )
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func streamingSHA256Pair(
        in data: Data,
        allSites: [SVCPatchSite]
    ) -> (originalSHA256: String, patchedSHA256: String) {
        let sortedSites = allSites.sorted { $0.fileOffset < $1.fileOffset }
        var origHasher = SHA256()
        var patchedHasher = SHA256()
        var svcLE = svcInstruction.littleEndian
        var brkLE = brkInstruction.littleEndian

        data.withUnsafeBytes { (rawBuffer: UnsafeRawBufferPointer) in
            guard let base = rawBuffer.baseAddress else { return }
            let limit = UInt64(data.count)
            updateLightweightHeaderAndUUID(hasher: &origHasher, base: base, count: data.count)
            updateLightweightHeaderAndUUID(hasher: &patchedHasher, base: base, count: data.count)
            let siteOffsets: [Int] = sortedSites.compactMap { site in
                guard site.fileOffset <= limit, limit - site.fileOffset >= 4 else { return nil }
                return Int(site.fileOffset)
            }
            for (siteIdx, off) in siteOffsets.enumerated() {
                let winStart = max(0, off - 28)
                let winEnd = min(data.count, off + 36)
                var cursor = winStart

                // Scan left/right from siteIdx so overlapping adjacent sites substitute cleanly.
                var startInner = siteIdx
                while startInner > 0 && siteOffsets[startInner - 1] + 4 > winStart {
                    startInner -= 1
                }
                var inner = startInner
                while inner < siteOffsets.count && siteOffsets[inner] < winEnd {
                    let sOff = siteOffsets[inner]
                    let sEnd = sOff + 4
                    if sOff > cursor {
                        let slice = UnsafeRawBufferPointer(start: base.advanced(by: cursor), count: sOff - cursor)
                        origHasher.update(bufferPointer: slice)
                        patchedHasher.update(bufferPointer: slice)
                    }
                    let sliceStartInWord = max(0, winStart - sOff)
                    let sliceEndInWord = min(4, winEnd - sOff)
                    if sliceEndInWord > sliceStartInWord {
                        let byteCount = sliceEndInWord - sliceStartInWord
                        withUnsafeBytes(of: &svcLE) { rawWord in
                            if let wBase = rawWord.baseAddress {
                                origHasher.update(
                                    bufferPointer: UnsafeRawBufferPointer(
                                        start: wBase.advanced(by: sliceStartInWord),
                                        count: byteCount
                                    )
                                )
                            }
                        }
                        withUnsafeBytes(of: &brkLE) { rawWord in
                            if let wBase = rawWord.baseAddress {
                                patchedHasher.update(
                                    bufferPointer: UnsafeRawBufferPointer(
                                        start: wBase.advanced(by: sliceStartInWord),
                                        count: byteCount
                                    )
                                )
                            }
                        }
                    }
                    cursor = max(cursor, min(winEnd, sEnd))
                    inner += 1
                }
                if winEnd > cursor {
                    let tail = UnsafeRawBufferPointer(start: base.advanced(by: cursor), count: winEnd - cursor)
                    origHasher.update(bufferPointer: tail)
                    patchedHasher.update(bufferPointer: tail)
                }
            }
        }

        let origHex = origHasher.finalize().map { String(format: "%02x", $0) }.joined()
        let patchedHex = patchedHasher.finalize().map { String(format: "%02x", $0) }.joined()
        return (origHex, patchedHex)
    }

    private static func patchFileSparseAtomically(
        at fileURL: URL,
        patches: [(fileOffset: UInt64, word: UInt32)]
    ) throws {
        guard !patches.isEmpty else { return }
        let tempURL = fileURL.deletingLastPathComponent()
            .appendingPathComponent(".svc-patch-\(UUID().uuidString)")
        var clonedOrCopied = false
        defer {
            if !clonedOrCopied {
                _ = Darwin.unlink(tempURL.path)
            }
        }

        var origSt = stat()
        let hasOrigStat = (stat(fileURL.path, &origSt) == 0)

        if Darwin.clonefile(fileURL.path, tempURL.path, 0) != 0 {
            try FileManager.default.copyItem(at: fileURL, to: tempURL)
        }

        var fd = Darwin.open(tempURL.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 && errno == EACCES {
            if Darwin.chmod(tempURL.path, 0o644) == 0 {
                fd = Darwin.open(tempURL.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
            }
        }
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var closed = false
        defer {
            if !closed {
                _ = Darwin.close(fd)
            }
        }

        for patch in patches {
            var leWord = patch.word.littleEndian
            let ok = withUnsafeBytes(of: &leWord) { raw -> Bool in
                guard let base = raw.baseAddress else { return false }
                var written = 0
                while written < 4 {
                    let n = Darwin.pwrite(
                        fd,
                        base.advanced(by: written),
                        4 - written,
                        off_t(patch.fileOffset) + off_t(written)
                    )
                    if n < 0 {
                        if errno == EINTR { continue }
                        return false
                    }
                    if n == 0 { return false }
                    written += n
                }
                return true
            }
            guard ok else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }

        if hasOrigStat {
            _ = Darwin.fchmod(fd, origSt.st_mode & 0o7777)
        }

        if Darwin.close(fd) != 0 {
            let err = errno
            closed = true
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }
        closed = true

        if Darwin.rename(tempURL.path, fileURL.path) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        clonedOrCopied = true
    }

    private static func writeWord(_ word: UInt32, to data: inout Data, sites: [SVCPatchSite]) throws {
        var little = word.littleEndian
        let bytes = withUnsafeBytes(of: &little) { Array($0) }
        for site in sites {
            let off = Int(site.fileOffset)
            guard off >= 0, off + 4 <= data.count else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EFAULT))
            }
            data.replaceSubrange(off..<(off + 4), with: bytes)
        }
    }

    private static func writeAtomicPreservingPermissions(_ data: Data, to fileURL: URL) throws {
        let perms = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.posixPermissions]) as? NSNumber
        try data.write(to: fileURL, options: .atomic)
        if let perms {
            try FileManager.default.setAttributes([.posixPermissions: perms], ofItemAtPath: fileURL.path)
        }
    }

    private static func loadValidManifestIfPresent(at manifestURL: URL) throws -> SVCPatchManifest? {
        guard FileManager.default.fileExists(atPath: manifestURL.path) else {
            return nil
        }
        let data = try Data(contentsOf: manifestURL)
        let manifest = try JSONDecoder().decode(SVCPatchManifest.self, from: data)
        guard manifest.schemaVersion >= 1,
              manifest.schemaVersion <= SVCPatchManifest.currentSchemaVersion else {
            return nil
        }
        return manifest
    }

    private static func encodeValidatedManifest(_ manifest: SVCPatchManifest) throws -> Data {
        guard manifest.files.count <= maxManifestFiles else {
            throw PlayCoverError.playToolsError(
                "SVC patch file count \(manifest.files.count) exceeds runtime limit \(maxManifestFiles)"
            )
        }
        let totalSites = manifest.files.reduce(0) { $0 + $1.sites.count }
        guard totalSites <= maxManifestSites else {
            throw PlayCoverError.playToolsError(
                "SVC patch site count \(totalSites) exceeds runtime limit \(maxManifestSites)"
            )
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(manifest)
        guard data.count <= maxManifestBytes else {
            throw PlayCoverError.playToolsError(
                "SVC patch manifest size \(data.count) bytes exceeds runtime limit \(maxManifestBytes)"
            )
        }
        return data
    }

    private static func writeManifestData(_ data: Data, to manifestURL: URL) throws {
        let dir = manifestURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try data.write(to: manifestURL, options: .atomic)
    }

    private static func writeManifest(_ manifest: SVCPatchManifest, to manifestURL: URL) throws {
        let data = try encodeValidatedManifest(manifest)
        try writeManifestData(data, to: manifestURL)
    }

    private static func removeManifestIfExists(at manifestURL: URL) throws {
        guard FileManager.default.fileExists(atPath: manifestURL.path) else {
            return
        }
        try FileManager.default.removeItem(at: manifestURL)
    }

    private static func extractSegmentName(
        _ tuple: (
            Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8,
            Int8, Int8, Int8, Int8, Int8, Int8, Int8, Int8
        )
    ) -> String {
        withUnsafeBytes(of: tuple) { raw in
            let prefix = raw.prefix { $0 != 0 }
            return String(bytes: prefix, encoding: .utf8) ?? ""
        }
    }

    private static func loadStruct<T>(_ type: T.Type, from data: Data, at offset: Int) -> T? {
        let size = MemoryLayout<T>.size
        guard offset >= 0, offset + size <= data.count else {
            return nil
        }
        return data.withUnsafeBytes { rawBuffer in
            rawBuffer.baseAddress.map { base in
                base.advanced(by: offset).loadUnaligned(as: T.self)
            }
        }
    }

    private static func loadUInt32LE(from data: Data, at offset: Int) -> UInt32 {
        guard let raw = loadStruct(UInt32.self, from: data, at: offset) else { return 0 }
        return UInt32(littleEndian: raw)
    }

    private static func loadUInt32BE(from data: Data, at offset: Int) -> UInt32 {
        guard let raw = loadStruct(UInt32.self, from: data, at: offset) else { return 0 }
        return UInt32(bigEndian: raw)
    }

    private static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
