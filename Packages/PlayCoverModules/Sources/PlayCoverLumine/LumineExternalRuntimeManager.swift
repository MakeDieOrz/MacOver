import Darwin
import Foundation

public struct LumineRuntimeInstallInfo: Equatable, Sendable {
    public let version: String
    public let directoryURL: URL
    public let executableURL: URL
    public let cdhashHex: String
    public let metallibSha256: String?
    public let isDebugOverride: Bool

    public init(
        version: String,
        directoryURL: URL,
        executableURL: URL,
        cdhashHex: String,
        metallibSha256: String?,
        isDebugOverride: Bool
    ) {
        self.version = version
        self.directoryURL = directoryURL
        self.executableURL = executableURL
        self.cdhashHex = cdhashHex
        self.metallibSha256 = metallibSha256
        self.isDebugOverride = isDebugOverride
    }
}

public enum LumineRuntimeInstallError: Error, LocalizedError, Equatable, Sendable {
    case insufficientUnifiedMemory(availableBytes: UInt64, minimumBytes: UInt64)
    case runtimeNotInstalled(String)
    case versionAlreadyExists(String)
    case manifestMissing(String)
    case runtimeCheckFailed(String)

    public var errorDescription: String? {
        switch self {
        case .insufficientUnifiedMemory(let avail, let minReq):
            let availGB = String(format: "%.1f", Double(avail) / 1_073_741_824.0)
            let minGB = String(format: "%.0f", Double(minReq) / 1_073_741_824.0)
            return "Local Lumine MLX server requires >= \(minGB) GB unified memory (detected \(availGB) GB)."
        case .runtimeNotInstalled(let root):
            return "No verified Lumine runtime installed at \(root)."
        case .versionAlreadyExists(let version):
            return "Immutable runtime version '\(version)' already exists."
        case .manifestMissing(let path):
            return "Missing runtime manifest or signature at '\(path)'."
        case .runtimeCheckFailed(let msg):
            return "Lumine runtime preflight failed: \(msg)"
        }
    }
}

public final class LumineExternalRuntimeManager: @unchecked Sendable {
    public static let minimumLocalMLXMemoryBytes: UInt64 = 24 * 1024 * 1024 * 1024

    public let runtimeRootURL: URL
    public let modelsRootURL: URL
    public let trustStore: LuminePinnedTrustStore

    public init(
        runtimeRootURL: URL? = nil,
        modelsRootURL: URL? = nil,
        trustStore: LuminePinnedTrustStore
    ) {
        self.runtimeRootURL = runtimeRootURL ?? Self.defaultRuntimeRootURL()
        self.modelsRootURL = modelsRootURL ?? Self.defaultModelsRootURL()
        self.trustStore = trustStore
    }

    public static func defaultRuntimeRootURL() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Containers/app.makedie.MacOver/Modules/lumine", isDirectory: true)
    }

    public static func defaultModelsRootURL() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/MacOver/Models", isDirectory: true)
    }

    public var stagingRootURL: URL {
        runtimeRootURL.appendingPathComponent(".staging", isDirectory: true)
    }

    public var versionsRootURL: URL {
        runtimeRootURL.appendingPathComponent("versions", isDirectory: true)
    }

    public var currentSymlinkURL: URL {
        runtimeRootURL.appendingPathComponent("current", isDirectory: false)
    }

    public var runDirectoryURL: URL {
        runtimeRootURL.appendingPathComponent("run", isDirectory: true)
    }

    public func ensureDirectoriesExist() throws {
        let fm = FileManager.default
        for dir in [runtimeRootURL, stagingRootURL, versionsRootURL] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try fm.createDirectory(
            at: runDirectoryURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try fm.createDirectory(at: modelsRootURL, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableModelsURL = modelsRootURL
        try mutableModelsURL.setResourceValues(values)
    }

    public static func validateLocalMLXMemory(
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) throws {
        guard physicalMemoryBytes >= minimumLocalMLXMemoryBytes else {
            throw LumineRuntimeInstallError.insufficientUnifiedMemory(
                availableBytes: physicalMemoryBytes,
                minimumBytes: minimumLocalMLXMemoryBytes
            )
        }
    }

    public func createStagingDirectory() throws -> URL {
        try ensureDirectoriesExist()
        let dir = stagingRootURL.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Verifies a staged runtime bundle and atomically promotes it to `versions/<ver>` + `current`.
    /// Note: Quarantine xattrs are ONLY stripped AFTER full Ed25519 + SHA-256 + CDHash verification succeeds.
    public func installFromVerifiedStaging(
        stagingDir: URL,
        revocations: LumineReleaseRevocations = LumineReleaseRevocations(),
        hostVersion: String = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.3.0-alpha1",
        requireHardenedRuntime: Bool = true
    ) throws -> LumineRuntimeInstallInfo {
        try ensureDirectoriesExist()

        let manifestURL = stagingDir.appendingPathComponent("manifest.json", isDirectory: false)
        let manifestSigURL = stagingDir.appendingPathComponent("manifest.json.sig", isDirectory: false)
        guard FileManager.default.fileExists(atPath: manifestURL.path),
              FileManager.default.fileExists(atPath: manifestSigURL.path) else {
            throw LumineRuntimeInstallError.manifestMissing(stagingDir.path)
        }

        let manifestData = try Data(contentsOf: manifestURL)
        let manifestSigData = try Data(contentsOf: manifestSigURL)

        let manifest = try LumineRuntimeVerifier.verifyStagedRuntimeDirectory(
            stagingDir: stagingDir,
            manifestData: manifestData,
            manifestSignatureData: manifestSigData,
            trustStore: trustStore,
            revocations: revocations,
            hostVersion: hostVersion,
            requireHardenedRuntime: requireHardenedRuntime
        )

        try LumineRuntimeVerifier.stripQuarantineAfterVerification(at: stagingDir)

        let destinationDir = versionsRootURL.appendingPathComponent(manifest.version, isDirectory: true)
        if FileManager.default.fileExists(atPath: destinationDir.path) {
            throw LumineRuntimeInstallError.versionAlreadyExists(manifest.version)
        }

        try FileManager.default.moveItem(at: stagingDir, to: destinationDir)

        // Atomically flip `current` symlink via temporary link + rename().
        let tempLink = runtimeRootURL.appendingPathComponent(".current.next.\(UUID().uuidString)", isDirectory: false)
        let relativeTarget = "versions/\(manifest.version)"
        if symlink(relativeTarget, tempLink.path) != 0 {
            throw LumineVerificationError.fileIOFailed(tempLink.path, errno)
        }
        if Darwin.rename(tempLink.path, currentSymlinkURL.path) != 0 {
            _ = Darwin.unlink(tempLink.path)
            throw LumineVerificationError.fileIOFailed(currentSymlinkURL.path, errno)
        }

        guard let primaryExe = manifest.executables.first else {
            throw LumineRuntimeInstallError.runtimeCheckFailed("Manifest missing executable entry")
        }
        let exeURL = destinationDir.appendingPathComponent(primaryExe.path, isDirectory: false)
        return LumineRuntimeInstallInfo(
            version: manifest.version,
            directoryURL: destinationDir,
            executableURL: exeURL,
            cdhashHex: primaryExe.cdhash.lowercased(),
            metallibSha256: manifest.metallibSha256?.lowercased(),
            isDebugOverride: false
        )
    }

    public func resolveCurrentRuntime(
        requireHardenedRuntime: Bool = true
    ) throws -> LumineRuntimeInstallInfo {
        #if DEBUG
        if let overridePath = ProcessInfo.processInfo.environment["MACOVER_LUMINE_BUNDLE"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !overridePath.isEmpty {
            let overrideDir = URL(fileURLWithPath: overridePath, isDirectory: true)
            let binURL = overrideDir.appendingPathComponent("bin/macover-lumine-server", isDirectory: false)
            guard FileManager.default.isExecutableFile(atPath: binURL.path) else {
                throw LumineRuntimeInstallError.runtimeNotInstalled(overrideDir.path)
            }
            let codeInfo = try LumineRuntimeVerifier.inspectStaticExecutable(at: binURL)
            return LumineRuntimeInstallInfo(
                version: "0.0.0-debug",
                directoryURL: overrideDir,
                executableURL: binURL,
                cdhashHex: codeInfo.cdhashHex,
                metallibSha256: nil,
                isDebugOverride: true
            )
        }
        #endif

        var st = stat()
        guard lstat(currentSymlinkURL.path, &st) == 0 else {
            throw LumineRuntimeInstallError.runtimeNotInstalled(runtimeRootURL.path)
        }
        let resolvedDir = currentSymlinkURL.resolvingSymlinksInPath()
        let manifestURL = resolvedDir.appendingPathComponent("manifest.json", isDirectory: false)
        let manifestSigURL = resolvedDir.appendingPathComponent("manifest.json.sig", isDirectory: false)
        guard FileManager.default.fileExists(atPath: manifestURL.path),
              FileManager.default.fileExists(atPath: manifestSigURL.path) else {
            throw LumineRuntimeInstallError.manifestMissing(resolvedDir.path)
        }
        let manifestData = try Data(contentsOf: manifestURL)
        let manifestSigData = try Data(contentsOf: manifestSigURL)
        let manifest = try LumineRuntimeVerifier.verifyStagedRuntimeDirectory(
            stagingDir: resolvedDir,
            manifestData: manifestData,
            manifestSignatureData: manifestSigData,
            trustStore: trustStore,
            requireHardenedRuntime: requireHardenedRuntime
        )
        guard let primaryExe = manifest.executables.first else {
            throw LumineRuntimeInstallError.runtimeCheckFailed("Manifest missing executable entry")
        }
        let exeURL = resolvedDir.appendingPathComponent(primaryExe.path, isDirectory: false)
        return LumineRuntimeInstallInfo(
            version: manifest.version,
            directoryURL: resolvedDir,
            executableURL: exeURL,
            cdhashHex: primaryExe.cdhash.lowercased(),
            metallibSha256: manifest.metallibSha256?.lowercased(),
            isDebugOverride: false
        )
    }
}
