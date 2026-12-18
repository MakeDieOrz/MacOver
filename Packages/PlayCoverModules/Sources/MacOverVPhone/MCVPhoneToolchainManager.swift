//
//  MCVPhoneToolchainManager.swift
//  MacOverVPhone
//

import CryptoKit
import Darwin
import Foundation
import PlayCoverCore
import Security
import Synchronization

public struct MCVPhoneToolchainConfig: Equatable, Sendable {
    public let runtimeRootURL: URL
    public let vphoneRootURL: URL
    public let explicitBundleURL: URL?

    public init(
        runtimeRootURL: URL? = nil,
        vphoneRootURL: URL? = nil,
        explicitBundleURL: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) {
        if let runtimeRootURL {
            self.runtimeRootURL = runtimeRootURL
        } else {
            self.runtimeRootURL = homeDirectory
                .appendingPathComponent("Library/Containers/app.makedie.MacOver/VPhoneRuntime", isDirectory: true)
        }

        if let vphoneRootURL {
            self.vphoneRootURL = vphoneRootURL
        } else if let envRoot = environment["MACOVER_VPHONE_ROOT"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !envRoot.isEmpty {
            self.vphoneRootURL = URL(fileURLWithPath: envRoot, isDirectory: true)
        } else if let envVPhone = environment["VPHONE_ROOT"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !envVPhone.isEmpty {
            self.vphoneRootURL = URL(fileURLWithPath: envVPhone, isDirectory: true)
        } else {
            self.vphoneRootURL = homeDirectory.appendingPathComponent(".vphone", isDirectory: true)
        }

        if let explicitBundleURL {
            self.explicitBundleURL = explicitBundleURL
        } else if let envBundle = environment["MACOVER_VPHONE_BUNDLE"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !envBundle.isEmpty {
            self.explicitBundleURL = URL(fileURLWithPath: envBundle)
        } else {
            self.explicitBundleURL = nil
        }
    }
}

public final class MCVPhoneToolchainManager: Sendable {
    public let config: MCVPhoneToolchainConfig
    public let systemLaunchpadBundlesDirectory: URL
    private let environment: [String: String]
    private let homeDirectory: URL

    private static var isRunningInTestHost: Bool {
        ProcessInfo.isRunningUnitTests
            || ProcessInfo.processInfo.processName == "swiftpm-testing-helper"
            || NSClassFromString("XCTestCase") != nil
    }

    public init(
        config: MCVPhoneToolchainConfig = MCVPhoneToolchainConfig(),
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        systemLaunchpadBundlesDirectory: URL = URL(
            fileURLWithPath: "/Library/Application Support/vphone-launchpad/Bundles",
            isDirectory: true
        )
    ) {
        self.config = config
        self.environment = environment
        self.homeDirectory = homeDirectory
        self.systemLaunchpadBundlesDirectory = systemLaunchpadBundlesDirectory
    }

    public var managedBundlesDirectory: URL {
        config.runtimeRootURL.appendingPathComponent("bundles", isDirectory: true)
    }

    public var selectedBundleRecordURL: URL {
        config.runtimeRootURL.appendingPathComponent("selected-bundle.txt")
    }

    public var launchpadBundlesDirectory: URL {
        homeDirectory.appendingPathComponent("Library/Application Support/vphone-launchpad/bundles", isDirectory: true)
    }

    public func resolveActiveBundle() throws -> MCVPhoneBundleInfo {
        if let explicit = config.explicitBundleURL {
            return try inspectBundle(at: explicit, source: .environmentOverride)
        }

        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: selectedBundleRecordURL.path),
           let raw = try? String(contentsOf: selectedBundleRecordURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            let url = URL(fileURLWithPath: raw)
            if let info = try? inspectBundle(at: url, source: .explicitSelection) {
                return info
            }
        }

        if let managed = listBundles(in: managedBundlesDirectory, source: .macoverManaged).first {
            return managed
        }

        if let launchpad = listBundles(in: launchpadBundlesDirectory, source: .vphoneLaunchpad).first {
            return launchpad
        }
        if let systemLaunchpad = listBundles(in: systemLaunchpadBundlesDirectory, source: .vphoneLaunchpad).first {
            return systemLaunchpad
        }

        let systemCandidates: [URL] = [
            URL(fileURLWithPath: "/Applications/vphone-launchpad.app/Contents/Resources/VPhone.bundle"),
            URL(fileURLWithPath: "/Applications/VPhoneLaunchpad.app/Contents/Resources/VPhone.bundle"),
            URL(fileURLWithPath: "/Applications/VPhone.bundle"),
            URL(fileURLWithPath: "/opt/homebrew/bin/vphone-cli"),
            URL(fileURLWithPath: "/usr/local/bin/vphone-cli")
        ]
        for candidate in systemCandidates {
            if let info = try? inspectBundle(at: candidate, source: .systemPath) {
                return info
            }
        }

        if let pathEnv = environment["PATH"] {
            for directory in pathEnv.split(separator: ":") {
                let dirStr = String(directory)
                guard dirStr.hasPrefix("/") else { continue }
                let cliURL = URL(fileURLWithPath: dirStr, isDirectory: true)
                    .appendingPathComponent("vphone-cli")
                if let info = try? inspectBundle(at: cliURL, source: .systemPath) {
                    return info
                }
            }
        }

        throw MCRuntimeError.vphoneBundleNotFound
    }

    public func listBundles() -> [MCVPhoneBundleInfo] {
        var found: [MCVPhoneBundleInfo] = []
        var seenCLIPaths = Set<String>()

        func appendUnique(_ info: MCVPhoneBundleInfo) {
            if seenCLIPaths.insert(info.cliPath).inserted {
                found.append(info)
            }
        }

        if let explicit = config.explicitBundleURL,
           let info = try? inspectBundle(at: explicit, source: .environmentOverride) {
            appendUnique(info)
        }

        if let raw = try? String(contentsOf: selectedBundleRecordURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty,
           let info = try? inspectBundle(at: URL(fileURLWithPath: raw), source: .explicitSelection) {
            appendUnique(info)
        }

        for info in listBundles(in: managedBundlesDirectory, source: .macoverManaged) {
            appendUnique(info)
        }
        for info in listBundles(in: launchpadBundlesDirectory, source: .vphoneLaunchpad) {
            appendUnique(info)
        }
        for info in listBundles(in: systemLaunchpadBundlesDirectory, source: .vphoneLaunchpad) {
            appendUnique(info)
        }

        for candidate in [
            URL(fileURLWithPath: "/Applications/vphone-launchpad.app/Contents/Resources/VPhone.bundle"),
            URL(fileURLWithPath: "/Applications/VPhoneLaunchpad.app/Contents/Resources/VPhone.bundle"),
            URL(fileURLWithPath: "/Applications/VPhone.bundle"),
            URL(fileURLWithPath: "/opt/homebrew/bin/vphone-cli"),
            URL(fileURLWithPath: "/usr/local/bin/vphone-cli")
        ] {
            if let info = try? inspectBundle(at: candidate, source: .systemPath) {
                appendUnique(info)
            }
        }
        return found
    }

    @discardableResult
    public func useBundle(at pathOrVersion: String) throws -> MCVPhoneBundleInfo {
        let fileManager = FileManager.default
        let candidateURL: URL
        let expanded = (pathOrVersion as NSString).expandingTildeInPath
        if expanded.contains("/") || expanded.hasSuffix(".bundle") {
            candidateURL = URL(fileURLWithPath: expanded)
        } else {
            let managed = managedBundlesDirectory
                .appendingPathComponent(pathOrVersion, isDirectory: true)
                .appendingPathComponent("VPhone.bundle", isDirectory: true)
            let launchpad = launchpadBundlesDirectory
                .appendingPathComponent(pathOrVersion, isDirectory: true)
                .appendingPathComponent("VPhone.bundle", isDirectory: true)
            let systemLaunchpad = systemLaunchpadBundlesDirectory
                .appendingPathComponent(pathOrVersion, isDirectory: true)
                .appendingPathComponent("VPhone.bundle", isDirectory: true)
            if fileManager.fileExists(atPath: managed.path) {
                candidateURL = managed
            } else if fileManager.fileExists(atPath: launchpad.path) {
                candidateURL = launchpad
            } else if fileManager.fileExists(atPath: systemLaunchpad.path) {
                candidateURL = systemLaunchpad
            } else {
                candidateURL = URL(fileURLWithPath: expanded)
            }
        }

        let info = try inspectBundle(at: candidateURL, source: .explicitSelection)
        try fileManager.createDirectory(
            at: config.runtimeRootURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: 0o700)]
        )
        try POSIXFileIO.writeFileAtomicallyNoFollow(
            data: Data((info.bundlePath + "\n").utf8),
            to: selectedBundleRecordURL,
            permissions: 0o600
        )
        return info
    }

    public func verifyBundle(at path: String? = nil) throws -> MCVPhoneBundleInfo {
        if let path {
            let expanded = (path as NSString).expandingTildeInPath
            return try inspectBundle(at: URL(fileURLWithPath: expanded), source: .explicitSelection)
        }
        return try resolveActiveBundle()
    }

    public func inspectBundle(
        at url: URL,
        source: MCVPhoneBundleSource,
        requireValidCodeSignature: Bool? = nil
    ) throws -> MCVPhoneBundleInfo {
        let fileManager = FileManager.default
        let standardized = url.standardizedFileURL
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: standardized.path, isDirectory: &isDir) else {
            throw MCRuntimeError.invalidBundlePath(standardized.path)
        }

        let bundleURL: URL
        let cliURL: URL
        let vmURL: URL?

        if isDir.boolValue {
            let bundleMacOSCLI = standardized.appendingPathComponent("Contents/MacOS/vphone-cli")
            let directCLI = standardized.appendingPathComponent("vphone-cli")
            if fileManager.isExecutableFile(atPath: bundleMacOSCLI.path) {
                bundleURL = standardized
                cliURL = bundleMacOSCLI
                let vmCandidate = standardized.appendingPathComponent("Contents/MacOS/vphone-vm")
                vmURL = fileManager.isExecutableFile(atPath: vmCandidate.path) ? vmCandidate : nil
            } else if fileManager.isExecutableFile(atPath: directCLI.path) {
                bundleURL = standardized
                cliURL = directCLI
                let vmCandidate = standardized.appendingPathComponent("vphone-vm")
                vmURL = fileManager.isExecutableFile(atPath: vmCandidate.path) ? vmCandidate : nil
            } else {
                throw MCRuntimeError.invalidBundlePath(standardized.path)
            }
        } else {
            guard fileManager.isExecutableFile(atPath: standardized.path) else {
                throw MCRuntimeError.invalidBundlePath(standardized.path)
            }
            var leafStat = Darwin.stat()
            let isLeafSymlink = Darwin.lstat(standardized.path, &leafStat) == 0
                && (leafStat.st_mode & S_IFMT) == S_IFLNK
            let effectiveCLI = isLeafSymlink ? standardized.resolvingSymlinksInPath() : standardized
            cliURL = effectiveCLI
            let parent = effectiveCLI.deletingLastPathComponent()
            if parent.lastPathComponent == "MacOS",
               parent.deletingLastPathComponent().lastPathComponent == "Contents" {
                bundleURL = parent.deletingLastPathComponent().deletingLastPathComponent()
            } else {
                bundleURL = parent
            }
            let vmCandidate = parent.appendingPathComponent("vphone-vm")
            vmURL = fileManager.isExecutableFile(atPath: vmCandidate.path) ? vmCandidate : nil
        }

        let enforceSignature = requireValidCodeSignature ?? !Self.isRunningInTestHost
        try Self.verifyBinarySignature(at: cliURL, requireSigned: enforceSignature)
        if let vmURL {
            try Self.verifyBinarySignature(at: vmURL, requireSigned: enforceSignature)
        }
        let sha256 = try Self.sha256Hex(of: cliURL)
        let version = Self.readBundleVersion(bundleURL: bundleURL)
        return MCVPhoneBundleInfo(
            bundlePath: bundleURL.path,
            cliPath: cliURL.path,
            vmPath: vmURL?.path,
            version: version,
            cliSHA256: sha256,
            source: source
        )
    }

    private static func verifyBinarySignature(at url: URL, requireSigned: Bool) throws {
        var staticCode: SecStaticCode?
        let createStatus = SecStaticCodeCreateWithPath(url as CFURL, [], &staticCode)
        guard createStatus == errSecSuccess, let code = staticCode else {
            throw MCRuntimeError.invalidBundlePath(url.path)
        }
        let checkStatus = SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSCheckAllArchitectures), nil)
        if checkStatus == errSecSuccess {
            return
        }
        if !requireSigned && checkStatus == errSecCSUnsigned {
            return
        }
        throw MCRuntimeError.invalidBundlePath(url.path)
    }

    public static func areOnSameAPFSVolume(_ lhs: URL, _ rhs: URL) -> Bool {
        guard let lhsInfo = volumeInfo(for: lhs), let rhsInfo = volumeInfo(for: rhs) else {
            return false
        }
        return lhsInfo.fsType == "apfs"
            && rhsInfo.fsType == "apfs"
            && lhsInfo.fsid.val.0 == rhsInfo.fsid.val.0
            && lhsInfo.fsid.val.1 == rhsInfo.fsid.val.1
    }

    private func listBundles(in directory: URL, source: MCVPhoneBundleSource) -> [MCVPhoneBundleInfo] {
        let fileManager = FileManager.default
        guard let entries = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var items: [MCVPhoneBundleInfo] = []
        let sortedEntries = entries.sorted {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedDescending
        }
        for entry in sortedEntries {
            if let info = try? inspectBundle(at: entry, source: source) {
                items.append(info)
                continue
            }
            let nested = entry.appendingPathComponent("VPhone.bundle", isDirectory: true)
            if let info = try? inspectBundle(at: nested, source: source) {
                items.append(info)
            }
        }
        return items
    }

    private static func readBundleVersion(bundleURL: URL) -> String? {
        let plistPaths = [
            bundleURL.appendingPathComponent("Contents/Info.plist"),
            bundleURL.appendingPathComponent("Info.plist")
        ]
        for plistURL in plistPaths {
            guard let data = try? Data(contentsOf: plistURL),
                  let plistDictionary = try? PropertyListSerialization.propertyList(
                      from: data,
                      format: nil
                  ) as? [String: Any]
            else {
                continue
            }
            if let short = plistDictionary["CFBundleShortVersionString"] as? String, !short.isEmpty {
                return short
            }
            if let version = plistDictionary["CFBundleVersion"] as? String, !version.isEmpty {
                return version
            }
        }
        return nil
    }

    private struct CachedSHA256Entry: Sendable {
        let inode: UInt64
        let size: Int64
        let mtimeSec: Int
        let mtimeNSec: Int
        let sha256: String
    }

    private static let sha256Cache = Mutex<[String: CachedSHA256Entry]>([:])

    private static func sha256Hex(of fileURL: URL) throws -> String {
        let path = fileURL.path
        var st = stat()
        let hasStat = stat(path, &st) == 0
        if hasStat {
            let inode = UInt64(st.st_ino)
            let size = Int64(st.st_size)
            let mtimeSec = Int(st.st_mtimespec.tv_sec)
            let mtimeNSec = Int(st.st_mtimespec.tv_nsec)
            if let cached = sha256Cache.withLock({ cache -> String? in
                guard let entry = cache[path],
                      entry.inode == inode,
                      entry.size == size,
                      entry.mtimeSec == mtimeSec,
                      entry.mtimeNSec == mtimeNSec else {
                    return nil
                }
                return entry.sha256
            }) {
                return cached
            }
        }

        let data = try Data(contentsOf: fileURL, options: .mappedIfSafe)
        let digest = SHA256.hash(data: data)
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        if hasStat {
            let entry = CachedSHA256Entry(
                inode: UInt64(st.st_ino),
                size: Int64(st.st_size),
                mtimeSec: Int(st.st_mtimespec.tv_sec),
                mtimeNSec: Int(st.st_mtimespec.tv_nsec),
                sha256: hex
            )
            sha256Cache.withLock { cache in
                if cache.count >= 64 {
                    cache.removeAll(keepingCapacity: true)
                }
                cache[path] = entry
            }
        }
        return hex
    }

    public func resolveLaunchpadCLIURL() -> URL? {
        let fileManager = FileManager.default
        if let envCLI = environment["MACOVER_VPHONE_LAUNCHPAD_CLI"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !envCLI.isEmpty,
           fileManager.isExecutableFile(atPath: envCLI) {
            return URL(fileURLWithPath: envCLI)
        }
        let appCLI = URL(fileURLWithPath: "/Applications/vphone-launchpad.app/Contents/MacOS/vphone-launchpad-cli")
        if fileManager.isExecutableFile(atPath: appCLI.path) {
            return appCLI
        }
        let localCLI = homeDirectory.appendingPathComponent(".local/bin/vphone-launchpad-cli")
        if fileManager.isExecutableFile(atPath: localCLI.path) {
            return localCLI
        }
        let pathValue = environment["PATH"] ?? "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        for directory in pathValue.split(separator: ":") {
            let dirStr = String(directory)
            guard dirStr.hasPrefix("/") else { continue }
            let candidate = URL(fileURLWithPath: dirStr, isDirectory: true)
                .appendingPathComponent("vphone-launchpad-cli")
            if fileManager.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }

    private static func volumeInfo(for url: URL) -> (fsType: String, fsid: fsid_t)? {
        let fileManager = FileManager.default
        var probe = url.resolvingSymlinksInPath().standardizedFileURL
        while !fileManager.fileExists(atPath: probe.path) {
            let parent = probe.deletingLastPathComponent()
            if parent.path == probe.path { break }
            probe = parent
        }
        var st = statfs()
        guard statfs(probe.path, &st) == 0 else { return nil }
        let fsType = withUnsafePointer(to: st.f_fstypename) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: Int(MFSTYPENAMELEN)) {
                String(cString: $0)
            }
        }
        return (fsType, st.f_fsid)
    }
}
