import Darwin
import Foundation
import PlayCoverCore

public enum LumineWeightManagerError: Error, LocalizedError, Equatable, Sendable {
    case invalidEndpointURL(String)
    case invalidShardPath(String)
    case invalidModelManifest(String)
    case insufficientDiskSpace(availableBytes: UInt64, requiredBytes: UInt64)
    case downloadFailed(path: String, detail: String)
    case cancelled
    case shardVerificationFailed(path: String, detail: String)
    case subprocessFailed(command: String, exitCode: Int32, detail: String)
    case invalidSubprocessOutput(command: String, detail: String)
    case modelDirectoryInvalid(String)

    public var errorDescription: String? {
        switch self {
        case .invalidEndpointURL(let raw):
            return "Invalid HuggingFace HTTPS endpoint URL '\(raw)'."
        case .invalidShardPath(let path):
            return "Rejected unsafe weight shard path '\(path)'."
        case .invalidModelManifest(let detail):
            return "Invalid signed weight manifest: \(detail)"
        case .insufficientDiskSpace(let avail, let req):
            let availGB = String(format: "%.1f", Double(avail) / 1_073_741_824.0)
            let reqGB = String(format: "%.1f", Double(req) / 1_073_741_824.0)
            return "Insufficient free disk space: need \(reqGB) GB, only \(availGB) GB available."
        case .downloadFailed(let path, let detail):
            return "Failed downloading '\(path)': \(detail)"
        case .cancelled:
            return "Weight preparation was paused or cancelled."
        case .shardVerificationFailed(let path, let detail):
            return "Verification failed for '\(path)': \(detail)"
        case .subprocessFailed(let command, let code, let detail):
            let suffix = detail.isEmpty ? "" : " (\(detail))"
            return "Lumine server \(command) exited with code \(code)\(suffix)."
        case .invalidSubprocessOutput(let command, let detail):
            return "Lumine server \(command) produced invalid output: \(detail)"
        case .modelDirectoryInvalid(let detail):
            return "Local model directory check failed: \(detail)"
        }
    }
}

public enum LumineModelPreparationPhase: String, Sendable, Equatable {
    case idle
    case checkingDiskSpace
    case downloading
    case verifyingShards
    case recommendingQuant
    case converting
    case completed
    case cancelled
    case failed
}

public struct LumineModelPreparationProgress: Sendable, Equatable {
    public let phase: LumineModelPreparationPhase
    public let modelId: String
    public let currentFile: String?
    public let completedFiles: Int
    public let totalFiles: Int
    public let downloadedBytes: Int64
    public let totalBytes: Int64
    public let fractionCompleted: Double
    public let detail: String?

    public init(
        phase: LumineModelPreparationPhase,
        modelId: String,
        currentFile: String? = nil,
        completedFiles: Int = 0,
        totalFiles: Int = 0,
        downloadedBytes: Int64 = 0,
        totalBytes: Int64 = 0,
        fractionCompleted: Double = 0,
        detail: String? = nil
    ) {
        self.phase = phase
        self.modelId = modelId
        self.currentFile = currentFile
        self.completedFiles = completedFiles
        self.totalFiles = totalFiles
        self.downloadedBytes = downloadedBytes
        self.totalBytes = totalBytes
        self.fractionCompleted = min(1.0, max(0.0, fractionCompleted))
        self.detail = detail
    }
}

public struct LumineShardDownloadRequest: Sendable {
    public let url: URL
    public let destinationURL: URL
    public let partURL: URL
    public let expectedSize: Int64
    public let expectedSHA256: String
    public let relativePath: String

    public init(
        url: URL,
        destinationURL: URL,
        partURL: URL,
        expectedSize: Int64,
        expectedSHA256: String,
        relativePath: String
    ) {
        self.url = url
        self.destinationURL = destinationURL
        self.partURL = partURL
        self.expectedSize = expectedSize
        self.expectedSHA256 = expectedSHA256
        self.relativePath = relativePath
    }
}

public protocol LumineShardDownloading: Sendable {
    func downloadShard(
        _ request: LumineShardDownloadRequest,
        onBytesUpdated: @escaping @Sendable (Int64) -> Void
    ) async throws
}

public struct LumineModelPreparationRequest: Sendable {
    public let manifest: LumineWeightManifest
    public let verifiedIndexURL: URL
    public let runtimeInfo: LumineRuntimeInstallInfo
    public let quantProfile: LumineQuantProfile
    public let hfEndpoint: String?
    public let maxConcurrentDownloads: Int
    public let verifyLiveProcessCDHash: Bool

    public init(
        manifest: LumineWeightManifest,
        verifiedIndexURL: URL,
        runtimeInfo: LumineRuntimeInstallInfo,
        quantProfile: LumineQuantProfile = .auto,
        hfEndpoint: String? = nil,
        maxConcurrentDownloads: Int = 2,
        verifyLiveProcessCDHash: Bool = true
    ) {
        self.manifest = manifest
        self.verifiedIndexURL = verifiedIndexURL
        self.runtimeInfo = runtimeInfo
        self.quantProfile = quantProfile
        self.hfEndpoint = hfEndpoint
        self.maxConcurrentDownloads = max(1, min(4, maxConcurrentDownloads))
        self.verifyLiveProcessCDHash = verifyLiveProcessCDHash
    }
}

public final class URLSessionResumableShardDownloader: LumineShardDownloading, @unchecked Sendable {
    private let baseConfiguration: URLSessionConfiguration?

    public init(configuration: URLSessionConfiguration? = nil) {
        self.baseConfiguration = configuration
    }

    public func downloadShard(
        _ request: LumineShardDownloadRequest,
        onBytesUpdated: @escaping @Sendable (Int64) -> Void
    ) async throws {
        try Task.checkCancellation()
        if let completedSize = try checkExistingCompleteFile(at: request.destinationURL, request: request) {
            onBytesUpdated(completedSize)
            return
        }

        let parentDir = request.destinationURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)

        var resumeOffset = try inspectPartFileForResume(request: request, onBytesUpdated: onBytesUpdated)
        if resumeOffset < 0 {
            return
        }

        do {
            try await performHTTPDownload(
                request: request,
                resumeOffset: resumeOffset,
                onBytesUpdated: onBytesUpdated
            )
        } catch let err as RangeRetryError {
            _ = err
            try? FileManager.default.removeItem(at: request.partURL)
            resumeOffset = 0
            try await performHTTPDownload(
                request: request,
                resumeOffset: resumeOffset,
                onBytesUpdated: onBytesUpdated
            )
        }

        try verifyAndPromotePartFile(request: request)
        onBytesUpdated(request.expectedSize)
    }

    private struct RangeRetryError: Error {}

    private func checkExistingCompleteFile(
        at fileURL: URL,
        request: LumineShardDownloadRequest
    ) throws -> Int64? {
        var st = stat()
        guard lstat(fileURL.path, &st) == 0 else {
            return nil
        }
        if (st.st_mode & S_IFMT) == S_IFLNK {
            throw LumineVerificationError.symlinkRejected(fileURL.path)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            return nil
        }
        if Int64(st.st_size) == request.expectedSize,
           let (digest, byteCount) = try? LumineRuntimeVerifier.sha256AndSizeNoFollow(at: fileURL.path),
           Int64(byteCount) == request.expectedSize,
           digest == request.expectedSHA256.lowercased() {
            return Int64(byteCount)
        }
        try? FileManager.default.removeItem(at: fileURL)
        return nil
    }

    private func inspectPartFileForResume(
        request: LumineShardDownloadRequest,
        onBytesUpdated: @escaping @Sendable (Int64) -> Void
    ) throws -> Int64 {
        var st = stat()
        guard lstat(request.partURL.path, &st) == 0 else {
            return 0
        }
        if (st.st_mode & S_IFMT) == S_IFLNK {
            throw LumineVerificationError.symlinkRejected(request.partURL.path)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            try? FileManager.default.removeItem(at: request.partURL)
            return 0
        }
        let existingSize = Int64(st.st_size)
        if existingSize > request.expectedSize {
            try? FileManager.default.removeItem(at: request.partURL)
            return 0
        }
        if existingSize == request.expectedSize {
            if let (digest, byteCount) = try? LumineRuntimeVerifier.sha256AndSizeNoFollow(at: request.partURL.path),
               Int64(byteCount) == request.expectedSize,
               digest == request.expectedSHA256.lowercased() {
                try replaceAtomically(from: request.partURL, to: request.destinationURL)
                onBytesUpdated(request.expectedSize)
                return -1
            }
            try? FileManager.default.removeItem(at: request.partURL)
            return 0
        }
        if existingSize > 0 {
            onBytesUpdated(existingSize)
        }
        return existingSize
    }

    private func performHTTPDownload(
        request: LumineShardDownloadRequest,
        resumeOffset: Int64,
        onBytesUpdated: @escaping @Sendable (Int64) -> Void
    ) async throws {
        let config = makeSessionConfiguration()
        let delegate = ShardStreamDelegate(
            request: request,
            resumeOffset: resumeOffset,
            onBytesUpdated: onBytesUpdated
        )
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var urlRequest = URLRequest(url: request.url)
        urlRequest.setValue("MacOver-Lumine-Downloader/1.0", forHTTPHeaderField: "User-Agent")
        if resumeOffset > 0 {
            urlRequest.setValue("bytes=\(resumeOffset)-", forHTTPHeaderField: "Range")
        }

        let task = session.dataTask(with: urlRequest)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                if delegate.attach(task: task, continuation: cont) {
                    task.resume()
                }
            }
        } onCancel: {
            delegate.cancelAndPreservePart()
            task.cancel()
        }
    }

    private func verifyAndPromotePartFile(request: LumineShardDownloadRequest) throws {
        let (digest, byteCount) = try LumineRuntimeVerifier.sha256AndSizeNoFollow(at: request.partURL.path)
        guard Int64(byteCount) == request.expectedSize else {
            try? FileManager.default.removeItem(at: request.partURL)
            throw LumineWeightManagerError.shardVerificationFailed(
                path: request.relativePath,
                detail: "size mismatch (expected \(request.expectedSize), got \(byteCount))"
            )
        }
        let expectedHash = request.expectedSHA256.lowercased()
        guard digest == expectedHash else {
            try? FileManager.default.removeItem(at: request.partURL)
            throw LumineWeightManagerError.shardVerificationFailed(
                path: request.relativePath,
                detail: "SHA-256 mismatch (expected \(expectedHash), got \(digest))"
            )
        }
        try replaceAtomically(from: request.partURL, to: request.destinationURL)
    }

    private func replaceAtomically(from partURL: URL, to dstURL: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: dstURL.path) {
            _ = try fm.replaceItemAt(dstURL, withItemAt: partURL)
        } else {
            try fm.moveItem(at: partURL, to: dstURL)
        }
    }

    private func makeSessionConfiguration() -> URLSessionConfiguration {
        if let base = baseConfiguration {
            let copied = base.copy() as? URLSessionConfiguration ?? URLSessionConfiguration.ephemeral
            copied.requestCachePolicy = .reloadIgnoringLocalCacheData
            return copied
        }
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 7_200
        return config
    }

    private final class ShardStreamDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private let request: LumineShardDownloadRequest
        private let resumeOffset: Int64
        private let onBytesUpdated: @Sendable (Int64) -> Void

        private var continuation: CheckedContinuation<Void, Error>?
        private weak var activeTask: URLSessionDataTask?
        private var fd: Int32 = -1
        private var currentBytes: Int64 = 0
        private var lastReportedBytes: Int64 = 0
        private var lastReportTimeNs: UInt64 = 0
        private var rangeRetryRequested = false
        private var cancelledByHost = false
        private var hasFinished = false
        private var finishedError: Error?

        init(
            request: LumineShardDownloadRequest,
            resumeOffset: Int64,
            onBytesUpdated: @escaping @Sendable (Int64) -> Void
        ) {
            self.request = request
            self.resumeOffset = resumeOffset
            self.onBytesUpdated = onBytesUpdated
        }

        deinit {
            closeFDLocked()
        }

        func attach(task: URLSessionDataTask, continuation: CheckedContinuation<Void, Error>) -> Bool {
            let outcome = lock.withLock { () -> (attached: Bool, immediateError: Error?) in
                if cancelledByHost || hasFinished || Task.isCancelled {
                    let err: Error? = (cancelledByHost || Task.isCancelled)
                        ? CancellationError()
                        : finishedError
                    hasFinished = true
                    closeFDLocked()
                    return (false, err)
                }
                self.activeTask = task
                self.continuation = continuation
                return (true, nil)
            }
            if outcome.attached {
                return true
            }
            if let err = outcome.immediateError {
                continuation.resume(throwing: err)
            } else {
                continuation.resume()
            }
            return false
        }

        func cancelAndPreservePart() {
            let pending = lock.withLock { () -> CheckedContinuation<Void, Error>? in
                cancelledByHost = true
                if !hasFinished {
                    hasFinished = true
                    finishedError = CancellationError()
                }
                closeFDLocked()
                let cont = continuation
                continuation = nil
                return cont
            }
            pending?.resume(throwing: CancellationError())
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
                  let host = targetURL.host,
                  !host.isEmpty else {
                completionHandler(nil)
                let raw = request.url?.absoluteString ?? "<nil>"
                finish(with: LumineWeightManagerError.invalidEndpointURL(raw))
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
            if lock.withLock({ cancelledByHost || hasFinished }) {
                completionHandler(.cancel)
                return
            }
            guard let http = response as? HTTPURLResponse else {
                completionHandler(.cancel)
                finish(with: LumineWeightManagerError.downloadFailed(
                    path: request.relativePath,
                    detail: "Non-HTTP response"
                ))
                return
            }
            if http.statusCode == 416 && resumeOffset > 0 {
                lock.withLock { rangeRetryRequested = true }
                completionHandler(.cancel)
                return
            }
            guard (200...299).contains(http.statusCode) else {
                completionHandler(.cancel)
                finish(with: LumineWeightManagerError.downloadFailed(
                    path: request.relativePath,
                    detail: "HTTP \(http.statusCode)"
                ))
                return
            }

            let isPartial = (http.statusCode == 206 && resumeOffset > 0)
            let baseOffset = isPartial ? resumeOffset : 0
            if request.expectedSize > 0, http.expectedContentLength > 0 {
                let projected = baseOffset + http.expectedContentLength
                if projected > request.expectedSize {
                    completionHandler(.cancel)
                    finish(with: LumineWeightManagerError.downloadFailed(
                        path: request.relativePath,
                        detail: "Content-Length \(projected) exceeds expected size \(request.expectedSize)"
                    ))
                    return
                }
            }
            do {
                try openPartDescriptor(appendAtOffset: baseOffset)
                completionHandler(.allow)
            } catch {
                completionHandler(.cancel)
                finish(with: error)
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            var reportValue: Int64?
            do {
                try lock.withLock {
                    guard !cancelledByHost, fd >= 0 else { return }
                    let nextBytes = currentBytes + Int64(data.count)
                    if request.expectedSize > 0, nextBytes > request.expectedSize {
                        throw LumineWeightManagerError.downloadFailed(
                            path: request.relativePath,
                            detail: "Downloaded bytes \(nextBytes) exceed expected \(request.expectedSize)"
                        )
                    }
                    try POSIXFileIO.writeAll(fd: fd, data: data)
                    currentBytes = nextBytes
                    let nowNs = DispatchTime.now().uptimeNanoseconds
                    let bytesDelta = currentBytes - lastReportedBytes
                    let elapsedNs = nowNs &- lastReportTimeNs
                    if bytesDelta >= 4 * 1024 * 1024 || elapsedNs >= 250_000_000 {
                        lastReportedBytes = currentBytes
                        lastReportTimeNs = nowNs
                        reportValue = currentBytes
                    }
                }
                if let reportValue {
                    onBytesUpdated(reportValue)
                }
            } catch {
                dataTask.cancel()
                finish(with: error)
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            let finalBytes = lock.withLock { () -> Int64 in
                closeFDLocked()
                return currentBytes
            }
            if lock.withLock({ rangeRetryRequested }) {
                finish(with: RangeRetryError())
                return
            }
            if lock.withLock({ cancelledByHost }) {
                finish(with: CancellationError())
                return
            }
            if let error {
                let nsErr = error as NSError
                if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled {
                    finish(with: CancellationError())
                } else {
                    finish(with: LumineWeightManagerError.downloadFailed(
                        path: request.relativePath,
                        detail: error.localizedDescription
                    ))
                }
                return
            }
            onBytesUpdated(finalBytes)
            finish(with: nil)
        }

        private func openPartDescriptor(appendAtOffset offset: Int64) throws {
            if lock.withLock({ cancelledByHost || hasFinished }) {
                throw CancellationError()
            }
            var st = stat()
            if lstat(request.partURL.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK {
                throw LumineVerificationError.symlinkRejected(request.partURL.path)
            }
            var flags = O_WRONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC
            if offset == 0 {
                flags |= O_TRUNC
            }
            let opened = Darwin.open(request.partURL.path, flags, 0o644)
            guard opened >= 0 else {
                throw LumineVerificationError.fileIOFailed(request.partURL.path, errno)
            }
            if offset > 0 && Darwin.lseek(opened, off_t(offset), SEEK_SET) < 0 {
                let err = errno
                _ = Darwin.close(opened)
                throw LumineVerificationError.fileIOFailed(request.partURL.path, err)
            }
            let cancelledAfterOpen = lock.withLock { () -> Bool in
                if cancelledByHost || hasFinished {
                    _ = Darwin.close(opened)
                    return true
                }
                closeFDLocked()
                self.fd = opened
                self.currentBytes = offset
                self.lastReportedBytes = offset
                self.lastReportTimeNs = DispatchTime.now().uptimeNanoseconds
                return false
            }
            if cancelledAfterOpen {
                throw CancellationError()
            }
        }

        private func closeFDLocked() {
            if fd >= 0 {
                _ = Darwin.close(fd)
                fd = -1
            }
        }

        private func finish(with error: Error?) {
            let cont = lock.withLock { () -> CheckedContinuation<Void, Error>? in
                if !hasFinished {
                    hasFinished = true
                    finishedError = error
                }
                closeFDLocked()
                let c = continuation
                continuation = nil
                return c
            }
            guard let cont else { return }
            if let error {
                cont.resume(throwing: error)
            } else {
                cont.resume()
            }
        }
    }
}

public final class LumineModelWeightManager: Sendable {
    public static let defaultHFEndpoint = "https://huggingface.co"

    public let modelsRootURL: URL
    private let shardDownloader: any LumineShardDownloading
    private let availableDiskSpaceProvider: @Sendable (URL) -> UInt64?

    public init(
        modelsRootURL: URL = LumineExternalRuntimeManager.defaultModelsRootURL(),
        shardDownloader: any LumineShardDownloading = URLSessionResumableShardDownloader(),
        availableDiskSpaceProvider: (@Sendable (URL) -> UInt64?)? = nil
    ) {
        self.modelsRootURL = modelsRootURL
        self.shardDownloader = shardDownloader
        self.availableDiskSpaceProvider = availableDiskSpaceProvider ?? Self.defaultAvailableDiskSpace
    }

    public static func defaultAvailableDiskSpace(at url: URL) -> UInt64? {
        let target = FileManager.default.fileExists(atPath: url.path)
            ? url
            : url.deletingLastPathComponent()
        if let values = try? target.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]
        ) {
            if let important = values.volumeAvailableCapacityForImportantUsage, important > 0 {
                return UInt64(important)
            }
            if let basic = values.volumeAvailableCapacity, basic > 0 {
                return UInt64(basic)
            }
        }
        return nil
    }

    public static func resolveShardURL(
        manifest: LumineWeightManifest,
        shardPath: String,
        hfEndpoint: String? = nil
    ) throws -> URL {
        let validatedModelID = try validateModelID(manifest.modelId)
        try validateRevision(manifest.revision)
        let validatedSegments = try validateShardRelativePath(shardPath)

        let rawEndpoint = normalizedEndpointString(hfEndpoint: hfEndpoint)
        guard let baseURL = URL(string: rawEndpoint),
              baseURL.scheme?.lowercased() == "https",
              let host = baseURL.host,
              !host.isEmpty else {
            throw LumineWeightManagerError.invalidEndpointURL(rawEndpoint)
        }

        var url = baseURL
        for part in validatedModelID.split(separator: "/") {
            url.appendPathComponent(String(part), isDirectory: false)
        }
        url.appendPathComponent("resolve", isDirectory: false)
        url.appendPathComponent(manifest.revision, isDirectory: false)
        for seg in validatedSegments {
            url.appendPathComponent(seg, isDirectory: false)
        }
        return url
    }

    private static func isValidModelID(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains(".."),
              !trimmed.contains("\\"),
              !trimmed.contains("\0"),
              !trimmed.hasPrefix("/"),
              !trimmed.hasSuffix("/") else {
            return false
        }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-/")
        return trimmed.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    private static func isValidRevision(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed != ".",
              trimmed != "..",
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains("\0") else {
            return false
        }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-")
        return trimmed.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    public func stagingDirectoryURL(for manifest: LumineWeightManifest) -> URL {
        modelsRootURL.appendingPathComponent(manifest.stagingDirectoryName(), isDirectory: true)
    }

    public func targetDirectoryURL(for manifest: LumineWeightManifest, quant: LumineQuantProfile) -> URL {
        modelsRootURL.appendingPathComponent(manifest.targetDirectoryName(quant: quant.rawValue), isDirectory: true)
    }

    public func checkDiskSpace(for manifest: LumineWeightManifest, stagingDir: URL) throws {
        guard !manifest.shards.isEmpty else {
            throw LumineWeightManagerError.invalidModelManifest("Manifest for '\(manifest.modelId)' has no shards")
        }
        let totalBytes = UInt64(max(0, manifest.totalBytes))
        let largestShard = UInt64(manifest.shards.map(\.size).max() ?? 0)
        var existingBytes: UInt64 = 0

        for shard in manifest.shards {
            let finalURL = Self.appendingRelativePath(shard.path, to: stagingDir)
            let partURL = URL(fileURLWithPath: finalURL.path + ".part")
            if let finalSize = regularFileSizeNoFollow(at: finalURL), finalSize == UInt64(max(0, shard.size)) {
                existingBytes &+= finalSize
            } else if let partSize = regularFileSizeNoFollow(at: partURL), partSize <= UInt64(max(0, shard.size)) {
                existingBytes &+= partSize
            }
        }

        let remainingDownload = totalBytes > existingBytes ? (totalBytes - existingBytes) : 0
        // With --delete-source-shards, conversion only needs roughly one shard plus metadata headroom.
        let extraSafety: UInt64 = totalBytes > 100_000_000 ? 2 * 1024 * 1024 * 1024 : 0
        let requiredBytes = remainingDownload &+ largestShard &+ extraSafety

        if let available = availableDiskSpaceProvider(modelsRootURL), available < requiredBytes {
            throw LumineWeightManagerError.insufficientDiskSpace(
                availableBytes: available,
                requiredBytes: requiredBytes
            )
        }
    }

    public func prepareModel(
        request: LumineModelPreparationRequest,
        onProgress: (@Sendable (LumineModelPreparationProgress) -> Void)? = nil
    ) async throws -> LumineWeightConversionSummary {
        let manifest = request.manifest
        guard !manifest.shards.isEmpty else {
            throw LumineWeightManagerError.invalidModelManifest("Manifest for '\(manifest.modelId)' has no shards")
        }
        guard Self.isValidModelID(manifest.modelId), Self.isValidRevision(manifest.revision) else {
            throw LumineWeightManagerError.invalidModelManifest(
                "Unsafe modelId '\(manifest.modelId)' or revision '\(manifest.revision)'"
            )
        }
        try ensureModelsRootDirectory()

        let resolvedQuant: LumineQuantProfile
        if request.quantProfile == .auto {
            onProgress?(LumineModelPreparationProgress(
                phase: .recommendingQuant,
                modelId: manifest.modelId,
                totalFiles: manifest.shards.count,
                totalBytes: manifest.totalBytes,
                detail: "Querying recommended MLX quantization profile"
            ))
            let rec = try await LumineSubprocessLauncher.recommendQuant(
                runtimeInfo: request.runtimeInfo,
                verifyLiveProcessCDHash: request.verifyLiveProcessCDHash
            )
            resolvedQuant = rec.recommendedProfile
        } else {
            resolvedQuant = request.quantProfile
        }

        let stagingDir = stagingDirectoryURL(for: manifest)
        let rootPath = modelsRootURL.resolvingSymlinksInPath().path
        let rootPrefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        guard stagingDir.standardizedFileURL.path.hasPrefix(rootPrefix) else {
            throw LumineWeightManagerError.invalidModelManifest("Staging directory escaped models root")
        }
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)

        onProgress?(LumineModelPreparationProgress(
            phase: .checkingDiskSpace,
            modelId: manifest.modelId,
            totalFiles: manifest.shards.count,
            totalBytes: manifest.totalBytes,
            detail: "Checking available disk space"
        ))
        try checkDiskSpace(for: manifest, stagingDir: stagingDir)

        let shardRequests = try manifest.shards.map { shard in
            let url = try Self.resolveShardURL(
                manifest: manifest,
                shardPath: shard.path,
                hfEndpoint: request.hfEndpoint
            )
            let dst = Self.appendingRelativePath(shard.path, to: stagingDir)
            let part = URL(fileURLWithPath: dst.path + ".part")
            return LumineShardDownloadRequest(
                url: url,
                destinationURL: dst,
                partURL: part,
                expectedSize: Int64(max(0, shard.size)),
                expectedSHA256: shard.sha256.lowercased(),
                relativePath: shard.path
            )
        }

        try await downloadAllShards(
            shardRequests,
            manifest: manifest,
            maxConcurrent: request.maxConcurrentDownloads,
            onProgress: onProgress
        )

        onProgress?(LumineModelPreparationProgress(
            phase: .verifyingShards,
            modelId: manifest.modelId,
            completedFiles: shardRequests.count,
            totalFiles: shardRequests.count,
            downloadedBytes: manifest.totalBytes,
            totalBytes: manifest.totalBytes,
            fractionCompleted: 0.90,
            detail: "Verifying downloaded source shards (SHA-256)"
        ))
        try verifyDownloadedStagingShards(manifest: manifest, stagingDir: stagingDir)

        let dstDir = targetDirectoryURL(for: manifest, quant: resolvedQuant)
        onProgress?(LumineModelPreparationProgress(
            phase: .converting,
            modelId: manifest.modelId,
            completedFiles: shardRequests.count,
            totalFiles: shardRequests.count,
            downloadedBytes: manifest.totalBytes,
            totalBytes: manifest.totalBytes,
            fractionCompleted: 0.90,
            detail: "Converting weights locally (\(resolvedQuant.rawValue))"
        ))

        let convOpts = LumineSubprocessLauncher.ConvertWeightsOptions(
            runtimeInfo: request.runtimeInfo,
            sourceDirectoryURL: stagingDir,
            destinationDirectoryURL: dstDir,
            quantProfile: resolvedQuant,
            verifiedSourceManifestURL: request.verifiedIndexURL,
            modelID: manifest.modelId,
            deleteSourceShards: true,
            verifyLiveProcessCDHash: request.verifyLiveProcessCDHash
        )

        let summary = try await LumineSubprocessLauncher.convertWeights(options: convOpts) { event in
            guard event.event == "loadingModel" || event.event == "starting" || event.event == "ready" else {
                return
            }
            let subFraction = min(1.0, max(0.0, event.progress ?? 0.0))
            let combined = 0.90 + (0.10 * subFraction)
            onProgress?(LumineModelPreparationProgress(
                phase: .converting,
                modelId: manifest.modelId,
                currentFile: event.detail ?? event.message,
                completedFiles: shardRequests.count,
                totalFiles: shardRequests.count,
                downloadedBytes: manifest.totalBytes,
                totalBytes: manifest.totalBytes,
                fractionCompleted: combined,
                detail: event.detail ?? event.message
            ))
        }

        onProgress?(LumineModelPreparationProgress(
            phase: .completed,
            modelId: manifest.modelId,
            completedFiles: shardRequests.count,
            totalFiles: shardRequests.count,
            downloadedBytes: manifest.totalBytes,
            totalBytes: manifest.totalBytes,
            fractionCompleted: 1.0,
            detail: "Converted \(summary.outputDir)"
        ))
        return summary
    }

    public func scanInstalledModels() -> [LumineLocalModelRecord] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: modelsRootURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var models: [LumineLocalModelRecord] = []
        for entry in entries {
            let name = entry.lastPathComponent
            if name.hasPrefix(".staging-") { continue }
            var st = stat()
            guard lstat(entry.path, &st) == 0,
                  (st.st_mode & S_IFMT) == S_IFDIR else {
                continue
            }
            if let record = try? verifyLocalModelDirectory(at: entry) {
                models.append(record)
            }
        }
        return models.sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
    }

    public func verifyLocalModelDirectory(at directoryURL: URL) throws -> LumineLocalModelRecord {
        let stdDir = directoryURL.standardizedFileURL
        var dirStat = stat()
        guard lstat(stdDir.path, &dirStat) == 0,
              (dirStat.st_mode & S_IFMT) == S_IFDIR else {
            throw LumineWeightManagerError.modelDirectoryInvalid("'\(stdDir.path)' is not a regular directory")
        }

        let requiredNames = ["config.json", "tokenizer.json", "action_dfa.bin", "weights.sha256"]
        for name in requiredNames {
            let fileURL = stdDir.appendingPathComponent(name, isDirectory: false)
            guard regularFileSizeNoFollow(at: fileURL) != nil else {
                throw LumineWeightManagerError.modelDirectoryInvalid("Missing required file '\(name)'")
            }
        }

        let contents = try FileManager.default.contentsOfDirectory(
            at: stdDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )
        var shardCount = 0
        var totalBytes: Int64 = 0
        for item in contents {
            guard let size = regularFileSizeNoFollow(at: item) else { continue }
            totalBytes += Int64(size)
            if item.pathExtension == "safetensors" {
                shardCount += 1
            }
        }
        guard shardCount >= 1 else {
            throw LumineWeightManagerError.modelDirectoryInvalid(
                "No .safetensors files in '\(stdDir.lastPathComponent)'"
            )
        }

        let configURL = stdDir.appendingPathComponent("config.json", isDirectory: false)
        let configData = try Data(contentsOf: configURL)
        let configJSON = (try? JSONSerialization.jsonObject(with: configData) as? [String: Any]) ?? [:]
        let modelId = (configJSON["lumine_source_model"] as? String) ?? stdDir.lastPathComponent
        let revision = configJSON["lumine_source_revision"] as? String
        let quant = (configJSON["lumine_quant_profile"] as? String)
            ?? String(stdDir.lastPathComponent.split(separator: "-").last ?? "unknown")

        return LumineLocalModelRecord(
            id: stdDir.lastPathComponent,
            directoryPath: stdDir.path,
            modelId: modelId,
            revision: revision,
            quant: quant,
            totalBytes: totalBytes,
            shardCount: shardCount,
            hasWeightsSha256: true,
            hasActionDFA: true
        )
    }

    public func deleteLocalModel(at directoryURL: URL) throws {
        let rootStd = modelsRootURL.standardizedFileURL.path
        let targetStd = directoryURL.standardizedFileURL
        guard targetStd.deletingLastPathComponent().path == rootStd else {
            throw LumineWeightManagerError.modelDirectoryInvalid(
                "Refusing to delete '\(targetStd.path)' outside '\(rootStd)'"
            )
        }
        var st = stat()
        guard lstat(targetStd.path, &st) == 0 else {
            throw LumineWeightManagerError.modelDirectoryInvalid("Directory '\(targetStd.path)' does not exist")
        }
        if (st.st_mode & S_IFMT) == S_IFLNK {
            throw LumineVerificationError.symlinkRejected(targetStd.path)
        }
        try FileManager.default.removeItem(at: targetStd)
    }

    // MARK: - Private Helpers

    private func ensureModelsRootDirectory() throws {
        try FileManager.default.createDirectory(at: modelsRootURL, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableRoot = modelsRootURL
        try mutableRoot.setResourceValues(values)
    }

    private func downloadAllShards(
        _ requests: [LumineShardDownloadRequest],
        manifest: LumineWeightManifest,
        maxConcurrent: Int,
        onProgress: (@Sendable (LumineModelPreparationProgress) -> Void)?
    ) async throws {
        let aggregator = DownloadProgressAggregator(
            modelId: manifest.modelId,
            totalFiles: requests.count,
            totalBytes: manifest.totalBytes
        )
        onProgress?(aggregator.snapshot(currentFile: requests.first?.relativePath))

        let limit = max(1, min(4, maxConcurrent))
        try await withThrowingTaskGroup(of: Void.self) { group in
            var nextIndex = 0
            let downloader = self.shardDownloader

            for _ in 0..<min(limit, requests.count) {
                let req = requests[nextIndex]
                nextIndex += 1
                group.addTask {
                    try await downloader.downloadShard(req) { bytes in
                        let snap = aggregator.update(file: req.relativePath, bytes: bytes, completed: false)
                        onProgress?(snap)
                    }
                    let snap = aggregator.update(file: req.relativePath, bytes: req.expectedSize, completed: true)
                    onProgress?(snap)
                }
            }

            while try await group.next() != nil {
                try Task.checkCancellation()
                if nextIndex < requests.count {
                    let req = requests[nextIndex]
                    nextIndex += 1
                    group.addTask {
                        try await downloader.downloadShard(req) { bytes in
                            let snap = aggregator.update(file: req.relativePath, bytes: bytes, completed: false)
                            onProgress?(snap)
                        }
                        let snap = aggregator.update(file: req.relativePath, bytes: req.expectedSize, completed: true)
                        onProgress?(snap)
                    }
                }
            }
        }
    }

    private func verifyDownloadedStagingShards(manifest: LumineWeightManifest, stagingDir: URL) throws {
        for shard in manifest.shards {
            let fileURL = Self.appendingRelativePath(shard.path, to: stagingDir)
            let (digest, byteCount) = try LumineRuntimeVerifier.sha256AndSizeNoFollow(at: fileURL.path)
            guard byteCount == shard.size else {
                throw LumineWeightManagerError.shardVerificationFailed(
                    path: shard.path,
                    detail: "size mismatch (expected \(shard.size), got \(byteCount))"
                )
            }
            guard digest == shard.sha256.lowercased() else {
                throw LumineWeightManagerError.shardVerificationFailed(
                    path: shard.path,
                    detail: "SHA-256 mismatch (expected \(shard.sha256.lowercased()), got \(digest))"
                )
            }
        }
    }

    private func regularFileSizeNoFollow(at url: URL) -> UInt64? {
        var st = stat()
        guard lstat(url.path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size >= 0 else {
            return nil
        }
        return UInt64(st.st_size)
    }

    private static func normalizedEndpointString(hfEndpoint: String?) -> String {
        if let custom = hfEndpoint?.trimmingCharacters(in: .whitespacesAndNewlines),
           !custom.isEmpty {
            return custom.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }
        if let envEndpoint = ProcessInfo.processInfo.environment["HF_ENDPOINT"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !envEndpoint.isEmpty {
            return envEndpoint.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }
        return defaultHFEndpoint
    }

    private static func validateModelID(_ modelID: String) throws -> String {
        let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else {
            throw LumineWeightManagerError.invalidModelManifest("modelId must be '<org>/<repo>', got '\(modelID)'")
        }
        let validChars = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-")
        for part in parts {
            guard !part.isEmpty, part != ".", part != "..",
                  part.unicodeScalars.allSatisfy({ validChars.contains($0) }) else {
                throw LumineWeightManagerError.invalidModelManifest("Unsafe modelId '\(modelID)'")
            }
        }
        return trimmed
    }

    private static func validateRevision(_ revision: String) throws {
        let hexSet = CharacterSet(charactersIn: "0123456789abcdefABCDEF")
        guard revision.count == 40, revision.unicodeScalars.allSatisfy({ hexSet.contains($0) }) else {
            throw LumineWeightManagerError.invalidModelManifest(
                "revision must be a 40-char commit SHA, got '\(revision)'"
            )
        }
    }

    private static func validateShardRelativePath(_ path: String) throws -> [String] {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\\"), !path.contains("\0") else {
            throw LumineWeightManagerError.invalidShardPath(path)
        }
        let segments = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        let validChars = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-")
        for seg in segments {
            guard !seg.isEmpty, seg != ".", seg != "..",
                  seg.unicodeScalars.allSatisfy({ validChars.contains($0) }) else {
                throw LumineWeightManagerError.invalidShardPath(path)
            }
        }
        return segments
    }

    private static func appendingRelativePath(_ relativePath: String, to rootURL: URL) -> URL {
        var result = rootURL
        let segments = relativePath.split(separator: "/").map(String.init)
        for (idx, seg) in segments.enumerated() {
            let isDir = idx + 1 < segments.count
            result.appendPathComponent(seg, isDirectory: isDir)
        }
        return result
    }

    private final class DownloadProgressAggregator: @unchecked Sendable {
        private let lock = NSLock()
        private let modelId: String
        private let totalFiles: Int
        private let totalBytes: Int64
        private var perFileBytes: [String: Int64] = [:]
        private var completedSet: Set<String> = []

        init(modelId: String, totalFiles: Int, totalBytes: Int64) {
            self.modelId = modelId
            self.totalFiles = totalFiles
            self.totalBytes = max(1, totalBytes)
        }

        func update(file: String, bytes: Int64, completed: Bool) -> LumineModelPreparationProgress {
            lock.withLock {
                perFileBytes[file] = max(perFileBytes[file] ?? 0, bytes)
                if completed {
                    completedSet.insert(file)
                }
                return makeSnapshotLocked(currentFile: file)
            }
        }

        func snapshot(currentFile: String?) -> LumineModelPreparationProgress {
            lock.withLock {
                makeSnapshotLocked(currentFile: currentFile)
            }
        }

        private func makeSnapshotLocked(currentFile: String?) -> LumineModelPreparationProgress {
            let sumBytes = perFileBytes.values.reduce(Int64(0), +)
            let downloadFraction = min(1.0, Double(sumBytes) / Double(totalBytes)) * 0.90
            return LumineModelPreparationProgress(
                phase: .downloading,
                modelId: modelId,
                currentFile: currentFile,
                completedFiles: completedSet.count,
                totalFiles: totalFiles,
                downloadedBytes: sumBytes,
                totalBytes: totalBytes,
                fractionCompleted: downloadFraction,
                detail: currentFile
            )
        }
    }
}
