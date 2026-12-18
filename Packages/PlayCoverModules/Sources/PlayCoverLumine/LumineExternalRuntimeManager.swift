import CryptoKit
import Darwin
import Foundation
import PlayCoverCore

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

public enum LumineRuntimeChannel: String, Codable, Sendable, CaseIterable, Identifiable {
    case stable
    case beta
    case preview

    public var id: String { rawValue }

    public var defaultIndexURL: URL {
        switch self {
        case .stable:
            return LumineExternalRuntimeManager.defaultStableIndexURL
        case .beta:
            return LumineExternalRuntimeManager.defaultBetaIndexURL
        case .preview:
            return LumineExternalRuntimeManager.defaultPreviewIndexURL
        }
    }

    public var allowedManifestChannels: Set<String> {
        switch self {
        case .stable:
            return ["stable"]
        case .beta:
            return ["stable", "beta"]
        case .preview:
            return ["stable", "beta", "mock"]
        }
    }
}

public protocol LumineRuntimeDataFetching: Sendable {
    func fetchData(from url: URL) async throws -> Data
}

public struct URLSessionLumineRuntimeFetcher: LumineRuntimeDataFetching {
    private let timeoutSeconds: TimeInterval
    private let maxDownloadBytes: Int

    private final class StreamingHTTPSDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let maxBytes: Int
        private let lock = NSLock()
        private var continuation: CheckedContinuation<(Data, URLResponse), Error>?
        private var response: URLResponse?
        private var buffer = Data()
        private var finished = false

        init(maxBytes: Int) {
            self.maxBytes = maxBytes
        }

        func attach(continuation: CheckedContinuation<(Data, URLResponse), Error>) {
            lock.withLock {
                self.continuation = continuation
            }
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            guard let targetURL = request.url,
                  targetURL.scheme?.lowercased() == "https",
                  !(targetURL.host ?? "").isEmpty else {
                completionHandler(nil)
                return
            }
            completionHandler(request)
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            if let http = response as? HTTPURLResponse,
               http.expectedContentLength > Int64(maxBytes) {
                completionHandler(.cancel)
                complete(throwing: LumineRuntimeInstallError.unsafeArchive(
                    "Remote download exceeds maximum allowed size (\(maxBytes) bytes)"
                ))
                return
            }
            lock.withLock {
                self.response = response
            }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            let overflowed = lock.withLock { () -> Bool in
                if finished { return false }
                if buffer.count + data.count > maxBytes {
                    return true
                }
                buffer.append(data)
                return false
            }
            if overflowed {
                dataTask.cancel()
                complete(throwing: LumineRuntimeInstallError.unsafeArchive(
                    "Remote download exceeded maximum allowed size (\(maxBytes) bytes)"
                ))
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if let error {
                complete(throwing: error)
                return
            }
            let captured: (Data, URLResponse)? = lock.withLock {
                guard !finished, let response else { return nil }
                finished = true
                let data = buffer
                buffer.removeAll(keepingCapacity: false)
                return (data, response)
            }
            if let captured {
                resumeOnce(returning: captured)
            } else {
                complete(throwing: LumineRuntimeInstallError.downloadFailed(
                    task.originalRequest?.url?.absoluteString ?? "",
                    statusCode: 0
                ))
            }
        }

        private func complete(throwing error: Error) {
            let cont = lock.withLock { () -> CheckedContinuation<(Data, URLResponse), Error>? in
                guard !finished else { return nil }
                finished = true
                buffer.removeAll(keepingCapacity: false)
                let c = continuation
                continuation = nil
                return c
            }
            cont?.resume(throwing: error)
        }

        private func resumeOnce(returning value: (Data, URLResponse)) {
            let cont = lock.withLock { () -> CheckedContinuation<(Data, URLResponse), Error>? in
                let c = continuation
                continuation = nil
                return c
            }
            cont?.resume(returning: value)
        }
    }

    public init(timeoutSeconds: TimeInterval = 60, maxDownloadBytes: Int = 512 * 1024 * 1024) {
        self.timeoutSeconds = timeoutSeconds
        self.maxDownloadBytes = max(1024, maxDownloadBytes)
    }

    public func fetchData(from url: URL) async throws -> Data {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = timeoutSeconds
        config.timeoutIntervalForResource = max(timeoutSeconds * 5, 300)
        let delegate = StreamingHTTPSDelegate(maxBytes: maxDownloadBytes)
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: url)
        request.setValue("MacOver-Lumine-Installer/1.0", forHTTPHeaderField: "User-Agent")
        let task = session.dataTask(with: request)
        let (data, response) = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.attach(continuation: continuation)
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw LumineRuntimeInstallError.downloadFailed(url.absoluteString, statusCode: http.statusCode)
        }
        return data
    }
}

public enum LumineRuntimeInstallError: Error, LocalizedError, Equatable, Sendable {
    case insufficientUnifiedMemory(availableBytes: UInt64, minimumBytes: UInt64)
    case runtimeNotInstalled(String)
    case versionAlreadyExists(String)
    case manifestMissing(String)
    case runtimeCheckFailed(String)
    case insecureURL(String)
    case downloadFailed(String, statusCode: Int)
    case noCompatibleRelease(String)
    case archiveIntegrityMismatch(String)
    case unsafeArchive(String)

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
        case .insecureURL(let rawURL):
            return "Refused non-HTTPS runtime download URL: '\(rawURL)'."
        case .downloadFailed(let rawURL, let statusCode):
            return "Failed to download '\(rawURL)' (HTTP \(statusCode))."
        case .noCompatibleRelease(let detail):
            return "No compatible signed Lumine runtime found: \(detail)"
        case .archiveIntegrityMismatch(let detail):
            return "Downloaded Lumine archive or manifest failed integrity verification: \(detail)"
        case .unsafeArchive(let detail):
            return "Rejected unsafe Lumine archive contents: \(detail)"
        }
    }
}

public final class LumineExternalRuntimeManager: @unchecked Sendable {
    public static let minimumLocalMLXMemoryBytes: UInt64 = 24 * 1024 * 1024 * 1024
    public static let defaultStableIndexURLString =
        "https://github.com/MakeDieOrz/MacOver-Lumine/releases/latest/download/index.json"
    public static let defaultBetaIndexURLString =
        "https://github.com/MakeDieOrz/MacOver-Lumine/releases/download/v0.3.0-beta.2/index.json"
    public static let defaultPreviewIndexURLString =
        "https://github.com/MakeDieOrz/MacOver-Lumine/releases/download/v0.2.0-mock.1/index.json"

    public static var defaultStableIndexURL: URL {
        guard let url = URL(string: defaultStableIndexURLString) else {
            preconditionFailure("Invalid built-in stable Lumine index URL")
        }
        return url
    }

    public static var defaultBetaIndexURL: URL {
        guard let url = URL(string: defaultBetaIndexURLString) else {
            preconditionFailure("Invalid built-in beta Lumine index URL")
        }
        return url
    }

    public static var defaultPreviewIndexURL: URL {
        guard let url = URL(string: defaultPreviewIndexURLString) else {
            preconditionFailure("Invalid built-in preview Lumine index URL")
        }
        return url
    }

    public struct SignedIndexInstallOptions: Sendable {
        public var indexURL: URL
        public var indexSignatureURL: URL?
        public var allowedChannels: Set<String>
        public var requestedVersion: String?
        public var hostVersion: String
        public var requireHardenedRuntime: Bool
        public var now: Date

        public init(
            channel: LumineRuntimeChannel = .stable,
            indexURL: URL? = nil,
            requestedVersion: String? = nil,
            hostVersion: String = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
                ?? "1.3.0-rc4",
            requireHardenedRuntime: Bool = true
        ) {
            self.indexURL = indexURL ?? channel.defaultIndexURL
            self.indexSignatureURL = nil
            self.allowedChannels = channel.allowedManifestChannels
            self.requestedVersion = requestedVersion
            self.hostVersion = hostVersion
            self.requireHardenedRuntime = requireHardenedRuntime
            self.now = Date()
        }
    }

    public let runtimeRootURL: URL
    public let modelsRootURL: URL
    public let trustStore: LuminePinnedTrustStore

    public init(
        runtimeRootURL: URL? = nil,
        modelsRootURL: URL? = nil,
        trustStore: LuminePinnedTrustStore = .production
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

    public var verifiedIndexURL: URL {
        runtimeRootURL.appendingPathComponent("index.json", isDirectory: false)
    }

    public var verifiedIndexSignatureURL: URL {
        runtimeRootURL.appendingPathComponent("index.json.sig", isDirectory: false)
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

    public static func isPrereleaseVersion(_ version: String?) -> Bool {
        guard let raw = version?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return false
        }
        let withoutBuild = raw.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false).first
            .map(String.init) ?? raw
        guard let hyphenIdx = withoutBuild.firstIndex(of: "-") else {
            return false
        }
        let prereleasePart = withoutBuild[withoutBuild.index(after: hyphenIdx)...]
        return !prereleasePart.isEmpty
    }

    public static func validateLocalMLXMemory(
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory,
        hostVersion: String? = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
        runtimeVersion: String? = nil
    ) throws {
        if isPrereleaseVersion(hostVersion) || isPrereleaseVersion(runtimeVersion) {
            return
        }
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
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        return dir
    }

    public func installFromSignedIndex(
        options: SignedIndexInstallOptions = SignedIndexInstallOptions(),
        fetcher: any LumineRuntimeDataFetching = URLSessionLumineRuntimeFetcher()
    ) async throws -> LumineRuntimeInstallInfo {
        let fetched = try await fetchAndVerifySignedIndex(options: options, fetcher: fetcher)
        let index = fetched.index

        let entry = try selectCompatibleEntry(from: index, options: options)
        try Self.validateSafeVersionSegment(entry.version)
        try ensureDirectoriesExist()
        try persistVerifiedIndex(indexData: fetched.indexData, signatureData: fetched.signatureData)

        let existingDir = versionsRootURL.appendingPathComponent(entry.version, isDirectory: true)
        if FileManager.default.fileExists(atPath: existingDir.path) {
            return try activateExistingVersionIfValid(
                versionDir: existingDir,
                version: entry.version,
                revocations: index.revoked,
                options: options
            )
        }

        let manifestURL = try Self.requireHTTPSURL(string: entry.manifestUrl)
        let manifestSigURL = try Self.requireHTTPSURL(string: entry.manifestSigUrl)
        let archiveURL = try Self.requireHTTPSURL(string: entry.archiveUrl)

        let manifestData = try await fetcher.fetchData(from: manifestURL)
        let manifestSigData = try await fetcher.fetchData(from: manifestSigURL)
        try Self.verifyArchiveSHA256(manifestData, expectedHex: entry.manifestSha256, label: "manifest.json")

        let manifest = try JSONDecoder().decode(LumineRuntimeManifest.self, from: manifestData)
        let manifestEnvelope = try JSONDecoder().decode(LumineSignatureEnvelope.self, from: manifestSigData)
        try LumineRuntimeVerifier.verifyEnvelope(
            payload: manifestData,
            envelope: manifestEnvelope,
            expectedKeyID: manifest.keyId,
            trustStore: trustStore,
            label: "manifest.json"
        )
        guard manifest.version == entry.version else {
            throw LumineRuntimeInstallError.archiveIntegrityMismatch(
                "manifest.json version '\(manifest.version)' does not match index entry '\(entry.version)'"
            )
        }

        let archiveData = try await fetcher.fetchData(from: archiveURL)
        guard archiveData.count == entry.archiveSize else {
            throw LumineRuntimeInstallError.archiveIntegrityMismatch(
                "archive size mismatch (expected \(entry.archiveSize), got \(archiveData.count))"
            )
        }
        try Self.verifyArchiveSHA256(archiveData, expectedHex: entry.archiveSha256, label: "archive")

        return try stageExtractAndInstall(
            payload: DownloadedBundlePayload(
                archiveData: archiveData,
                manifestData: manifestData,
                manifestSigData: manifestSigData
            ),
            entry: entry,
            index: index,
            options: options
        )
    }

    /// Verifies a staged runtime bundle and atomically promotes it to `versions/<ver>` + `current`.
    /// Note: Quarantine xattrs are ONLY stripped AFTER full Ed25519 + SHA-256 + CDHash verification succeeds.
    public func installFromVerifiedStaging(
        stagingDir: URL,
        revocations: LumineReleaseRevocations = LumineReleaseRevocations(),
        hostVersion: String = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.3.0-rc4",
        requireHardenedRuntime: Bool = true
    ) throws -> LumineRuntimeInstallInfo {
        try ensureDirectoriesExist()

        let manifestURL = stagingDir.appendingPathComponent("manifest.json", isDirectory: false)
        let manifestSigURL = stagingDir.appendingPathComponent("manifest.json.sig", isDirectory: false)
        guard FileManager.default.fileExists(atPath: manifestURL.path),
              FileManager.default.fileExists(atPath: manifestSigURL.path) else {
            throw LumineRuntimeInstallError.manifestMissing(stagingDir.path)
        }

        let manifestData = try Self.readRegularFileNoFollow(at: manifestURL)
        let manifestSigData = try Self.readRegularFileNoFollow(at: manifestSigURL)

        let manifest = try LumineRuntimeVerifier.verifyStagedRuntimeDirectory(
            stagingDir: stagingDir,
            manifestData: manifestData,
            manifestSignatureData: manifestSigData,
            trustStore: trustStore,
            revocations: revocations,
            hostVersion: hostVersion,
            requireHardenedRuntime: requireHardenedRuntime
        )
        try Self.validateSafeVersionSegment(manifest.version)

        try LumineRuntimeVerifier.stripQuarantineAfterVerification(at: stagingDir)

        let destinationDir = versionsRootURL.appendingPathComponent(manifest.version, isDirectory: true)
        if FileManager.default.fileExists(atPath: destinationDir.path) {
            throw LumineRuntimeInstallError.versionAlreadyExists(manifest.version)
        }

        try FileManager.default.moveItem(at: stagingDir, to: destinationDir)
        try updateCurrentSymlink(toVersion: manifest.version)

        return try buildInstallInfo(directoryURL: destinationDir, manifest: manifest)
    }

    public func fetchVerifiedIndex(
        options: SignedIndexInstallOptions = SignedIndexInstallOptions(),
        fetcher: any LumineRuntimeDataFetching = URLSessionLumineRuntimeFetcher()
    ) async throws -> (index: LumineReleaseIndex, indexURL: URL) {
        let fetched = try await fetchAndVerifySignedIndex(options: options, fetcher: fetcher)
        try ensureDirectoriesExist()
        try persistVerifiedIndex(indexData: fetched.indexData, signatureData: fetched.signatureData)
        return (fetched.index, verifiedIndexURL)
    }

    private func fetchAndVerifySignedIndex(
        options: SignedIndexInstallOptions,
        fetcher: any LumineRuntimeDataFetching
    ) async throws -> (index: LumineReleaseIndex, indexData: Data, signatureData: Data) {
        let indexURL = try Self.requireHTTPSURL(options.indexURL)
        let sigURL = try Self.requireHTTPSURL(
            options.indexSignatureURL ?? indexURL.appendingPathExtension("sig")
        )
        let indexData = try await fetcher.fetchData(from: indexURL)
        let indexSigData = try await fetcher.fetchData(from: sigURL)
        let index = try LumineRuntimeVerifier.verifySignedIndex(
            indexData: indexData,
            signatureData: indexSigData,
            trustStore: trustStore,
            now: options.now
        )
        return (index, indexData, indexSigData)
    }

    private static func verifyArchiveSHA256(_ data: Data, expectedHex: String, label: String) throws {
        let actual = POSIXFileIO.sha256Hex(data)
        let expected = expectedHex.lowercased()
        guard actual == expected else {
            throw LumineRuntimeInstallError.archiveIntegrityMismatch(
                "\(label) SHA-256 mismatch (expected \(expected), got \(actual))"
            )
        }
    }

    public func loadCachedVerifiedIndex(
        now: Date = Date()
    ) throws -> (index: LumineReleaseIndex, indexURL: URL) {
        let indexData = try Self.readRegularFileNoFollow(at: verifiedIndexURL)
        let indexSigData = try Self.readRegularFileNoFollow(at: verifiedIndexSignatureURL)
        let index = try LumineRuntimeVerifier.verifySignedIndex(
            indexData: indexData,
            signatureData: indexSigData,
            trustStore: trustStore,
            now: now
        )
        return (index, verifiedIndexURL)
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
        let canonicalVersionsRoot = versionsRootURL.resolvingSymlinksInPath().path
        let versionsPrefix = canonicalVersionsRoot.hasSuffix("/")
            ? canonicalVersionsRoot
            : canonicalVersionsRoot + "/"
        guard resolvedDir.path.hasPrefix(versionsPrefix) else {
            throw LumineVerificationError.symlinkRejected(resolvedDir.path)
        }
        let manifestURL = resolvedDir.appendingPathComponent("manifest.json", isDirectory: false)
        let manifestSigURL = resolvedDir.appendingPathComponent("manifest.json.sig", isDirectory: false)
        guard FileManager.default.fileExists(atPath: manifestURL.path),
              FileManager.default.fileExists(atPath: manifestSigURL.path) else {
            throw LumineRuntimeInstallError.manifestMissing(resolvedDir.path)
        }
        let manifestData = try Self.readRegularFileNoFollow(at: manifestURL)
        let manifestSigData = try Self.readRegularFileNoFollow(at: manifestSigURL)
        let cachedRevocations = (try? loadCachedVerifiedIndex(now: .distantPast).index.revoked)
            ?? LumineReleaseRevocations()
        let manifest = try LumineRuntimeVerifier.verifyStagedRuntimeDirectory(
            stagingDir: resolvedDir,
            manifestData: manifestData,
            manifestSignatureData: manifestSigData,
            trustStore: trustStore,
            revocations: cachedRevocations,
            requireHardenedRuntime: requireHardenedRuntime
        )
        return try buildInstallInfo(directoryURL: resolvedDir, manifest: manifest)
    }

    // MARK: - Private Helpers

    private func updateCurrentSymlink(toVersion version: String) throws {
        let tempLink = runtimeRootURL.appendingPathComponent(".current.next.\(UUID().uuidString)", isDirectory: false)
        let relativeTarget = "versions/\(version)"
        if symlink(relativeTarget, tempLink.path) != 0 {
            throw LumineVerificationError.fileIOFailed(tempLink.path, errno)
        }
        if Darwin.rename(tempLink.path, currentSymlinkURL.path) != 0 {
            _ = Darwin.unlink(tempLink.path)
            throw LumineVerificationError.fileIOFailed(currentSymlinkURL.path, errno)
        }
    }

    private func buildInstallInfo(
        directoryURL: URL,
        manifest: LumineRuntimeManifest
    ) throws -> LumineRuntimeInstallInfo {
        guard let primaryExe = manifest.executables.first else {
            throw LumineRuntimeInstallError.runtimeCheckFailed("Manifest missing executable entry")
        }
        let exeURL = directoryURL.appendingPathComponent(primaryExe.path, isDirectory: false)
        return LumineRuntimeInstallInfo(
            version: manifest.version,
            directoryURL: directoryURL,
            executableURL: exeURL,
            cdhashHex: primaryExe.cdhash.lowercased(),
            metallibSha256: manifest.metallibSha256?.lowercased(),
            isDebugOverride: false
        )
    }

    private func selectCompatibleEntry(
        from index: LumineReleaseIndex,
        options: SignedIndexInstallOptions
    ) throws -> LumineReleaseVersionEntry {
        let allowed = Set(options.allowedChannels.map { $0.lowercased() })
        let revokedCDHashes = Set(index.revoked.cdhashes.map { $0.lowercased() })
        let candidates = index.versions.filter { entry in
            guard entry.arch == "arm64",
                  LumineHealthResponse.isCompatibleProtocolVersion(entry.protocolVersion, expectedMajor: 1),
                  !MacOverVersionComparator.isNewer(entry.minHostVersion, than: options.hostVersion),
                  !index.revoked.versions.contains(entry.version) else {
                return false
            }
            let entryChannel = (entry.channel ?? "stable").lowercased()
            guard allowed.contains(entryChannel) else {
                return false
            }
            if let cdhashes = entry.cdhashes,
               cdhashes.contains(where: { revokedCDHashes.contains($0.lowercased()) }) {
                return false
            }
            return true
        }

        if let requested = options.requestedVersion {
            guard let exact = candidates.first(where: { $0.version == requested }) else {
                throw LumineRuntimeInstallError.noCompatibleRelease(
                    "Requested version '\(requested)' is unavailable or incompatible with host \(options.hostVersion)."
                )
            }
            return exact
        }
        if let latest = index.latest,
           let preferred = candidates.first(where: { $0.version == latest }) {
            return preferred
        }
        guard let first = candidates.first else {
            throw LumineRuntimeInstallError.noCompatibleRelease(
                "No compatible release in allowed channels \(allowed.sorted().joined(separator: ","))."
            )
        }
        return first
    }

    private func activateExistingVersionIfValid(
        versionDir: URL,
        version: String,
        revocations: LumineReleaseRevocations,
        options: SignedIndexInstallOptions
    ) throws -> LumineRuntimeInstallInfo {
        let manifestURL = versionDir.appendingPathComponent("manifest.json", isDirectory: false)
        let manifestSigURL = versionDir.appendingPathComponent("manifest.json.sig", isDirectory: false)
        guard FileManager.default.fileExists(atPath: manifestURL.path),
              FileManager.default.fileExists(atPath: manifestSigURL.path) else {
            throw LumineRuntimeInstallError.manifestMissing(versionDir.path)
        }
        let manifestData = try Data(contentsOf: manifestURL)
        let manifestSigData = try Data(contentsOf: manifestSigURL)
        let manifest = try LumineRuntimeVerifier.verifyStagedRuntimeDirectory(
            stagingDir: versionDir,
            manifestData: manifestData,
            manifestSignatureData: manifestSigData,
            trustStore: trustStore,
            revocations: revocations,
            hostVersion: options.hostVersion,
            requireHardenedRuntime: options.requireHardenedRuntime
        )
        try LumineRuntimeVerifier.stripQuarantineAfterVerification(at: versionDir)
        try updateCurrentSymlink(toVersion: version)
        return try buildInstallInfo(directoryURL: versionDir, manifest: manifest)
    }

    private struct DownloadedBundlePayload {
        let archiveData: Data
        let manifestData: Data
        let manifestSigData: Data
    }

    private func stageExtractAndInstall(
        payload: DownloadedBundlePayload,
        entry: LumineReleaseVersionEntry,
        index: LumineReleaseIndex,
        options: SignedIndexInstallOptions
    ) throws -> LumineRuntimeInstallInfo {
        let fm = FileManager.default
        let workDir = stagingRootURL.appendingPathComponent("extract-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: workDir) }

        let archiveFile = workDir.appendingPathComponent("runtime.tar.gz", isDirectory: false)
        try payload.archiveData.write(to: archiveFile, options: .atomic)
        try Self.validateTarArchiveSafety(at: archiveFile)

        let unpackDir = workDir.appendingPathComponent("unpack", isDirectory: true)
        try fm.createDirectory(at: unpackDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let extractResult = try Self.runTar(
            arguments: ["-xzf", archiveFile.path, "--no-same-owner", "-C", unpackDir.path]
        )
        guard extractResult.exitCode == 0 else {
            throw LumineRuntimeInstallError.unsafeArchive("tar extraction failed: \(extractResult.output)")
        }

        let payloadSource = try Self.locatePayloadRoot(in: unpackDir, version: entry.version)
        let stagingDir = try createStagingDirectory()
        var shouldCleanupStaging = true
        defer {
            if shouldCleanupStaging {
                try? fm.removeItem(at: stagingDir)
            }
        }

        try fm.removeItem(at: stagingDir)
        try fm.moveItem(at: payloadSource, to: stagingDir)
        try payload.manifestData.write(to: stagingDir.appendingPathComponent("manifest.json"), options: .atomic)
        try payload.manifestSigData.write(to: stagingDir.appendingPathComponent("manifest.json.sig"), options: .atomic)

        let installed = try installFromVerifiedStaging(
            stagingDir: stagingDir,
            revocations: index.revoked,
            hostVersion: options.hostVersion,
            requireHardenedRuntime: options.requireHardenedRuntime
        )
        shouldCleanupStaging = false
        return installed
    }

    private static func locatePayloadRoot(in unpackDir: URL, version: String) throws -> URL {
        let nestedVersion = unpackDir
            .appendingPathComponent("versions", isDirectory: true)
            .appendingPathComponent(version, isDirectory: true)
        if isRealDirectory(nestedVersion.path) {
            return nestedVersion
        }
        let directBin = unpackDir.appendingPathComponent("bin", isDirectory: true)
        if isRealDirectory(directBin.path) {
            return unpackDir
        }
        throw LumineRuntimeInstallError.unsafeArchive(
            "Archive did not contain expected 'versions/\(version)' or 'bin' directory."
        )
    }

    private static func isRealDirectory(_ path: String) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFDIR
    }

    private static func validateTarArchiveSafety(at archiveURL: URL) throws {
        let verboseList = try runTar(arguments: ["-tvzf", archiveURL.path])
        guard verboseList.exitCode == 0 else {
            throw LumineRuntimeInstallError.unsafeArchive("Unable to inspect tar entries: \(verboseList.output)")
        }
        let verboseLines = verboseList.output.split(whereSeparator: \.isNewline)
        guard !verboseLines.isEmpty else {
            throw LumineRuntimeInstallError.unsafeArchive("Archive is empty.")
        }
        for line in verboseLines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, let first = trimmed.first else { continue }
            guard first == "d" || first == "-" else {
                throw LumineRuntimeInstallError.unsafeArchive(
                    "Non-regular entry rejected (mode '\(first)'): \(trimmed)"
                )
            }
        }

        let pathList = try runTar(arguments: ["-tzf", archiveURL.path])
        guard pathList.exitCode == 0 else {
            throw LumineRuntimeInstallError.unsafeArchive("Unable to list tar paths: \(pathList.output)")
        }
        for rawPath in pathList.output.split(whereSeparator: \.isNewline) {
            let entryPath = String(rawPath)
            if entryPath.hasPrefix("/") {
                throw LumineRuntimeInstallError.unsafeArchive("Absolute archive path rejected: \(entryPath)")
            }
            let components = entryPath.split(separator: "/", omittingEmptySubsequences: true)
            if components.contains("..") {
                throw LumineRuntimeInstallError.unsafeArchive("Path traversal entry rejected: \(entryPath)")
            }
        }
    }

    private static func runTar(arguments: [String]) throws -> (exitCode: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let outData = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(data: outData, encoding: .utf8) ?? ""
        return (process.terminationStatus, text)
    }

    private static func requireHTTPSURL(_ url: URL) throws -> URL {
        guard url.scheme?.lowercased() == "https",
              let host = url.host,
              !host.isEmpty else {
            throw LumineRuntimeInstallError.insecureURL(url.absoluteString)
        }
        return url
    }

    private static func requireHTTPSURL(string: String) throws -> URL {
        guard let url = URL(string: string) else {
            throw LumineRuntimeInstallError.insecureURL(string)
        }
        return try requireHTTPSURL(url)
    }

    private static func validateSafeVersionSegment(_ version: String) throws {
        guard !version.isEmpty,
              !version.contains("/"),
              version != ".",
              version != ".." else {
            throw LumineRuntimeInstallError.unsafeArchive("Unsafe runtime version string '\(version)'")
        }
        let validChars = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-")
        guard version.unicodeScalars.allSatisfy({ validChars.contains($0) }) else {
            throw LumineRuntimeInstallError.unsafeArchive("Unsafe characters in runtime version '\(version)'")
        }
    }

    private func persistVerifiedIndex(indexData: Data, signatureData: Data) throws {
        for url in [verifiedIndexURL, verifiedIndexSignatureURL] {
            var st = stat()
            if lstat(url.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK {
                throw LumineVerificationError.symlinkRejected(url.path)
            }
        }
        try indexData.write(to: verifiedIndexURL, options: .atomic)
        try signatureData.write(to: verifiedIndexSignatureURL, options: .atomic)
    }

    private static func readRegularFileNoFollow(at url: URL) throws -> Data {
        do {
            return try POSIXFileIO.readRegularFileNoFollow(at: url)
        } catch let err as POSIXError {
            if err.code == .ELOOP || err.code == .EFTYPE {
                throw LumineVerificationError.symlinkRejected(url.path)
            }
            if err.code == .ENOENT {
                throw LumineRuntimeInstallError.manifestMissing(url.path)
            }
            throw LumineVerificationError.fileIOFailed(url.path, err.code.rawValue)
        }
    }
}
