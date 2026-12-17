//
//  PlayTools.swift
//  PlayCover
//

import CryptoKit
import Darwin
import Foundation
import MachO
import PlayCoverCore
import Synchronization

// This has so many functionality in it that 250 lines is darn near impossible
public class PlayTools {
    private static let containerBaseURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library")
        .appendingPathComponent("Containers")
        .appendingPathComponent("app.makedie.MacOver")
    private static let frameworksURL = containerBaseURL
        .appendingPathComponent("Frameworks")
    private static let playToolsFramework = frameworksURL
        .appendingPathComponent("PlayTools")
        .appendingPathExtension("framework")
    public static let playToolsPath = playToolsFramework
        .appendingPathComponent("PlayTools")
    private static let legacyPlayToolsPath = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library")
        .appendingPathComponent("Frameworks")
        .appendingPathComponent("PlayTools")
        .appendingPathExtension("framework")
        .appendingPathComponent("PlayTools")
    public static let legacyPlayToolsDylibPaths = [
        legacyPlayToolsPath.path,
        legacyPlayToolsPath.esc
    ]
    private static let akInterfacePath = playToolsFramework
        .appendingPathComponent("PlugIns")
        .appendingPathComponent("AKInterface")
        .appendingPathExtension("bundle")
    private static let bundledPlayToolsFramework = Bundle.main.bundleURL
        .appendingPathComponent("Contents")
        .appendingPathComponent("Frameworks")
        .appendingPathComponent("PlayTools")
        .appendingPathExtension("framework")

    public static var playCoverContainer: URL {
        let playCoverPath = containerBaseURL
        if !FileManager.default.fileExists(atPath: playCoverPath.path) {
            do {
                try FileManager.default.createDirectory(at: playCoverPath,
                                                        withIntermediateDirectories: true,
                                                        attributes: [:])
            } catch {
                PlayCoverDiagnostics.reportError(error)
            }
        }

        return playCoverPath
    }

    private struct InstallState {
        var currentInstallTask: Task<Void, Error>?
        var lastInstallError: Error?
    }

    public typealias FileStatStamp = PlayCoverCore.FileStatStamp

    private struct PlayToolsInstallStamp: Codable, Equatable {
        static let currentSchemaVersion = 1

        let schemaVersion: Int
        let bundledPlayToolsSHA256: String
        let bundledAKInterfaceSHA256: String
        let bundledInfoPlistSHA256: String
        let bundledStringsSHA256: String?
        let installedPlayTools: FileStatStamp
        let installedAKInterface: FileStatStamp
        let bundledPlayToolsStamp: FileStatStamp?
        let bundledAKInterfaceStamp: FileStatStamp?
        let bundledInfoPlistStamp: FileStatStamp?
        let bundledStringsStamp: FileStatStamp?
    }

    private static let installStampURL = frameworksURL.appendingPathComponent(".playtools-install-stamp.json")

    private struct CachedIsInstalledState {
        let ptStamp: FileStatStamp
        let akStamp: FileStatStamp
        let valid: Bool
    }

    private static let isInstalledCache = Mutex<CachedIsInstalledState?>(nil)

    private static func swapDirectory(_ staged: URL, into target: URL, backupDir: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: target.path) {
            if Darwin.renamex_np(staged.path, target.path, UInt32(RENAME_SWAP)) != 0 {
                try fm.moveItem(at: target, to: backupDir)
                do {
                    try fm.moveItem(at: staged, to: target)
                } catch {
                    try? fm.moveItem(at: backupDir, to: target)
                    throw error
                }
            }
        } else {
            try fm.moveItem(at: staged, to: target)
        }
    }

    public static func fileStamp(for url: URL) -> FileStatStamp? {
        PlayCoverCore.FileStatStamp(url: url)
    }

    private static func fileSHA256Hex(at url: URL) throws -> String {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        return POSIXFileIO.sha256Hex(data)
    }

    private static func optionalFileSHA256Hex(at url: URL) -> String? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try? fileSHA256Hex(at: url)
    }

    private static func bundledFrameworkFiles(
        at frameworkURL: URL
    ) -> (playTools: URL, akInterface: URL, infoPlist: URL, strings: URL) {
        let infoURL = frameworkURL.appendingPathComponent("Resources/Info.plist")
        let resolvedInfoURL = FileManager.default.fileExists(atPath: infoURL.path)
            ? infoURL
            : frameworkURL.appendingPathComponent("Info.plist")
        return (
            playTools: frameworkURL.appendingPathComponent("PlayTools"),
            akInterface: frameworkURL
                .appendingPathComponent("PlugIns")
                .appendingPathComponent("AKInterface.bundle/Contents/MacOS/AKInterface"),
            infoPlist: resolvedInfoURL,
            strings: frameworkURL.appendingPathComponent("Resources/Playtools.xcstrings")
        )
    }

    private static func bundledStatStamps(
        at frameworkURL: URL
    ) -> (playTools: FileStatStamp?, akInterface: FileStatStamp?, infoPlist: FileStatStamp?, strings: FileStatStamp?) {
        let files = bundledFrameworkFiles(at: frameworkURL)
        return (
            playTools: fileStamp(for: files.playTools),
            akInterface: fileStamp(for: files.akInterface),
            infoPlist: fileStamp(for: files.infoPlist),
            strings: fileStamp(for: files.strings)
        )
    }

    private static func bundledDigests(
        at frameworkURL: URL
    ) throws -> (playTools: String, akInterface: String, infoPlist: String, strings: String?) {
        let files = bundledFrameworkFiles(at: frameworkURL)
        return (
            playTools: try fileSHA256Hex(at: files.playTools),
            akInterface: try fileSHA256Hex(at: files.akInterface),
            infoPlist: try fileSHA256Hex(at: files.infoPlist),
            strings: optionalFileSHA256Hex(at: files.strings)
        )
    }

    private static let installState = Mutex<InstallState>(InstallState())

    private static func cloneDirectoryTreeNoXattr(from srcDir: URL, to dstDir: URL) -> Bool {
        let fm = FileManager.default
        let srcRoot = srcDir.standardizedFileURL.path
        let dstRoot = dstDir.standardizedFileURL.path
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: srcRoot, isDirectory: &isDir), isDir.boolValue,
              Darwin.mkdir(dstRoot, 0o755) == 0 else {
            return false
        }
        func fail() -> Bool {
            _ = try? fm.removeItem(atPath: dstRoot)
            return false
        }
        guard let relPaths = try? fm.subpathsOfDirectory(atPath: srcRoot) else {
            return fail()
        }
        var deferredDirModes: [(path: String, mode: mode_t)] = []
        for rel in relPaths.sorted() {
            let srcPath = srcRoot + "/" + rel
            let dstPath = dstRoot + "/" + rel
            var st = Darwin.stat()
            guard Darwin.lstat(srcPath, &st) == 0 else { return fail() }
            let modeType = st.st_mode & S_IFMT
            if modeType == S_IFDIR {
                let targetMode = mode_t(st.st_mode & 0o777)
                guard Darwin.mkdir(dstPath, 0o755) == 0 else { return fail() }
                if targetMode != 0o755 {
                    deferredDirModes.append((dstPath, targetMode))
                }
            } else if modeType == S_IFREG || modeType == S_IFLNK {
                guard Darwin.clonefile(srcPath, dstPath, UInt32(CLONE_NOFOLLOW)) == 0 else { return fail() }
            } else {
                return fail()
            }
        }
        Shell.clearExtendedAttributes(at: URL(fileURLWithPath: dstRoot))
        for item in deferredDirModes.reversed() {
            _ = Darwin.chmod(item.path, item.mode)
        }
        return true
    }

    private struct BundleComponentStamp: Equatable {
        let exec: FileStatStamp
        let info: FileStatStamp
        let codeResources: FileStatStamp
    }

    private static let verifiedComponentBundleStamps = Mutex<[String: BundleComponentStamp]>([:])

    private static func componentStamp(
        execURL: URL,
        infoURL: URL,
        codeResourcesURL: URL
    ) -> BundleComponentStamp? {
        guard let exec = fileStamp(for: execURL),
              let info = fileStamp(for: infoURL),
              let codeRes = fileStamp(for: codeResourcesURL) else {
            return nil
        }
        return BundleComponentStamp(exec: exec, info: info, codeResources: codeRes)
    }

    private static func canUsePresignedComponentBundle(
        at installedBundle: URL,
        execURL: URL,
        infoURL: URL,
        codeResourcesURL: URL
    ) -> Bool {
        guard let stamp = componentStamp(
            execURL: execURL,
            infoURL: infoURL,
            codeResourcesURL: codeResourcesURL
        ) else {
            return false
        }
        let key = installedBundle.standardizedFileURL.path
        let cachedMatch = verifiedComponentBundleStamps.withLock { $0[key] == stamp }
        if cachedMatch {
            return true
        }
        do {
            try Shell.verifyAppSignature(installedBundle, validateResources: true)
            verifiedComponentBundleStamps.withLock { $0[key] = stamp }
            return true
        } catch {
            return false
        }
    }

    private static func filesMatchFast(source: URL, target: URL) -> Bool {
        var srcStat = stat()
        var dstStat = stat()
        guard stat(source.path, &srcStat) == 0, stat(target.path, &dstStat) == 0 else {
            return false
        }
        guard srcStat.st_size == dstStat.st_size else {
            return false
        }
        if srcStat.st_mtimespec.tv_sec == dstStat.st_mtimespec.tv_sec &&
            srcStat.st_mtimespec.tv_nsec == dstStat.st_mtimespec.tv_nsec {
            return true
        }
        return FileManager.default.contentsEqual(atPath: source.path, andPath: target.path)
    }

    private static func validateFrameworkBundle(at frameworkURL: URL) throws {
        let fm = FileManager.default
        let binaryURL = frameworkURL.appendingPathComponent("PlayTools")
        let akBundleURL = frameworkURL
            .appendingPathComponent("PlugIns")
            .appendingPathComponent("AKInterface")
            .appendingPathExtension("bundle")

        guard fm.fileExists(atPath: binaryURL.path),
              fm.fileExists(atPath: akBundleURL.path),
              try Macho.isMachoValidArch(binaryURL) else {
            throw PlayCoverError.playToolsError(
                "Bundled PlayTools.framework is incomplete or has an invalid Mach-O binary."
            )
        }

        do {
            try Shell.verifyAppSignature(frameworkURL)
        } catch {
            try Shell.signMacho(akBundleURL)
            try Shell.signMacho(frameworkURL)
            try Shell.verifyAppSignature(frameworkURL)
        }
    }

    @discardableResult
    public static func ensureSystemInstall(
        bundledFrameworkURL: URL? = nil,
        installedFrameworkURL: URL? = nil,
        stampURL: URL? = nil,
        validator: ((URL) throws -> Void)? = nil
    ) throws -> Bool {
        let interval = PerformanceSignpost.beginInterval("PlayToolsEnsureSystemInstall")
        defer { PerformanceSignpost.endInterval("PlayToolsEnsureSystemInstall", interval) }

        let resolvedBundledURL = bundledFrameworkURL ?? Self.bundledPlayToolsFramework
        let resolvedInstalledURL = installedFrameworkURL ?? Self.playToolsFramework

        let fm = FileManager.default
        let resolvedStampURL = stampURL
            ?? resolvedInstalledURL.deletingLastPathComponent().appendingPathComponent(".playtools-install-stamp.json")
        let targetParentURL = resolvedInstalledURL.deletingLastPathComponent()

        guard fm.fileExists(atPath: resolvedBundledURL.path) else {
            throw PlayCoverError.playToolsError(
                "Bundled PlayTools.framework not found inside MacOver.app."
            )
        }

        let installedExecURL = resolvedInstalledURL.appendingPathComponent("PlayTools")
        let installedAKURL = resolvedInstalledURL
            .appendingPathComponent("PlugIns")
            .appendingPathComponent("AKInterface.bundle/Contents/MacOS/AKInterface")
        let currentBundledStamps = bundledStatStamps(at: resolvedBundledURL)
        let savedStamp: PlayToolsInstallStamp?
        if let stampData = try? Data(contentsOf: resolvedStampURL) {
            savedStamp = try? JSONDecoder().decode(PlayToolsInstallStamp.self, from: stampData)
        } else {
            savedStamp = nil
        }
        let installedPTStampNow = fileStamp(for: installedExecURL)
        let installedAKStampNow = fileStamp(for: installedAKURL)

        if fm.fileExists(atPath: resolvedInstalledURL.path),
           let savedStamp,
           savedStamp.schemaVersion == PlayToolsInstallStamp.currentSchemaVersion,
           let installedPTStamp = installedPTStampNow,
           let installedAKStamp = installedAKStampNow,
           savedStamp.installedPlayTools == installedPTStamp,
           savedStamp.installedAKInterface == installedAKStamp,
           let expectedPTStamp = savedStamp.bundledPlayToolsStamp,
           let expectedAKStamp = savedStamp.bundledAKInterfaceStamp,
           let expectedInfoStamp = savedStamp.bundledInfoPlistStamp,
           expectedPTStamp == currentBundledStamps.playTools,
           expectedAKStamp == currentBundledStamps.akInterface,
           expectedInfoStamp == currentBundledStamps.infoPlist,
           savedStamp.bundledStringsStamp == currentBundledStamps.strings {
            return false
        }

        let sourceDigests = try bundledDigests(at: resolvedBundledURL)

        if fm.fileExists(atPath: resolvedInstalledURL.path),
           let installedPTStamp = installedPTStampNow,
           let installedAKStamp = installedAKStampNow,
           let savedStamp,
           savedStamp.schemaVersion == PlayToolsInstallStamp.currentSchemaVersion,
           savedStamp.bundledPlayToolsSHA256 == sourceDigests.playTools,
           savedStamp.bundledAKInterfaceSHA256 == sourceDigests.akInterface,
           savedStamp.bundledInfoPlistSHA256 == sourceDigests.infoPlist,
           savedStamp.bundledStringsSHA256 == sourceDigests.strings,
           savedStamp.installedPlayTools == installedPTStamp,
           savedStamp.installedAKInterface == installedAKStamp {
            return false
        }

        PlayCoverDiagnostics.log("Installing PlayTools")
        if !fm.fileExists(atPath: targetParentURL.path) {
            try fm.createDirectory(
                atPath: targetParentURL.path,
                withIntermediateDirectories: true,
                attributes: [:]
            )
        }

        let stagingDir = targetParentURL.appendingPathComponent(
            ".PlayTools.staging-\(UUID().uuidString)",
            isDirectory: true
        )
        let stagedFramework = stagingDir.appendingPathComponent(
            resolvedInstalledURL.lastPathComponent,
            isDirectory: true
        )
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: stagingDir)
        }

        PlayCoverDiagnostics.log("Staging PlayTools in Frameworks")
        try fm.copyItem(at: resolvedBundledURL, to: stagedFramework)
        Shell.clearExtendedAttributes(at: stagedFramework)
        if let validator {
            try validator(stagedFramework)
        } else {
            try validateFrameworkBundle(at: stagedFramework)
        }

        try swapDirectory(
            stagedFramework,
            into: resolvedInstalledURL,
            backupDir: stagingDir.appendingPathComponent("PlayTools.framework.backup", isDirectory: true)
        )

        if let installedPTStamp = fileStamp(for: installedExecURL),
           let installedAKStamp = fileStamp(for: installedAKURL) {
            let stamp = PlayToolsInstallStamp(
                schemaVersion: PlayToolsInstallStamp.currentSchemaVersion,
                bundledPlayToolsSHA256: sourceDigests.playTools,
                bundledAKInterfaceSHA256: sourceDigests.akInterface,
                bundledInfoPlistSHA256: sourceDigests.infoPlist,
                bundledStringsSHA256: sourceDigests.strings,
                installedPlayTools: installedPTStamp,
                installedAKInterface: installedAKStamp,
                bundledPlayToolsStamp: currentBundledStamps.playTools,
                bundledAKInterfaceStamp: currentBundledStamps.akInterface,
                bundledInfoPlistStamp: currentBundledStamps.infoPlist,
                bundledStringsStamp: currentBundledStamps.strings
            )
            if let encoded = try? JSONEncoder().encode(stamp) {
                try? encoded.write(to: resolvedStampURL, options: .atomic)
            }
        }
        isInstalledCache.withLock { $0 = nil }

        return true
    }

    public static let installedBuiltInPluginsDirectory = frameworksURL
        .appendingPathComponent("BuiltInPlugins", isDirectory: true)
    public static let installedBuiltInCoverUseBridgeDirectory = installedBuiltInPluginsDirectory
        .appendingPathComponent("CoverUseBridge", isDirectory: true)

    private struct BuiltInPluginInstallStamp: Codable, Equatable {
        static let currentSchemaVersion = 1

        let schemaVersion: Int
        let sourceManifestSHA256: String
        let sourceDylibSHA256: String
        let installedManifest: FileStatStamp
        let installedDylib: FileStatStamp
        let sourceManifestStat: FileStatStamp?
        let sourceDylibStat: FileStatStamp?
    }

    private struct UserPluginsSyncEntry: Codable, Equatable {
        let relativePath: String
        let sourceSHA256: String
        let targetStat: FileStatStamp
        let sourceStat: FileStatStamp?

        init(
            relativePath: String,
            sourceSHA256: String,
            targetStat: FileStatStamp,
            sourceStat: FileStatStamp? = nil
        ) {
            self.relativePath = relativePath
            self.sourceSHA256 = sourceSHA256
            self.targetStat = targetStat
            self.sourceStat = sourceStat
        }
    }

    private struct UserPluginsSyncManifest: Codable, Equatable {
        static let currentSchemaVersion = 1
        static let fileName = ".macover-plugins-sync.json"

        let schemaVersion: Int
        let entries: [UserPluginsSyncEntry]
    }

    private static func enumerateRelativeFiles(in directory: URL) -> [(relativePath: String, url: URL)] {
        let fm = FileManager.default
        let basePath = directory.standardizedFileURL.path
        var results: [(relativePath: String, url: URL)] = []
        guard let enumerator = fm.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return results
        }
        for case let item as URL in enumerator {
            let itemIsDir = (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if itemIsDir { continue }
            let fullPath = item.standardizedFileURL.path
            let rel = fullPath.hasPrefix(basePath + "/")
                ? String(fullPath.dropFirst(basePath.count + 1))
                : item.lastPathComponent
            results.append((relativePath: rel, url: item))
        }
        return results
    }

    public static func directoryTreeDigest(at directory: URL) -> String? {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDir), isDir.boolValue else {
            return nil
        }
        let items = enumerateRelativeFiles(in: directory)
            .compactMap { entry in fileStamp(for: entry.url).map { (rel: entry.relativePath, stat: $0) } }
            .sorted { $0.rel < $1.rel }
        var hasher = SHA256()
        for item in items {
            let line = "\(item.rel)|\(item.stat.inode):\(item.stat.size):\(item.stat.mtimeSec).\(item.stat.mtimeNSec)\n"
            hasher.update(data: Data(line.utf8))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    @discardableResult
    public static func ensureBuiltInCoverUseBridgeInstalled(
        bundledBridgeDirectory: URL? = nil,
        installedBridgeDirectory: URL? = nil,
        signMacho: (URL) throws -> Void = { try Shell.signMacho($0) }
    ) throws -> URL? {
        guard let sourceDir = bundledBridgeDirectory ?? builtInCoverUseBridgeDirectory() else {
            return nil
        }
        let targetDir = installedBridgeDirectory ?? installedBuiltInCoverUseBridgeDirectory
        let fm = FileManager.default
        let srcManifest = sourceDir.appendingPathComponent("PluginManifest.json")
        let srcDylib = sourceDir.appendingPathComponent("CoverUseBridge.dylib")
        guard fm.fileExists(atPath: srcManifest.path), fm.fileExists(atPath: srcDylib.path) else {
            return nil
        }

        let stampURL = targetDir.appendingPathComponent(".bridge-install-stamp.json")
        let dstManifest = targetDir.appendingPathComponent("PluginManifest.json")
        let dstDylib = targetDir.appendingPathComponent("CoverUseBridge.dylib")
        let srcManifestStamp = fileStamp(for: srcManifest)
        let srcDylibStamp = fileStamp(for: srcDylib)
        let savedBridgeStamp: BuiltInPluginInstallStamp? = {
            guard let savedData = try? Data(contentsOf: stampURL) else { return nil }
            return try? JSONDecoder().decode(BuiltInPluginInstallStamp.self, from: savedData)
        }()

        if let saved = savedBridgeStamp,
           saved.schemaVersion == BuiltInPluginInstallStamp.currentSchemaVersion,
           let curManifestStamp = fileStamp(for: dstManifest),
           let curDylibStamp = fileStamp(for: dstDylib),
           saved.installedManifest == curManifestStamp,
           saved.installedDylib == curDylibStamp,
           let expectedSrcManifest = saved.sourceManifestStat,
           let expectedSrcDylib = saved.sourceDylibStat,
           expectedSrcManifest == srcManifestStamp,
           expectedSrcDylib == srcDylibStamp {
            return targetDir
        }

        let srcManifestHash = try fileSHA256Hex(at: srcManifest)
        let srcDylibHash = try fileSHA256Hex(at: srcDylib)

        if let saved = savedBridgeStamp,
           saved.schemaVersion == BuiltInPluginInstallStamp.currentSchemaVersion,
           saved.sourceManifestSHA256 == srcManifestHash,
           saved.sourceDylibSHA256 == srcDylibHash,
           let curManifestStamp = fileStamp(for: dstManifest),
           let curDylibStamp = fileStamp(for: dstDylib),
           saved.installedManifest == curManifestStamp,
           saved.installedDylib == curDylibStamp {
            return targetDir
        }

        let parentDir = targetDir.deletingLastPathComponent()
        try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
        let stagingDir = parentDir.appendingPathComponent(
            ".\(targetDir.lastPathComponent).staging-\(UUID().uuidString)",
            isDirectory: true
        )
        let stagedTarget = stagingDir.appendingPathComponent(targetDir.lastPathComponent, isDirectory: true)
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stagingDir) }

        try fm.copyItem(at: sourceDir, to: stagedTarget)
        Shell.clearExtendedAttributes(at: stagedTarget)
        let stagedDylib = stagedTarget.appendingPathComponent("CoverUseBridge.dylib")
        let stagedManifest = stagedTarget.appendingPathComponent("PluginManifest.json")
        try stagedDylib.fixExecutable()
        try signMacho(stagedDylib)

        if let mStamp = fileStamp(for: stagedManifest), let dStamp = fileStamp(for: stagedDylib) {
            let stamp = BuiltInPluginInstallStamp(
                schemaVersion: BuiltInPluginInstallStamp.currentSchemaVersion,
                sourceManifestSHA256: srcManifestHash,
                sourceDylibSHA256: srcDylibHash,
                installedManifest: mStamp,
                installedDylib: dStamp,
                sourceManifestStat: srcManifestStamp,
                sourceDylibStat: srcDylibStamp
            )
            if let encoded = try? JSONEncoder().encode(stamp) {
                let stagedStampURL = stagedTarget.appendingPathComponent(".bridge-install-stamp.json")
                try? encoded.write(to: stagedStampURL, options: .atomic)
            }
        }

        try swapDirectory(
            stagedTarget,
            into: targetDir,
            backupDir: stagingDir.appendingPathComponent("backup", isDirectory: true)
        )

        return targetDir
    }

    private static func performStagedSystemInstall() throws {
        _ = try ensureSystemInstall()
        guard try isInstalled() else {
            throw PlayCoverError.playToolsError(
                "PlayTools.framework verification failed after installation."
            )
        }
    }

    @discardableResult
    private static func startOrJoinSystemInstall(reportError: Bool) -> Task<Void, Error> {
        installState.withLock { state in
            if let existing = state.currentInstallTask {
                return existing
            }
            let task = Task.detached(priority: .userInitiated) {
                defer {
                    installState.withLock { inner in
                        inner.currentInstallTask = nil
                    }
                }
                do {
                    try performStagedSystemInstall()
                    installState.withLock { inner in
                        inner.lastInstallError = nil
                    }
                } catch {
                    installState.withLock { inner in
                        inner.lastInstallError = error
                    }
                    PlayCoverDiagnostics.log("PlayTools installation failed: \(error)", isError: true)
                    if reportError {
                        PlayCoverDiagnostics.reportError(error)
                    }
                    throw error
                }
            }
            state.currentInstallTask = task
            return task
        }
    }

    public static func installOnSystem() {
        _ = startOrJoinSystemInstall(reportError: true)
    }

    public static func waitForSystemInstall() async {
        let activeTask = installState.withLock { $0.currentInstallTask }

        if let activeTask {
            _ = try? await activeTask.value
            return
        }

        if (try? isInstalled()) != true {
            let retryTask = startOrJoinSystemInstall(reportError: false)
            _ = try? await retryTask.value
        }
    }

    public static func systemInstallFailure() -> Error? {
        installState.withLock { $0.lastInstallError }
    }

    @concurrent
    public static func installInIPA(
        _ exec: URL,
        appInfo: AppInfo? = nil,
        signBundle: Bool = true,
        skipMainBinaryInjection: Bool = false
    ) async throws {
        await waitForSystemInstall()
        if !skipMainBinaryInjection {
            _ = try Macho.removeLoadCommand(
                at: exec,
                dylibPaths: legacyPlayToolsDylibPaths
            )
            try Macho.injectLoadCommand(
                at: exec,
                cmdType: UInt32(LC_LOAD_DYLIB),
                dylibPath: playToolsPath.path
            )
        }

        let payload = exec.deletingLastPathComponent()
        try installPluginInIPA(payload)

        let resolvedBundleID: String
        if let appInfo {
            resolvedBundleID = appInfo.bundleIdentifier
        } else {
            let info = AppInfo(contentsOf: payload.appendingPathComponent("Info")
                                                  .appendingPathExtension("plist"))
            resolvedBundleID = info.bundleIdentifier
        }
        try syncUserDylibs(bundleIdentifier: resolvedBundleID, into: exec)

        if signBundle {
            try Shell.signApp(exec)
        }
    }

    @discardableResult
    public static func installPluginInIPA(_ payload: URL) throws -> Bool {
        // Playtools localization strings live inside PlayTools.framework Resources and are resolved
        // via Bundle(for: PlayCover.self), so we must not inject .lproj directories into the guest app bundle.
        try installComponentBundles(into: payload)
    }

    @discardableResult
    public static func installComponentBundles(into payload: URL) throws -> Bool {
        var modified = false
        let fm = FileManager.default
        let pluginsSource = bundledPlayToolsFramework.appendingPathComponent("PlugIns")
        let pluginsTarget = payload.appendingPathComponent("PlugIns")
        try fm.createDirectory(at: pluginsTarget, withIntermediateDirectories: true)

        let bundleNames = try fm.contentsOfDirectory(atPath: pluginsSource.path)
        let bundles = bundleNames
            .map { pluginsSource.appendingPathComponent($0) }
            .filter { $0.pathExtension == "bundle" }

        for bundleSource in bundles {
            let bundleTarget = pluginsTarget.appendingPathComponent(bundleSource.lastPathComponent)
            let execName = bundleSource.deletingPathExtension().lastPathComponent
            let srcExec = bundleSource.appendingPathComponent("Contents/MacOS").appendingPathComponent(execName)
            let dstExec = bundleTarget.appendingPathComponent("Contents/MacOS").appendingPathComponent(execName)
            let srcInfo = bundleSource.appendingPathComponent("Contents/Info.plist")
            let dstInfo = bundleTarget.appendingPathComponent("Contents/Info.plist")

            if fm.fileExists(atPath: dstExec.path),
               filesMatchFast(source: srcExec, target: dstExec),
               filesMatchFast(source: srcInfo, target: dstInfo),
               let perms = (try? fm.attributesOfItem(atPath: dstExec.path)[.posixPermissions] as? NSNumber)?.intValue,
               (perms & 0o111) != 0 {
                continue
            }

            if fm.fileExists(atPath: bundleTarget.path) {
                try fm.removeItem(at: bundleTarget)
            }
            let installedBundleSource = playToolsFramework
                .appendingPathComponent("PlugIns")
                .appendingPathComponent(bundleSource.lastPathComponent)
            let installedExecSource = installedBundleSource
                .appendingPathComponent("Contents/MacOS")
                .appendingPathComponent(execName)
            let installedInfoSource = installedBundleSource.appendingPathComponent("Contents/Info.plist")
            let installedCodeResSource = installedBundleSource
                .appendingPathComponent("Contents/_CodeSignature/CodeResources")
            let srcCodeRes = bundleSource.appendingPathComponent("Contents/_CodeSignature/CodeResources")
            if canUsePresignedComponentBundle(
                at: installedBundleSource,
                execURL: installedExecSource,
                infoURL: installedInfoSource,
                codeResourcesURL: installedCodeResSource
            ),
               filesMatchFast(source: srcExec, target: installedExecSource),
               filesMatchFast(source: srcInfo, target: installedInfoSource),
               filesMatchFast(source: srcCodeRes, target: installedCodeResSource),
               cloneDirectoryTreeNoXattr(from: installedBundleSource, to: bundleTarget) {
                var dstSt = stat()
                if stat(dstExec.path, &dstSt) == 0, (dstSt.st_mode & 0o111) != 0 {
                    modified = true
                    continue
                }
                try? fm.removeItem(at: bundleTarget)
            }
            try fm.copyItem(at: bundleSource, to: bundleTarget)
            Shell.clearExtendedAttributes(at: bundleTarget)
            try bundleTarget.fixExecutable()
            try Shell.signMacho(bundleTarget)
            modified = true
        }
        return modified
    }

    public static func copyAsset(source: URL? = nil, target: URL, directoryName: String,
                                 component: String, pathExtension: String) throws -> URL {
        try copyAssetIfChanged(source: source ?? bundledPlayToolsFramework,
                               target: target,
                               directoryName: directoryName,
                               component: component,
                               pathExtension: pathExtension).url
    }

    private static func copyAssetIfChanged(
        source: URL = bundledPlayToolsFramework,
        target: URL,
        directoryName: String,
        component: String,
        pathExtension: String
    ) throws -> (url: URL, changed: Bool) {
        let fm = FileManager.default
        let directory = target.appendingPathComponent(directoryName)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)

        let targetFile = directory
            .appendingPathComponent(component)
            .appendingPathExtension(pathExtension)

        let sourceFile = source
            .appendingPathComponent(directoryName)
            .appendingPathComponent(component)
            .appendingPathExtension(pathExtension)
        if fm.fileExists(atPath: targetFile.path) &&
            filesMatchFast(source: sourceFile, target: targetFile) {
            return (targetFile, false)
        }
        do {
            try fm.copyItem(at: sourceFile, to: targetFile)
        } catch {
            try fm.removeItem(at: targetFile)
            try fm.copyItem(at: sourceFile, to: targetFile)
        }
        Shell.clearExtendedAttributes(at: targetFile)
        return (targetFile, true)
    }

    public static func injectInIPA(_ exec: URL, payload: URL) throws {
        try Macho.injectLoadCommand(
            at: exec,
            cmdType: UInt32(LC_LOAD_DYLIB),
            dylibPath: "@executable_path/Frameworks/PlayTools.dylib"
        )

        let frameworksDir = payload.appendingPathComponent("Frameworks")
        if !FileManager.default.fileExists(atPath: frameworksDir.path) {
            try FileManager.default.createDirectory(
                at: frameworksDir,
                withIntermediateDirectories: true
            )
        }

        let libraryTarget = frameworksDir
            .appendingPathComponent("PlayTools")
            .appendingPathExtension("dylib")

        let tools = bundledPlayToolsFramework
            .appendingPathComponent("PlayTools")

        if FileManager.default.fileExists(atPath: libraryTarget.path) {
            try FileManager.default.removeItem(at: libraryTarget)
        }
        try FileManager.default.copyItem(at: tools, to: libraryTarget)
        Shell.clearExtendedAttributes(at: libraryTarget)
        try libraryTarget.fixExecutable()
        try installPluginInIPA(payload)
    }

    private static func resolveAppBundleAndInfo(
        for exec: URL,
        appBundleURL: URL?,
        bundleIdentifier: String?
    ) -> (bundleURL: URL, bundleID: String) {
        let resolvedBundleURL: URL
        if let appBundleURL {
            resolvedBundleURL = appBundleURL
        } else {
            let parent = exec.deletingLastPathComponent()
            let grandParent = parent.deletingLastPathComponent()
            if parent.lastPathComponent == "MacOS" && grandParent.lastPathComponent == "Contents" {
                resolvedBundleURL = grandParent.deletingLastPathComponent()
            } else {
                resolvedBundleURL = parent
            }
        }
        if let bundleIdentifier, !bundleIdentifier.isEmpty {
            return (resolvedBundleURL, bundleIdentifier)
        }
        let directInfo = resolvedBundleURL.appendingPathComponent("Info.plist")
        let contentsInfo = resolvedBundleURL.appendingPathComponent("Contents/Info.plist")
        for plistURL in [directInfo, contentsInfo] where FileManager.default.fileExists(atPath: plistURL.path) {
            let parsedID = AppInfo(contentsOf: plistURL).bundleIdentifier
            if !parsedID.isEmpty {
                return (resolvedBundleURL, parsedID)
            }
        }
        return (resolvedBundleURL, "")
    }

    @concurrent
    public static func removeFromApp(
        _ exec: URL,
        appBundleURL: URL? = nil,
        bundleIdentifier: String? = nil,
        svcManifestURL: URL? = nil,
        signMacho: @Sendable (URL) throws -> Void = { try Shell.signMacho($0) },
        signApp: @Sendable (URL) throws -> Void = { try Shell.signApp($0) }
    ) async {
        do {
            let resolved = resolveAppBundleAndInfo(
                for: exec,
                appBundleURL: appBundleURL,
                bundleIdentifier: bundleIdentifier
            )
            let resolvedManifestURL: URL?
            if let svcManifestURL {
                resolvedManifestURL = svcManifestURL
            } else if !resolved.bundleID.isEmpty {
                resolvedManifestURL = playCoverContainer
                    .appendingPathComponent("SVCPatches")
                    .appendingPathComponent("\(resolved.bundleID).json")
            } else {
                resolvedManifestURL = nil
            }
            if let resolvedManifestURL {
                let svcResult = try InlineSyscallPatcher.reconcile(
                    appBundleURL: resolved.bundleURL,
                    bundleIdentifier: resolved.bundleID,
                    manifestURL: resolvedManifestURL,
                    enabled: false
                )
                if svcResult.modified {
                    let execCanonical = exec.standardizedFileURL.resolvingSymlinksInPath()
                    for modifiedURL in svcResult.modifiedBinaryURLs where
                        modifiedURL.standardizedFileURL.resolvingSymlinksInPath() != execCanonical {
                        try signMacho(modifiedURL)
                    }
                }
            }

            try Macho.removeLoadCommand(
                at: exec,
                dylibPaths: [playToolsPath.path, playToolsPath.esc]
                    + legacyPlayToolsDylibPaths
                    + ["@executable_path/Frameworks/PlayTools.dylib"]
            )

            let fm = FileManager.default
            let appDir = exec.deletingLastPathComponent()
            let pluginsUrl = appDir.appendingPathComponent("PlugIns")
            let akInterfaceUrl = pluginsUrl.appendingPathComponent("AKInterface.bundle")

            if fm.fileExists(atPath: akInterfaceUrl.path) {
                try fm.removeItem(at: akInterfaceUrl)
            }
            if fm.fileExists(atPath: pluginsUrl.path),
               let remaining = try? fm.contentsOfDirectory(atPath: pluginsUrl.path),
               remaining.isEmpty {
                try fm.removeItem(at: pluginsUrl)
            }

            if let contents = try? fm.contentsOfDirectory(
                at: appDir,
                includingPropertiesForKeys: nil,
                options: []
            ) {
                for item in contents where item.pathExtension == "lproj" {
                    let stringsUrl = item.appendingPathComponent("Playtools.strings")
                    if fm.fileExists(atPath: stringsUrl.path) {
                        try fm.removeItem(at: stringsUrl)
                    }
                }
            }

            let userPluginsUrl = appDir
                .appendingPathComponent("Frameworks")
                .appendingPathComponent("UserPlugins")
            if fm.fileExists(atPath: userPluginsUrl.path) {
                try fm.removeItem(at: userPluginsUrl)
            }

            try signApp(exec)
        } catch {
            PlayCoverDiagnostics.reportError(error)
        }
    }

    public static func installedInExec(atURL url: URL) throws -> Bool {
        let binary = try Macho.readHeaderSlice(at: url)
        var result = false
        _ = try Macho.iterateLoadCommands(binary: binary) { offset, shouldSwap in
            let loadCommand = try binary.extract(load_command.self, offset: offset,
                                                 swap: shouldSwap ? { MachOByteSwap.swapLoadCommand(&$0) } : nil)
            if loadCommand.cmd == UInt32(LC_LOAD_DYLIB) {
                let (_, dylibName) = try Macho.extractDylibCommand(
                    from: binary,
                    at: offset,
                    cmdSize: Int(loadCommand.cmdsize),
                    shouldSwap: shouldSwap
                )
                if dylibName == playToolsPath.path || dylibName == playToolsPath.esc {
                    result = true
                    return true
                }
            }
            return false
        }
        return result
    }

    public static func isInstalled() throws -> Bool {
        guard let ptStamp = fileStamp(for: playToolsPath),
              let akStamp = fileStamp(for: akInterfacePath) else {
            isInstalledCache.withLock { $0 = nil }
            return false
        }
        if let cached = isInstalledCache.withLock({ $0 }),
           cached.ptStamp == ptStamp,
           cached.akStamp == akStamp {
            return cached.valid
        }
        let valid = try Macho.isMachoValidArch(playToolsPath)
        isInstalledCache.withLock {
            $0 = CachedIsInstalledState(ptStamp: ptStamp, akStamp: akStamp, valid: valid)
        }
        return valid
    }

    // User plugins loading
    public static func userPluginsStoreURL(bundleIdentifier: String) -> URL {
        playCoverContainer
            .appendingPathComponent("PlayTools")
            .appendingPathComponent("UserPlugins")
            .appendingPathComponent(bundleIdentifier)
    }

    public static func userDylibs(bundleIdentifier: String) -> [URL] {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: userPluginsStoreURL(bundleIdentifier: bundleIdentifier), includingPropertiesForKeys: nil) else {
            return []
        }
        return files.filter { $0.pathExtension == "dylib" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private static func isSafeUserDylibFileName(_ name: String) -> Bool {
        guard !name.isEmpty,
              name != ".",
              name != "..",
              !name.hasPrefix("."),
              name.hasSuffix(".dylib"),
              !name.contains("/"),
              !name.contains("\\"),
              !name.contains(".."),
              !name.contains("\0") else {
            return false
        }
        return true
    }

    public static func addUserDylib(at sourceURL: URL, bundleIdentifier: String, appExecutable: URL) throws {
        _ = appExecutable
        guard Shell.isValidBundleIdentifier(bundleIdentifier),
              isSafeUserDylibFileName(sourceURL.lastPathComponent) else {
            throw PlayCoverError.invalidUserDylib
        }
        let store = userPluginsStoreURL(bundleIdentifier: bundleIdentifier)
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)

        let canonical = store.appendingPathComponent(sourceURL.lastPathComponent)
        guard canonical.standardizedFileURL.deletingLastPathComponent() == store.standardizedFileURL else {
            throw PlayCoverError.invalidUserDylib
        }
        if FileManager.default.fileExists(atPath: canonical.path) {
            try FileManager.default.removeItem(at: canonical)
        }
        try FileManager.default.copyItem(at: sourceURL, to: canonical)
        try? FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: 0o755)],
            ofItemAtPath: canonical.path
        )

        do {
            // Validate & convert the plugin
            if try !Macho.isMachoValidArch(canonical) {
                try Macho.convertMacho(canonical)
            }
        } catch {
            try? FileManager.default.removeItem(at: canonical)
            throw PlayCoverError.invalidUserDylib
        }

        // Downloaded files carry quarantine/provenance flags that block dlopen(); best-effort clear them.
        Shell.clearExtendedAttributes(at: canonical)

        let stem = sourceURL.deletingPathExtension().lastPathComponent
        let sourceDir = sourceURL.deletingLastPathComponent()
        let destManifest = store.appendingPathComponent("\(stem).manifest.json")
        let sidecarCandidate = sourceDir.appendingPathComponent("\(stem).manifest.json")
        let bundleManifestCandidate = sourceDir.appendingPathComponent("PluginManifest.json")
        let fm = FileManager.default

        let manifestSource: URL?
        if fm.fileExists(atPath: sidecarCandidate.path) {
            manifestSource = sidecarCandidate
        } else if fm.fileExists(atPath: bundleManifestCandidate.path),
                  let manifestData = try? Data(contentsOf: bundleManifestCandidate),
                  let manifestObj = (try? JSONSerialization.jsonObject(with: manifestData)) as? [String: Any],
                  (manifestObj["entrypoint"] as? String) == sourceURL.lastPathComponent {
            manifestSource = bundleManifestCandidate
        } else {
            manifestSource = nil
        }
        if let manifestSource {
            if fm.fileExists(atPath: destManifest.path) {
                try? fm.removeItem(at: destManifest)
            }
            try fm.copyItem(at: manifestSource, to: destManifest)
            Shell.clearExtendedAttributes(at: destManifest)
        }
        // Defer copying into <App>.app/Frameworks/UserPlugins and bundle re-signing to PlayApp.launch
        // so the installed bundle's code signature is never broken in place.
    }

    public static func removeUserDylib(named name: String, bundleIdentifier: String, appExecutable: URL) throws {
        _ = appExecutable
        guard Shell.isValidBundleIdentifier(bundleIdentifier),
              isSafeUserDylibFileName(name) else {
            return
        }
        let store = userPluginsStoreURL(bundleIdentifier: bundleIdentifier)
        let canonical = store.appendingPathComponent(name)
        guard canonical.standardizedFileURL.deletingLastPathComponent() == store.standardizedFileURL else {
            return
        }
        if FileManager.default.fileExists(atPath: canonical.path) {
            try FileManager.default.removeItem(at: canonical)
        }
        let stem = URL(fileURLWithPath: name).deletingPathExtension().lastPathComponent
        if !stem.isEmpty, !stem.hasPrefix("."), !stem.contains("..") {
            let sidecarManifest = store.appendingPathComponent("\(stem).manifest.json")
            if sidecarManifest.standardizedFileURL.deletingLastPathComponent() == store.standardizedFileURL,
               FileManager.default.fileExists(atPath: sidecarManifest.path) {
                try FileManager.default.removeItem(at: sidecarManifest)
            }
        }
        // Defer bundle unstage + re-sign to PlayApp.launch so the installed bundle stays cleanly signed.
    }

    public static func builtInCoverUseBridgeDirectory(bundle: Bundle = .main) -> URL? {
        guard let dir = bundle.resourceURL?
            .appendingPathComponent("BuiltInPlugins", isDirectory: true)
            .appendingPathComponent("CoverUseBridge", isDirectory: true) else {
            return nil
        }
        let fm = FileManager.default
        let manifest = dir.appendingPathComponent("PluginManifest.json")
        let dylib = dir.appendingPathComponent("CoverUseBridge.dylib")
        guard fm.fileExists(atPath: manifest.path),
              fm.fileExists(atPath: dylib.path) else {
            return nil
        }
        return dir
    }

    // Resync
    @discardableResult
    public static func syncUserDylibs(
        bundleIdentifier: String,
        into appExecutable: URL,
        extraPluginDirectories: [URL] = []
    ) throws -> Bool {
        let targetDirectory = appExecutable.deletingLastPathComponent()
            .appendingPathComponent("Frameworks")
            .appendingPathComponent("UserPlugins")

        return try syncUserPlugins(
            from: userPluginsStoreURL(bundleIdentifier: bundleIdentifier),
            into: targetDirectory,
            extraPluginDirectories: extraPluginDirectories
        )
    }

    @discardableResult
    public static func syncUserPlugins(
        from storeDirectory: URL,
        into targetDirectory: URL,
        extraPluginDirectories: [URL] = [],
        signMacho: (URL) throws -> Void = { try Shell.signMacho($0) }
    ) throws -> Bool {
        let fm = FileManager.default
        var topDylibs: [URL] = []
        var topManifests: [URL] = []
        var pluginDirs: [URL] = []

        if let entries = try? fm.contentsOfDirectory(
            at: storeDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) {
            for entry in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let isDir = (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                if isDir {
                    if fm.fileExists(atPath: entry.appendingPathComponent("PluginManifest.json").path) {
                        pluginDirs.append(entry)
                    }
                } else if entry.pathExtension == "dylib" {
                    topDylibs.append(entry)
                } else if entry.lastPathComponent.hasSuffix(".manifest.json") {
                    topManifests.append(entry)
                }
            }
        }

        for extraDir in extraPluginDirectories {
            let manifestCandidate = extraDir.appendingPathComponent("PluginManifest.json")
            if fm.fileExists(atPath: manifestCandidate.path) &&
                !pluginDirs.contains(where: { $0.lastPathComponent == extraDir.lastPathComponent }) {
                pluginDirs.append(extraDir)
            }
        }

        let hasAny = !topDylibs.isEmpty || !topManifests.isEmpty || !pluginDirs.isEmpty
        if !hasAny {
            if fm.fileExists(atPath: targetDirectory.path) {
                try fm.removeItem(at: targetDirectory)
                return true
            }
            return false
        }

        let layout = PluginSyncLayout(topDylibs: topDylibs, topManifests: topManifests, pluginDirs: pluginDirs)
        let expectedSourceFiles = collectExpectedPluginSourceFiles(layout: layout)
        let savedManifest = targetLayoutMatches(
            targetDirectory: targetDirectory,
            layout: layout,
            expectedRelPaths: expectedSourceFiles.map(\.relativePath)
        )

        if let savedManifest, directoryTreeMatches(
            expectedSourceFiles,
            targetDirectory: targetDirectory,
            saved: savedManifest,
            matches: { expected, savedEntry, targetURL in
                expected.relativePath == savedEntry.relativePath &&
                    savedEntry.sourceStat != nil &&
                    fileStamp(for: expected.sourceURL) == savedEntry.sourceStat &&
                    fileStamp(for: targetURL) == savedEntry.targetStat
            }
        ) {
            return false
        }

        let expectedSources = try expectedSourceFiles.map { item in
            (
                relativePath: item.relativePath,
                sourceSHA256: try fileSHA256Hex(at: item.sourceURL),
                sourceStat: fileStamp(for: item.sourceURL)
            )
        }

        if let savedManifest, directoryTreeMatches(
            expectedSources,
            targetDirectory: targetDirectory,
            saved: savedManifest,
            matches: { expected, savedEntry, targetURL in
                expected.relativePath == savedEntry.relativePath &&
                    expected.sourceSHA256 == savedEntry.sourceSHA256 &&
                    fileStamp(for: targetURL) == savedEntry.targetStat
            }
        ) {
            return false
        }

        if fm.fileExists(atPath: targetDirectory.path) {
            try fm.removeItem(at: targetDirectory)
        }
        try fm.createDirectory(at: targetDirectory, withIntermediateDirectories: true)

        for source in topDylibs {
            let target = targetDirectory.appendingPathComponent(source.lastPathComponent)
            try fm.copyItem(at: source, to: target)
            Shell.clearExtendedAttributes(at: target)
            try target.fixExecutable()
            try signMacho(target)
        }

        for manifest in topManifests {
            let target = targetDirectory.appendingPathComponent(manifest.lastPathComponent)
            try fm.copyItem(at: manifest, to: target)
            Shell.clearExtendedAttributes(at: target)
        }

        for dir in pluginDirs {
            let target = targetDirectory.appendingPathComponent(dir.lastPathComponent, isDirectory: true)
            try fm.copyItem(at: dir, to: target)
            Shell.clearExtendedAttributes(at: target)
            for item in enumerateRelativeFiles(in: target) where item.url.pathExtension == "dylib" {
                try item.url.fixExecutable()
                try signMacho(item.url)
            }
        }

        var manifestEntries: [UserPluginsSyncEntry] = []
        manifestEntries.reserveCapacity(expectedSources.count)
        for item in expectedSources {
            let dstURL = targetDirectory.appendingPathComponent(item.relativePath)
            if let statStamp = fileStamp(for: dstURL) {
                manifestEntries.append(UserPluginsSyncEntry(
                    relativePath: item.relativePath,
                    sourceSHA256: item.sourceSHA256,
                    targetStat: statStamp,
                    sourceStat: item.sourceStat
                ))
            }
        }
        let syncManifest = UserPluginsSyncManifest(
            schemaVersion: UserPluginsSyncManifest.currentSchemaVersion,
            entries: manifestEntries
        )
        if let encoded = try? JSONEncoder().encode(syncManifest) {
            try? encoded.write(
                to: targetDirectory.appendingPathComponent(UserPluginsSyncManifest.fileName),
                options: .atomic
            )
        }
        return true
    }

    private struct PluginSyncLayout {
        let topDylibs: [URL]
        let topManifests: [URL]
        let pluginDirs: [URL]

        var expectedNames: Set<String> {
            Set(
                topDylibs.map(\.lastPathComponent)
                    + topManifests.map(\.lastPathComponent)
                    + pluginDirs.map(\.lastPathComponent)
            )
        }
    }

    private static func collectExpectedPluginSourceFiles(
        layout: PluginSyncLayout
    ) -> [(relativePath: String, sourceURL: URL)] {
        var results = (layout.topDylibs + layout.topManifests).map {
            (relativePath: $0.lastPathComponent, sourceURL: $0)
        }
        for dir in layout.pluginDirs {
            let dirName = dir.lastPathComponent
            for item in enumerateRelativeFiles(in: dir) {
                results.append((relativePath: "\(dirName)/\(item.relativePath)", sourceURL: item.url))
            }
        }
        return results.sorted { $0.relativePath < $1.relativePath }
    }

    private static func targetLayoutMatches(
        targetDirectory: URL,
        layout: PluginSyncLayout,
        expectedRelPaths: [String]
    ) -> UserPluginsSyncManifest? {
        guard let existingEntries = try? FileManager.default.contentsOfDirectory(
            at: targetDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ),
            layout.expectedNames == Set(existingEntries.map(\.lastPathComponent)) else {
            return nil
        }

        let existingRelPaths = Set(enumerateRelativeFiles(in: targetDirectory).map(\.relativePath))
        guard existingRelPaths == Set(expectedRelPaths) else {
            return nil
        }

        let manifestURL = targetDirectory.appendingPathComponent(UserPluginsSyncManifest.fileName)
        guard let manifestData = try? Data(contentsOf: manifestURL),
              let saved = try? JSONDecoder().decode(UserPluginsSyncManifest.self, from: manifestData),
              saved.schemaVersion == UserPluginsSyncManifest.currentSchemaVersion,
              saved.entries.count == expectedRelPaths.count else {
            return nil
        }
        return saved
    }

    private static func directoryTreeMatches<T>(
        _ expectedSources: [T],
        targetDirectory: URL,
        saved: UserPluginsSyncManifest,
        matches: (T, UserPluginsSyncEntry, URL) -> Bool
    ) -> Bool {
        for (expected, savedEntry) in zip(expectedSources, saved.entries) {
            let targetURL = targetDirectory.appendingPathComponent(savedEntry.relativePath)
            if !matches(expected, savedEntry, targetURL) {
                return false
            }
        }
        return true
    }

    public static func fetchEntitlements(_ exec: URL) throws -> String {
        do {
            return try Shell.run("/usr/bin/codesign", "-d", "--entitlements", "-", "--xml", exec.path)
        } catch {
            let message = error.localizedDescription
            if message.contains("Document is empty") || message.contains("code object is not signed at all") {
                return ""
            }
            throw error
        }
    }
}
