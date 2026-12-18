import CPlayCoverLumineShm
import CryptoKit
import Darwin
import Foundation
import PlayCoverCore
import Security

public enum LumineVerificationError: Error, LocalizedError, Equatable, Sendable {
    case untrustedKeyID(String)
    case revokedKeyID(String)
    case revokedVersion(String)
    case revokedCDHash(String)
    case signatureKeyMismatch(expected: String, actual: String)
    case invalidSignatureFormat(String)
    case signatureVerificationFailed(String)
    case indexExpired(String)
    case invalidTimestamp(String)
    case incompatibleHostVersion(required: String, current: String)
    case incompatibleProtocolVersion(String)
    case unsupportedArchitecture(String)
    case invalidRelativePath(String)
    case symlinkRejected(String)
    case missingManifestFile(String)
    case unexpectedExtraFile(String)
    case sizeMismatch(path: String, expected: Int, actual: Int)
    case hashMismatch(path: String, expected: String, actual: String)
    case metallibHashMismatch(expected: String, actual: String)
    case missingExecutableCDHash(String)
    case cdhashMismatch(path: String, expected: String, actual: String)
    case hardenedRuntimeMissing(String)
    case fileIOFailed(String, Int32)

    public var errorDescription: String? {
        switch self {
        case .untrustedKeyID(let id):
            return "Signing key '\(id)' is not in the pinned Lumine trust store."
        case .revokedKeyID(let id):
            return "Signing key '\(id)' has been revoked."
        case .revokedVersion(let version):
            return "Runtime version '\(version)' has been revoked."
        case .revokedCDHash(let cdhash):
            return "Executable cdhash '\(cdhash)' has been revoked."
        case .signatureKeyMismatch(let expected, let actual):
            return "Signature keyId '\(actual)' does not match document keyId '\(expected)'."
        case .invalidSignatureFormat(let msg):
            return "Invalid Ed25519 signature envelope: \(msg)."
        case .signatureVerificationFailed(let label):
            return "Ed25519 signature verification failed for \(label)."
        case .indexExpired(let ts):
            return "Signed release index expired at \(ts)."
        case .invalidTimestamp(let ts):
            return "Invalid ISO-8601 timestamp '\(ts)'."
        case .incompatibleHostVersion(let required, let current):
            return "MacOver host version \(current) is older than required minHostVersion \(required)."
        case .incompatibleProtocolVersion(let proto):
            return "Unsupported runtime protocolVersion '\(proto)'."
        case .unsupportedArchitecture(let arch):
            return "Unsupported runtime architecture '\(arch)'; expected arm64."
        case .invalidRelativePath(let path):
            return "Unsafe relative path rejected: '\(path)'."
        case .symlinkRejected(let path):
            return "Symlink rejected in verified runtime staging directory: '\(path)'."
        case .missingManifestFile(let path):
            return "Missing file declared in manifest: '\(path)'."
        case .unexpectedExtraFile(let path):
            return "Unexpected file not declared in manifest: '\(path)'."
        case .sizeMismatch(let path, let expected, let actual):
            return "File size mismatch at '\(path)': expected \(expected), got \(actual)."
        case .hashMismatch(let path, let expected, let actual):
            return "SHA-256 mismatch at '\(path)': expected \(expected), got \(actual)."
        case .metallibHashMismatch(let expected, let actual):
            return "mlx.metallib SHA-256 mismatch: expected \(expected), got \(actual)."
        case .missingExecutableCDHash(let path):
            return "Failed to extract Mach-O cdhash from '\(path)'."
        case .cdhashMismatch(let path, let expected, let actual):
            return "CDHash mismatch at '\(path)': expected \(expected), got \(actual)."
        case .hardenedRuntimeMissing(let path):
            return "Executable '\(path)' lacks Hardened Runtime code-signing flag."
        case .fileIOFailed(let path, let err):
            return "File I/O error at '\(path)': errno=\(err)."
        }
    }
}

public struct LuminePinnedTrustStore: Sendable, Equatable {
    public static let defaultPublicKeys: [LuminePublicKeyRecord] = [
        LuminePublicKeyRecord(
            keyId: "key-2026-01",
            algorithm: "Ed25519",
            role: .current,
            publicKeyBase64: "5AncTRgBpHR8De80qgHv7FFGlK+0VTQ1mNSBwgqRm6c="
        ),
        LuminePublicKeyRecord(
            keyId: "key-2026-02",
            algorithm: "Ed25519",
            role: .next,
            publicKeyBase64: "Elsihr1HVx4k7ssSU+tjO4lSR+orzvKJxnBJFuaCR3g="
        )
    ]

    public static let production: LuminePinnedTrustStore = {
        do {
            return try LuminePinnedTrustStore(keys: defaultPublicKeys)
        } catch {
            preconditionFailure("Built-in Lumine pinned public keys failed to load: \(error)")
        }
    }()

    public let keysByID: [String: Data]

    public init(keys: [LuminePublicKeyRecord]) throws {
        var map: [String: Data] = [:]
        for record in keys where record.role != .retired {
            guard record.algorithm == "Ed25519",
                  let raw = Data(base64Encoded: record.publicKeyBase64),
                  raw.count == 32 else {
                throw LumineVerificationError.invalidSignatureFormat("Invalid public key for '\(record.keyId)'")
            }
            _ = try Curve25519.Signing.PublicKey(rawRepresentation: raw)
            map[record.keyId] = raw
        }
        self.keysByID = map
    }

    public init(rawPublicKeysByID: [String: Data]) throws {
        for (keyId, raw) in rawPublicKeysByID {
            guard raw.count == 32 else {
                throw LumineVerificationError.invalidSignatureFormat("Key '\(keyId)' must be 32 raw bytes")
            }
            _ = try Curve25519.Signing.PublicKey(rawRepresentation: raw)
        }
        self.keysByID = rawPublicKeysByID
    }

    public func publicKey(forKeyID keyID: String) throws -> Curve25519.Signing.PublicKey {
        guard let raw = keysByID[keyID] else {
            throw LumineVerificationError.untrustedKeyID(keyID)
        }
        return try Curve25519.Signing.PublicKey(rawRepresentation: raw)
    }
}

public struct LumineExecutableCodeInfo: Equatable, Sendable {
    public let cdhashHex: String
    public let hasHardenedRuntime: Bool

    public init(cdhashHex: String, hasHardenedRuntime: Bool) {
        self.cdhashHex = cdhashHex
        self.hasHardenedRuntime = hasHardenedRuntime
    }
}

public enum LumineRuntimeVerifier {
    public static func verifySignedIndex(
        indexData: Data,
        signatureData: Data,
        trustStore: LuminePinnedTrustStore,
        now: Date = Date()
    ) throws -> LumineReleaseIndex {
        let index = try JSONDecoder().decode(LumineReleaseIndex.self, from: indexData)
        let envelope = try JSONDecoder().decode(LumineSignatureEnvelope.self, from: signatureData)

        try verifyEnvelope(
            payload: indexData,
            envelope: envelope,
            expectedKeyID: index.keyId,
            trustStore: trustStore,
            label: "index.json"
        )

        if index.revoked.keyIds.contains(index.keyId) {
            throw LumineVerificationError.revokedKeyID(index.keyId)
        }
        guard let notAfterDate = parseISO8601(index.notAfter) else {
            throw LumineVerificationError.invalidTimestamp(index.notAfter)
        }
        if now >= notAfterDate {
            throw LumineVerificationError.indexExpired(index.notAfter)
        }
        return index
    }

    public static func verifyStagedRuntimeDirectory(
        stagingDir: URL,
        manifestData: Data,
        manifestSignatureData: Data,
        trustStore: LuminePinnedTrustStore,
        revocations: LumineReleaseRevocations = LumineReleaseRevocations(),
        hostVersion: String = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.2.3",
        requireHardenedRuntime: Bool = true
    ) throws -> LumineRuntimeManifest {
        let manifest = try JSONDecoder().decode(LumineRuntimeManifest.self, from: manifestData)
        let envelope = try JSONDecoder().decode(LumineSignatureEnvelope.self, from: manifestSignatureData)

        try verifyEnvelope(
            payload: manifestData,
            envelope: envelope,
            expectedKeyID: manifest.keyId,
            trustStore: trustStore,
            label: "manifest.json"
        )

        if revocations.keyIds.contains(manifest.keyId) {
            throw LumineVerificationError.revokedKeyID(manifest.keyId)
        }
        if revocations.versions.contains(manifest.version) {
            throw LumineVerificationError.revokedVersion(manifest.version)
        }
        guard manifest.arch == "arm64" else {
            throw LumineVerificationError.unsupportedArchitecture(manifest.arch)
        }
        guard LumineHealthResponse.isCompatibleProtocolVersion(manifest.protocolVersion, expectedMajor: 1) else {
            throw LumineVerificationError.incompatibleProtocolVersion(manifest.protocolVersion)
        }
        if MacOverVersionComparator.isNewer(manifest.minHostVersion, than: hostVersion) {
            throw LumineVerificationError.incompatibleHostVersion(
                required: manifest.minHostVersion,
                current: hostVersion
            )
        }

        // Verify exact staging directory tree (no symlinks, no path traversal, no extra files).
        let declaredPaths = Set(manifest.files.map(\.path))
        guard declaredPaths.count == manifest.files.count else {
            throw LumineVerificationError.invalidRelativePath("Duplicate entries in manifest.files")
        }
        for entry in manifest.files {
            try validateSafeRelativePath(entry.path)
        }
        let revokedCDHashes = Set(revocations.cdhashes.map { $0.lowercased() })
        for exe in manifest.executables {
            try validateSafeRelativePath(exe.path)
            if revokedCDHashes.contains(exe.cdhash.lowercased()) {
                throw LumineVerificationError.revokedCDHash(exe.cdhash)
            }
        }

        let actualFiles = try collectRegularRelativePathsNoSymlinks(in: stagingDir)
        let allowedMetadata: Set<String> = ["manifest.json", "manifest.json.sig"]

        for actual in actualFiles {
            if !declaredPaths.contains(actual) && !allowedMetadata.contains(actual) {
                throw LumineVerificationError.unexpectedExtraFile(actual)
            }
        }
        for declared in declaredPaths where !actualFiles.contains(declared) {
            throw LumineVerificationError.missingManifestFile(declared)
        }

        // Verify SHA-256 and byte length of every declared file using O_NOFOLLOW.
        var verifiedDigests: [String: String] = [:]
        verifiedDigests.reserveCapacity(manifest.files.count)
        for entry in manifest.files {
            let fileURL = stagingDir.appendingPathComponent(entry.path, isDirectory: false)
            let (digest, byteCount) = try sha256AndSizeNoFollow(at: fileURL.path)
            if byteCount != entry.size {
                throw LumineVerificationError.sizeMismatch(path: entry.path, expected: entry.size, actual: byteCount)
            }
            if digest != entry.sha256.lowercased() {
                throw LumineVerificationError.hashMismatch(
                    path: entry.path,
                    expected: entry.sha256.lowercased(),
                    actual: digest
                )
            }
            verifiedDigests[entry.path] = digest
        }

        if let expectedMetallib = manifest.metallibSha256?.lowercased(), !expectedMetallib.isEmpty {
            let metallibEntry = manifest.files.first {
                $0.path == "lib/mlx.metallib" || $0.path.hasSuffix("/mlx.metallib") || $0.path == "mlx.metallib"
            }
            guard let metallibEntry else {
                throw LumineVerificationError.missingManifestFile("mlx.metallib")
            }
            let actualMetallibHash: String
            if let cachedDigest = verifiedDigests[metallibEntry.path] {
                actualMetallibHash = cachedDigest
            } else {
                let metallibURL = stagingDir.appendingPathComponent(metallibEntry.path, isDirectory: false)
                actualMetallibHash = try sha256AndSizeNoFollow(at: metallibURL.path).0
            }
            if actualMetallibHash != expectedMetallib {
                throw LumineVerificationError.metallibHashMismatch(
                    expected: expectedMetallib,
                    actual: actualMetallibHash
                )
            }
        }

        // Verify Mach-O cdhash and Hardened Runtime flag on all declared executables.
        for exe in manifest.executables {
            let exeURL = stagingDir.appendingPathComponent(exe.path, isDirectory: false)
            let codeInfo = try inspectStaticExecutable(at: exeURL)
            if requireHardenedRuntime && !codeInfo.hasHardenedRuntime {
                throw LumineVerificationError.hardenedRuntimeMissing(exe.path)
            }
            if codeInfo.cdhashHex != exe.cdhash.lowercased() {
                throw LumineVerificationError.cdhashMismatch(
                    path: exe.path,
                    expected: exe.cdhash.lowercased(),
                    actual: codeInfo.cdhashHex
                )
            }
            if revokedCDHashes.contains(codeInfo.cdhashHex) {
                throw LumineVerificationError.revokedCDHash(codeInfo.cdhashHex)
            }
        }

        return manifest
    }

    public static func stripQuarantineAfterVerification(at directory: URL) throws {
        try walkTreeNoSymlinks(at: directory) { path in
            if removexattr(path, "com.apple.quarantine", XATTR_NOFOLLOW) != 0 {
                let err = errno
                if err != ENOATTR && err != EPERM && err != ENOENT {
                    throw LumineVerificationError.fileIOFailed(path, err)
                }
            }
        }
    }

    public static func inspectStaticExecutable(at url: URL) throws -> LumineExecutableCodeInfo {
        var staticCode: SecStaticCode?
        let createStatus = SecStaticCodeCreateWithPath(url as CFURL, [], &staticCode)
        guard createStatus == errSecSuccess, let code = staticCode else {
            throw LumineVerificationError.missingExecutableCDHash(url.path)
        }
        var infoRef: CFDictionary?
        let copyStatus = SecCodeCopySigningInformation(
            code,
            SecCSFlags(rawValue: kSecCSSigningInformation),
            &infoRef
        )
        guard copyStatus == errSecSuccess,
              let info = infoRef as? [String: Any] else {
            throw LumineVerificationError.missingExecutableCDHash(url.path)
        }

        let cdhashData: Data?
        if let cdHashes = info[kSecCodeInfoCdHashes as String] as? [Data], let first = cdHashes.first {
            cdhashData = first
        } else if let unique = info[kSecCodeInfoUnique as String] as? Data {
            cdhashData = Data(unique.prefix(20))
        } else {
            cdhashData = nil
        }
        guard let cdhashData, cdhashData.count >= 20 else {
            throw LumineVerificationError.missingExecutableCDHash(url.path)
        }
        let cdhashHex = cdhashData.prefix(20).map { String(format: "%02x", $0) }.joined()

        let flagsRaw = (info[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value ?? 0
        let hasRuntime = (flagsRaw & SecCodeSignatureFlags.runtime.rawValue) != 0
        return LumineExecutableCodeInfo(cdhashHex: cdhashHex, hasHardenedRuntime: hasRuntime)
    }

    public static func inspectRunningProcessCDHash(pid: pid_t) -> String? {
        var kernelCDHash = [UInt8](repeating: 0, count: 20)
        let kernelOK = kernelCDHash.withUnsafeMutableBufferPointer { buf -> Bool in
            guard let base = buf.baseAddress else { return false }
            return pc_lumine_process_cdhash(pid, base)
        }
        if kernelOK {
            return kernelCDHash.map { String(format: "%02x", $0) }.joined()
        }

        var guestCode: SecCode?
        let attrs: NSDictionary = [kSecGuestAttributePid as String: NSNumber(value: pid)]
        guard SecCodeCopyGuestWithAttributes(nil, attrs, [], &guestCode) == errSecSuccess,
              let code = guestCode else {
            return nil
        }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess,
              let sCode = staticCode else {
            return nil
        }
        guard SecStaticCodeCheckValidity(sCode, [], nil) == errSecSuccess else {
            return nil
        }
        var infoRef: CFDictionary?
        guard SecCodeCopySigningInformation(
            sCode,
            SecCSFlags(rawValue: kSecCSSigningInformation),
            &infoRef
        ) == errSecSuccess,
           let info = infoRef as? [String: Any] else {
            return nil
        }
        if let cdHashes = info[kSecCodeInfoCdHashes as String] as? [Data],
           let first = cdHashes.first,
           first.count >= 20 {
            return first.prefix(20).map { String(format: "%02x", $0) }.joined()
        }
        if let unique = info[kSecCodeInfoUnique as String] as? Data,
           unique.count >= 20 {
            return unique.prefix(20).map { String(format: "%02x", $0) }.joined()
        }
        return nil
    }

    public static func verifyEnvelope(
        payload: Data,
        envelope: LumineSignatureEnvelope,
        expectedKeyID: String,
        trustStore: LuminePinnedTrustStore,
        label: String
    ) throws {
        guard envelope.algorithm == "ed25519" else {
            throw LumineVerificationError.invalidSignatureFormat("Unsupported algorithm '\(envelope.algorithm)'")
        }
        guard envelope.keyId == expectedKeyID else {
            throw LumineVerificationError.signatureKeyMismatch(expected: expectedKeyID, actual: envelope.keyId)
        }
        let pubKey = try trustStore.publicKey(forKeyID: envelope.keyId)
        guard let sigBytes = Data(base64Encoded: envelope.signature), sigBytes.count == 64 else {
            throw LumineVerificationError.invalidSignatureFormat("Invalid base64 signature length")
        }
        guard pubKey.isValidSignature(sigBytes, for: payload) else {
            throw LumineVerificationError.signatureVerificationFailed(label)
        }
    }

    public static func sha256AndSizeNoFollow(at path: String) throws -> (String, Int) {
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ELOOP {
                throw LumineVerificationError.symlinkRejected(path)
            }
            throw LumineVerificationError.fileIOFailed(path, errno)
        }
        defer { _ = Darwin.close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else {
            throw LumineVerificationError.fileIOFailed(path, errno)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw LumineVerificationError.symlinkRejected(path)
        }

        var hasher = SHA256()
        let bufferSize = 65_536
        var total = 0
        try withUnsafeTemporaryAllocation(byteCount: bufferSize, alignment: 16) { raw in
            guard let base = raw.baseAddress else {
                throw LumineVerificationError.fileIOFailed(path, ENOMEM)
            }
            while true {
                let n = Darwin.read(fd, base, bufferSize)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw LumineVerificationError.fileIOFailed(path, errno)
                }
                if n == 0 { break }
                hasher.update(bufferPointer: UnsafeRawBufferPointer(start: base, count: Int(n)))
                total += Int(n)
            }
        }
        let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return (hex, total)
    }

    private static func validateSafeRelativePath(_ rel: String) throws {
        guard !rel.isEmpty, !rel.hasPrefix("/") else {
            throw LumineVerificationError.invalidRelativePath(rel)
        }
        let parts = rel.split(separator: "/", omittingEmptySubsequences: false)
        for part in parts where part.isEmpty || part == "." || part == ".." {
            throw LumineVerificationError.invalidRelativePath(rel)
        }
    }

    private static func collectRegularRelativePathsNoSymlinks(in root: URL) throws -> Set<String> {
        var result: Set<String> = []
        let rootPath = root.path
        let prefixWithSlash = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        try walkTreeNoSymlinks(at: root) { path in
            var st = stat()
            guard lstat(path, &st) == 0 else {
                throw LumineVerificationError.fileIOFailed(path, errno)
            }
            if (st.st_mode & S_IFMT) == S_IFLNK {
                throw LumineVerificationError.symlinkRejected(path)
            }
            if (st.st_mode & S_IFMT) == S_IFREG {
                guard path.hasPrefix(prefixWithSlash) else { return }
                let rel = String(path.dropFirst(prefixWithSlash.count))
                result.insert(rel)
            }
        }
        return result
    }

    private static func walkTreeNoSymlinks(at root: URL, visit: (String) throws -> Void) throws {
        var rootStat = stat()
        guard lstat(root.path, &rootStat) == 0 else {
            throw LumineVerificationError.fileIOFailed(root.path, errno)
        }
        if (rootStat.st_mode & S_IFMT) == S_IFLNK {
            throw LumineVerificationError.symlinkRejected(root.path)
        }
        try visit(root.path)
        guard (rootStat.st_mode & S_IFMT) == S_IFDIR else {
            return
        }
        let entries = try FileManager.default.contentsOfDirectory(atPath: root.path)
        for name in entries {
            let child = root.appendingPathComponent(name, isDirectory: false)
            var st = stat()
            guard lstat(child.path, &st) == 0 else {
                throw LumineVerificationError.fileIOFailed(child.path, errno)
            }
            if (st.st_mode & S_IFMT) == S_IFLNK {
                throw LumineVerificationError.symlinkRejected(child.path)
            }
            if (st.st_mode & S_IFMT) == S_IFDIR {
                try walkTreeNoSymlinks(at: child, visit: visit)
            } else {
                try visit(child.path)
            }
        }
    }

    private static func parseISO8601(_ value: String) -> Date? {
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = withFractional.date(from: value) {
            return d
        }
        let basic = ISO8601DateFormatter()
        basic.formatOptions = [.withInternetDateTime]
        return basic.date(from: value)
    }
}
