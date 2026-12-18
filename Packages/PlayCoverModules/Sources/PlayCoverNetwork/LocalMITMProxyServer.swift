import CFNetwork
import CryptoKit
import Darwin
import Foundation
import Network
import PlayCoverCore
import Security
import Synchronization

public enum MITMProxyError: Error, LocalizedError, Sendable {
    case failedToStartListener(String)
    case upstreamConnectionFailed(String)
    case invalidHTTPRequest(String)

    public var errorDescription: String? {
        switch self {
        case let .failedToStartListener(msg):
            return "MITM listener failed: \(msg)"
        case let .upstreamConnectionFailed(msg):
            return "Upstream connection failed: \(msg)"
        case let .invalidHTTPRequest(msg):
            return "Malformed HTTP request: \(msg)"
        }
    }
}

private enum HTTPBodyFraming: Equatable, Sendable {
    case none
    case contentLength(Int)
    case chunked
    case closeDelimited
}

private struct StreamCaptureSummary: Sendable {
    let data: Data
    let truncated: Bool
    let totalBytes: Int
}

private struct CaptureAccumulator: Sendable {
    var captured = Data()
    var truncated = false
    var totalBytes = 0
    let limit: Int

    mutating func append(_ chunk: Data) {
        guard limit > 0, !chunk.isEmpty else { return }
        if captured.count >= limit {
            truncated = true
            return
        }
        let remaining = limit - captured.count
        if chunk.count <= remaining {
            captured.append(chunk)
        } else {
            captured.append(chunk.prefix(remaining))
            truncated = true
        }
    }

    var summary: StreamCaptureSummary {
        StreamCaptureSummary(data: captured, truncated: truncated, totalBytes: totalBytes)
    }
}

private enum ChunkedBufferPreRead: Sendable {
    case complete(Data)
    case overflow(bufferedPrefix: Data, nextChunkSize: Int)
}

private enum CloseDelimitedBufferPreRead: Sendable {
    case complete(Data)
    case overflow(bufferedPrefix: Data)
}

actor BufferedConnection {
    private static let sharedTimerQueue = DispatchQueue(
        label: "app.makedie.MacOver.MITMProxy.connTimer",
        qos: .utility
    )

    nonisolated let connection: NWConnection
    private var buffer = Data()
    private var readOffset = 0
    private var idleTimer: DispatchSourceTimer?

    init(connection: NWConnection) {
        self.connection = connection
    }

    deinit {
        idleTimer?.setEventHandler {}
        idleTimer?.cancel()
    }

    var hasBufferedUnreadBytes: Bool {
        readOffset < buffer.count
    }

    private func compactIfNeeded() {
        if readOffset >= buffer.count {
            buffer.removeAll(keepingCapacity: true)
            readOffset = 0
        } else if readOffset >= 65_536 {
            let remaining = buffer.count - readOffset
            let compacted = buffer.withUnsafeBytes { raw -> Data in
                guard let base = raw.baseAddress else { return Data() }
                return Data(bytes: base.advanced(by: readOffset), count: remaining)
            }
            buffer = compacted
            readOffset = 0
        }
    }

    private func armIdleTimer(timeoutSeconds: Double) {
        let timer: DispatchSourceTimer
        if let existing = idleTimer {
            timer = existing
        } else {
            let created = DispatchSource.makeTimerSource(queue: Self.sharedTimerQueue)
            let conn = connection
            created.setEventHandler {
                conn.cancel()
            }
            created.resume()
            idleTimer = created
            timer = created
        }
        timer.schedule(deadline: .now() + max(1.0, timeoutSeconds), leeway: .milliseconds(250))
    }

    private func disarmIdleTimer() {
        idleTimer?.schedule(deadline: .distantFuture, leeway: .seconds(60))
    }

    func drainRemainder() -> Data {
        guard readOffset < buffer.count else {
            buffer.removeAll(keepingCapacity: false)
            readOffset = 0
            return Data()
        }
        let out = readOffset == 0 ? buffer : Data(buffer[readOffset...])
        buffer.removeAll(keepingCapacity: false)
        readOffset = 0
        return out
    }

    func receiveChunk(idleTimeoutSeconds: Double = 120.0) async throws -> Data {
        let conn = connection
        armIdleTimer(timeoutSeconds: idleTimeoutSeconds)
        defer { disarmIdleTimer() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
                    if let data, !data.isEmpty {
                        continuation.resume(returning: data)
                    } else if isComplete {
                        continuation.resume(returning: Data())
                    } else if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume(returning: Data())
                    }
                }
            }
        } onCancel: {
            conn.cancel()
        }
    }

    func readUpTo(maxCount: Int) async throws -> Data {
        guard maxCount > 0 else { return Data() }
        if readOffset >= buffer.count {
            compactIfNeeded()
            let chunk = try await receiveChunk()
            if chunk.isEmpty {
                return Data()
            }
            if chunk.count <= maxCount {
                return chunk
            }
            buffer.append(chunk)
        }
        let available = buffer.count - readOffset
        let takeCount = min(maxCount, available)
        let out = Data(buffer[readOffset..<(readOffset + takeCount)])
        readOffset += takeCount
        compactIfNeeded()
        return out
    }

    private func readUntil(
        delimiter: Data,
        maxBytes: Int,
        overflowLabel: String,
        throwOnPartialEOF: Bool
    ) async throws -> Data? {
        let overlap = delimiter.count - 1
        var scanFrom = readOffset
        while true {
            if buffer.count - readOffset >= delimiter.count {
                let searchStart = max(readOffset, scanFrom)
                if searchStart < buffer.count,
                   let range = buffer.range(of: delimiter, in: searchStart..<buffer.endIndex) {
                    if range.lowerBound - readOffset > maxBytes {
                        throw MITMProxyError.invalidHTTPRequest("HTTP \(overflowLabel) exceeds \(maxBytes) bytes")
                    }
                    let slice = Data(buffer[readOffset..<range.lowerBound])
                    readOffset = range.upperBound
                    compactIfNeeded()
                    return slice
                }
                scanFrom = max(readOffset, buffer.count - overlap)
            }
            if buffer.count - readOffset > maxBytes {
                throw MITMProxyError.invalidHTTPRequest("HTTP \(overflowLabel) exceeds \(maxBytes) bytes")
            }
            let chunk = try await receiveChunk()
            if chunk.isEmpty {
                if throwOnPartialEOF && readOffset < buffer.count {
                    throw MITMProxyError.upstreamConnectionFailed("Premature EOF before CRLF in HTTP stream")
                }
                if throwOnPartialEOF {
                    compactIfNeeded()
                }
                return nil
            }
            buffer.append(chunk)
        }
    }

    func readHeaderBlock(maxBytes: Int = 131_072) async throws -> Data? {
        try await readUntil(
            delimiter: Data([0x0D, 0x0A, 0x0D, 0x0A]),
            maxBytes: maxBytes,
            overflowLabel: "header",
            throwOnPartialEOF: false
        )
    }

    func readExact(count: Int) async throws -> Data {
        guard count > 0 else { return Data() }
        while (buffer.count - readOffset) < count {
            let chunk = try await receiveChunk()
            if chunk.isEmpty {
                let got = buffer.count - readOffset
                throw MITMProxyError.upstreamConnectionFailed(
                    "Premature EOF while reading HTTP body (expected \(count) bytes, got \(got))"
                )
            }
            buffer.append(chunk)
        }
        let out = Data(buffer[readOffset..<(readOffset + count)])
        readOffset += count
        compactIfNeeded()
        return out
    }

    func readLine(maxBytes: Int = 16_384) async throws -> String? {
        guard let lineBytes = try await readUntil(
            delimiter: Data([0x0D, 0x0A]),
            maxBytes: maxBytes,
            overflowLabel: "line",
            throwOnPartialEOF: true
        ) else {
            return nil
        }
        return String(data: lineBytes, encoding: .utf8) ?? String(data: lineBytes, encoding: .isoLatin1)
    }

    static func parseChunkSize(from sizeLine: String) throws -> Int {
        let sizeToken = sizeLine.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
        guard !sizeToken.isEmpty,
              !sizeToken.hasPrefix("+"),
              !sizeToken.hasPrefix("-"),
              sizeToken.unicodeScalars.allSatisfy({ scalar in
                  let v = scalar.value
                  return (v >= 0x30 && v <= 0x39)
                      || (v >= 0x41 && v <= 0x46)
                      || (v >= 0x61 && v <= 0x66)
              }),
              let chunkSize = Int(sizeToken, radix: 16),
              chunkSize >= 0,
              chunkSize <= 256 * 1024 * 1024 else {
            throw MITMProxyError.invalidHTTPRequest("Invalid chunk length: \(sizeLine)")
        }
        return chunkSize
    }

    static func appendCaptured(
        _ chunk: Data,
        into captured: inout Data,
        truncated: inout Bool,
        limit: Int
    ) {
        var acc = CaptureAccumulator(captured: captured, truncated: truncated, totalBytes: 0, limit: limit)
        acc.append(chunk)
        captured = acc.captured
        truncated = acc.truncated
    }

    fileprivate func streamFixedLength(
        count: Int,
        to destination: BufferedConnection?,
        captureLimit: Int,
        leadingWirePrefix: Data? = nil,
        onPrefixSent: (@Sendable () -> Void)? = nil
    ) async throws -> StreamCaptureSummary {
        if count <= 0 {
            if let destination, let leadingWirePrefix, !leadingWirePrefix.isEmpty {
                try await destination.writeAll(leadingWirePrefix)
                onPrefixSent?()
            }
            return StreamCaptureSummary(data: Data(), truncated: false, totalBytes: 0)
        }
        var remaining = count
        var acc = CaptureAccumulator(limit: captureLimit)
        var pendingPrefix = leadingWirePrefix
        while remaining > 0 {
            let chunk = try await readUpTo(maxCount: min(65_536, remaining))
            if chunk.isEmpty {
                throw MITMProxyError.upstreamConnectionFailed(
                    "Premature EOF while streaming HTTP body (\(remaining) bytes remaining)"
                )
            }
            if let destination {
                if let prefix = pendingPrefix, !prefix.isEmpty {
                    var combined = prefix
                    combined.append(chunk)
                    pendingPrefix = nil
                    onPrefixSent?()
                    try await destination.writeAll(combined)
                } else {
                    try await destination.writeAll(chunk)
                }
            }
            acc.append(chunk)
            acc.totalBytes += chunk.count
            remaining -= chunk.count
        }
        return acc.summary
    }

    func consumeChunkedTrailers() async throws {
        var trailerCount = 0
        while true {
            guard let trailer = try await readLine() else {
                throw MITMProxyError.upstreamConnectionFailed("Premature EOF in chunked trailers")
            }
            if trailer.isEmpty {
                break
            }
            trailerCount += 1
            if trailerCount > 128 {
                throw MITMProxyError.invalidHTTPRequest("Too many chunked trailers")
            }
        }
    }

    private func readAndForwardChunkPayload(
        size: Int,
        to destination: BufferedConnection?,
        acc: inout CaptureAccumulator
    ) async throws {
        let sizeHeader = "\(String(size, radix: 16))\r\n"
        acc.totalBytes += sizeHeader.utf8.count
        if size <= 65_536 {
            let payload = try await readExact(count: size)
            let trailingCRLF = try await readExact(count: 2)
            guard trailingCRLF == Data([0x0D, 0x0A]) else {
                throw MITMProxyError.invalidHTTPRequest("Missing CRLF after HTTP chunk payload")
            }
            if let destination {
                var combined = Data(capacity: sizeHeader.utf8.count + payload.count + 2)
                combined.append(contentsOf: sizeHeader.utf8)
                combined.append(payload)
                combined.append(contentsOf: [0x0D, 0x0A])
                try await destination.writeAll(combined)
            }
            acc.append(payload)
            acc.totalBytes += size + 2
            return
        }
        if let destination {
            try await destination.writeAll(Data(sizeHeader.utf8))
        }
        var remaining = size
        while remaining > 0 {
            let chunk = try await readUpTo(maxCount: min(65_536, remaining))
            if chunk.isEmpty {
                throw MITMProxyError.upstreamConnectionFailed(
                    "Premature EOF mid-chunk (\(remaining) bytes remaining)"
                )
            }
            if let destination {
                try await destination.writeAll(chunk)
            }
            acc.append(chunk)
            acc.totalBytes += chunk.count
            remaining -= chunk.count
        }
        let trailingCRLF = try await readExact(count: 2)
        guard trailingCRLF == Data([0x0D, 0x0A]) else {
            throw MITMProxyError.invalidHTTPRequest("Missing CRLF after HTTP chunk payload")
        }
        if let destination {
            try await destination.writeAll(Data([0x0D, 0x0A]))
        }
        acc.totalBytes += 2
    }

    fileprivate func streamChunkedBody(
        to destination: BufferedConnection?,
        captureLimit: Int,
        bufferedPrefix: Data = Data(),
        firstChunkSize: Int? = nil
    ) async throws -> StreamCaptureSummary {
        var acc = CaptureAccumulator(limit: captureLimit)
        if let destination, !bufferedPrefix.isEmpty {
            let prefixHeader = "\(String(bufferedPrefix.count, radix: 16))\r\n"
            var combined = Data(capacity: prefixHeader.utf8.count + bufferedPrefix.count + 2)
            combined.append(contentsOf: prefixHeader.utf8)
            combined.append(bufferedPrefix)
            combined.append(contentsOf: [0x0D, 0x0A])
            try await destination.writeAll(combined)
            acc.append(bufferedPrefix)
            acc.totalBytes += combined.count
        }
        if let firstChunkSize {
            try await readAndForwardChunkPayload(size: firstChunkSize, to: destination, acc: &acc)
        }
        while true {
            guard let sizeLine = try await readLine() else {
                throw MITMProxyError.upstreamConnectionFailed("Premature EOF before chunk size")
            }
            let chunkSize = try Self.parseChunkSize(from: sizeLine)
            if chunkSize == 0 {
                try await consumeChunkedTrailers()
                if let destination {
                    try await destination.writeAll(Data("0\r\n\r\n".utf8))
                }
                acc.totalBytes += 5
                break
            }
            try await readAndForwardChunkPayload(size: chunkSize, to: destination, acc: &acc)
        }
        return acc.summary
    }

    fileprivate func streamUntilEOF(
        to destination: BufferedConnection?,
        captureLimit: Int,
        initialCaptured: Data = Data(),
        initialTruncated: Bool = false,
        initialTotalBytes: Int = 0
    ) async throws -> StreamCaptureSummary {
        var totalBytes = initialTotalBytes
        var captured = initialCaptured
        var truncated = initialTruncated
        while true {
            let chunk = try await readUpTo(maxCount: 65_536)
            if chunk.isEmpty {
                break
            }
            if let destination {
                try await destination.writeAll(chunk)
            }
            Self.appendCaptured(chunk, into: &captured, truncated: &truncated, limit: captureLimit)
            totalBytes += chunk.count
        }
        return StreamCaptureSummary(data: captured, truncated: truncated, totalBytes: totalBytes)
    }

    func writeAll(_ data: Data, timeoutSeconds: Double = 30.0) async throws {
        guard !data.isEmpty else { return }
        let ok = await LocalMITMProxyServer.sendAsync(data, on: connection, timeoutSeconds: timeoutSeconds)
        if !ok {
            throw MITMProxyError.upstreamConnectionFailed("Socket write failed or timed out")
        }
    }
}

private struct ParsedHTTPRequestHead {
    let method: String
    let target: String
    let version: String
    let headers: [(name: String, value: String)]
    let headerMap: [String: String]
}

private struct ParsedHTTPResponseHead {
    let statusCode: Int
    let reasonPhrase: String
    let version: String
    let headers: [(name: String, value: String)]
    let headerMap: [String: String]
}

public actor LocalMITMProxyServer {
    private struct ShutdownHandles: @unchecked Sendable {
        var stopped = false
        var listeners: [UUID: NWListener] = [:]
        var connections: [UUID: NWConnection] = [:]
        var countedClientTokens: Set<UUID> = []
    }

    private struct SecCertificateBox: @unchecked Sendable {
        let cert: SecCertificate
    }

    private struct RuntimeSnapshot: Sendable {
        var config: MITMServerConfiguration
        var ruleEngine: CanonicalNetworkRuleEngine
        var rewriteEngine: NetworkRewriteEngine
        var upstreamCustomAnchors: [SecCertificateBox]
        var anchorsGeneration: UInt64
        var boundListenPort: UInt16
        var allowedClientPIDs: Set<pid_t>?
        var terminatorPorts: Set<UInt16>
        var stopped: Bool
    }

    private struct UpstreamPoolKey: Hashable, Sendable {
        let targetHost: String
        let connectHost: String
        let sniHost: String
        let port: UInt16
        let useTLS: Bool
        let anchorsGeneration: UInt64
        let upstreamProxyHost: String?
        let upstreamProxyPort: UInt16?
    }

    private struct PooledUpstreamConnection: @unchecked Sendable {
        let conn: NWConnection
        let stream: BufferedConnection
        let token: UUID
        let lastUsed: ContinuousClock.Instant
    }

    private struct UpstreamPoolState: @unchecked Sendable {
        var buckets: [UpstreamPoolKey: [PooledUpstreamConnection]] = [:]
        var lruOrder: [(key: UpstreamPoolKey, token: UUID)] = []
        var totalCount = 0
    }

    private struct CachedPIDExecInfo: Sendable {
        let execPath: String
        let standardizedPath: String
        let resolvedPath: String
        let isAppleHelper: Bool
    }

    private struct PIDIdentityKey: Hashable, Sendable {
        let pid: pid_t
        let startSec: UInt64
        let startUSec: UInt64
    }

    private struct CachedSystemProxyConfig: Sendable {
        let host: String
        let port: UInt16
        let isSOCKS: Bool
        let exceptions: [String]
    }

    private var leafIssuer: X509LeafIssuer
    private var rootCertificateDER: Data
    public let captureStore: TrafficCaptureStore
    private var upstreamCustomAnchorDERs: [Data]
    private var allowedClientPIDs: Set<pid_t>?

    private var config: MITMServerConfiguration
    private var cachedRuleEngine: CanonicalNetworkRuleEngine
    private var cachedRewriteEngine: NetworkRewriteEngine
    private let allowedClientBundlePrefixes: [String]?
    private let queue = DispatchQueue(
        label: "app.makedie.MacOver.MITMProxy",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private let listenerQueue = DispatchQueue(
        label: "app.makedie.MacOver.MITMProxy.listener",
        qos: .userInitiated
    )
    private let runtimeSnapshot: Mutex<RuntimeSnapshot>
    private let shutdownHandles = Mutex<ShutdownHandles>(ShutdownHandles())
    private let internalBridgePorts = Mutex<Set<UInt32>>([])
    private let upstreamPool = Mutex<UpstreamPoolState>(UpstreamPoolState())
    private let pidExecCache = Mutex<[PIDIdentityKey: CachedPIDExecInfo]>([:])
    private static let cachedSystemProxy = Mutex<(
        config: CachedSystemProxyConfig?,
        expiresAt: ContinuousClock.Instant
    )?>(nil)
    private var listener: NWListener?
    private var listenerToken: UUID?
    private var boundListenPort: UInt16 = 0
    private var isStopped = false
    private var terminators: [String: (port: UInt16, listener: NWListener, token: UUID)] = [:]
    private var activeTerminatorHandshakes: [String: Int] = [:]
    private var pendingTerminators: [String: Task<UInt16, Error>] = [:]
    private var terminatorOrder: [String] = []
    private let maxTerminators = 256
    private let cachedDynamicHelperPIDs = Mutex<[pid_t]>([])
    private let maxCachedDynamicHelperPIDs = 16

    public init(
        rootCertificateDER: Data,
        rootPrivateKeyDER: Data,
        configuration: MITMServerConfiguration,
        captureStore: TrafficCaptureStore? = nil,
        upstreamTrustOverrideDER: Data? = nil,
        upstreamCustomAnchorDERs: [Data] = [],
        allowedClientPIDs: Set<pid_t>? = nil,
        allowedClientAppBundleURL: URL? = nil
    ) throws {
        self.leafIssuer = try X509LeafIssuer(
            rootCertificateDER: rootCertificateDER,
            rootPrivateKeyDER: rootPrivateKeyDER
        )
        self.rootCertificateDER = rootCertificateDER
        self.config = configuration
        let ruleEngine = CanonicalNetworkRuleEngine(rawPatterns: configuration.blockedURLPatterns)
        let rewriteEngine = NetworkRewriteEngine(rules: configuration.rewriteRules)
        self.cachedRuleEngine = ruleEngine
        self.cachedRewriteEngine = rewriteEngine
        self.captureStore = captureStore ?? TrafficCaptureStore(bundleID: configuration.bundleID)
        var anchors = upstreamCustomAnchorDERs
        if let upstreamTrustOverrideDER {
            anchors.append(upstreamTrustOverrideDER)
        }
        self.upstreamCustomAnchorDERs = anchors
        let parsedAnchors = anchors.compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }
            .map { SecCertificateBox(cert: $0) }
        self.allowedClientPIDs = allowedClientPIDs
        self.runtimeSnapshot = Mutex(RuntimeSnapshot(
            config: configuration,
            ruleEngine: ruleEngine,
            rewriteEngine: rewriteEngine,
            upstreamCustomAnchors: parsedAnchors,
            anchorsGeneration: 1,
            boundListenPort: 0,
            allowedClientPIDs: allowedClientPIDs,
            terminatorPorts: [],
            stopped: false
        ))
        if let bundleURL = allowedClientAppBundleURL {
            var prefixes: [String] = []
            let resolved = bundleURL.resolvingSymlinksInPath().standardizedFileURL.path
            let standardized = bundleURL.standardizedFileURL.path
            for raw in [resolved, standardized] where !raw.isEmpty {
                let normalized = raw.hasSuffix("/") ? raw : raw + "/"
                if !prefixes.contains(normalized) {
                    prefixes.append(normalized)
                }
            }
            self.allowedClientBundlePrefixes = prefixes.isEmpty ? nil : prefixes
        } else {
            self.allowedClientBundlePrefixes = nil
        }
    }

    public func updateConfiguration(_ newConfig: MITMServerConfiguration) {
        let shouldDrainPool = config.hostOverrides != newConfig.hostOverrides
            || config.blockLoopbackTargets != newConfig.blockLoopbackTargets
        let newRuleEngine = CanonicalNetworkRuleEngine(rawPatterns: newConfig.blockedURLPatterns)
        let newRewriteEngine = NetworkRewriteEngine(rules: newConfig.rewriteRules)
        self.config = newConfig
        self.cachedRuleEngine = newRuleEngine
        self.cachedRewriteEngine = newRewriteEngine
        runtimeSnapshot.withLock {
            $0.config = newConfig
            $0.ruleEngine = newRuleEngine
            $0.rewriteEngine = newRewriteEngine
        }
        if shouldDrainPool {
            drainUpstreamPool()
        }
    }

    public func updateUpstreamCustomAnchors(_ ders: [Data]) {
        self.upstreamCustomAnchorDERs = ders
        let parsedAnchors = ders.compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }
            .map { SecCertificateBox(cert: $0) }
        runtimeSnapshot.withLock {
            $0.upstreamCustomAnchors = parsedAnchors
            $0.anchorsGeneration &+= 1
        }
        drainUpstreamPool()
    }

    public func updateAllowedClientPIDs(_ pids: Set<pid_t>?) {
        self.allowedClientPIDs = pids
        runtimeSnapshot.withLock {
            $0.allowedClientPIDs = pids
        }
    }

    var currentStaticAllowedClientPIDs: Set<pid_t>? {
        allowedClientPIDs
    }

    public func updateRootCA(certificateDER: Data, privateKeyDER: Data) throws {
        guard certificateDER != rootCertificateDER else { return }
        let nextIssuer = try X509LeafIssuer(
            rootCertificateDER: certificateDER,
            rootPrivateKeyDER: privateKeyDER
        )
        self.leafIssuer = nextIssuer
        self.rootCertificateDER = certificateDER
        for pending in pendingTerminators.values {
            pending.cancel()
        }
        pendingTerminators.removeAll()
        for entry in terminators.values {
            entry.listener.cancel()
            unregisterShutdownListener(token: entry.token)
        }
        terminators.removeAll()
        terminatorOrder.removeAll()
        runtimeSnapshot.withLock { $0.terminatorPorts.removeAll() }
    }

    private nonisolated func drainUpstreamPool() {
        let evicted = upstreamPool.withLock { pool -> [PooledUpstreamConnection] in
            var all: [PooledUpstreamConnection] = []
            for list in pool.buckets.values {
                all.append(contentsOf: list)
            }
            pool.buckets.removeAll()
            pool.lruOrder.removeAll()
            pool.totalCount = 0
            return all
        }
        for entry in evicted {
            entry.conn.cancel()
            unregisterShutdownConnection(token: entry.token)
        }
    }

    public nonisolated func stopImmediately() {
        runtimeSnapshot.withLock { $0.stopped = true }
        let (listenersToCancel, connectionsToCancel, countedCount) = shutdownHandles.withLock { state -> (
            [NWListener], [NWConnection], Int
        ) in
            state.stopped = true
            let ls = Array(state.listeners.values)
            let cs = Array(state.connections.values)
            let counted = state.countedClientTokens.count
            state.listeners.removeAll()
            state.connections.removeAll()
            state.countedClientTokens.removeAll()
            return (ls, cs, counted)
        }
        for _ in 0..<countedCount {
            captureStore.decrementActiveConnections()
        }
        drainUpstreamPool()
        for listener in listenersToCancel {
            listener.cancel()
        }
        for conn in connectionsToCancel {
            conn.cancel()
        }
    }

    private nonisolated func registerShutdownListener(_ listener: NWListener) -> UUID {
        let token = UUID()
        let alreadyStopped = shutdownHandles.withLock { state -> Bool in
            if state.stopped { return true }
            state.listeners[token] = listener
            return false
        }
        if alreadyStopped {
            listener.cancel()
        }
        return token
    }

    private nonisolated func unregisterShutdownListener(token: UUID) {
        shutdownHandles.withLock { _ = $0.listeners.removeValue(forKey: token) }
    }

    private nonisolated func registerShutdownConnection(
        _ connection: NWConnection,
        token: UUID,
        isCountedClient: Bool = false
    ) {
        let alreadyStopped = shutdownHandles.withLock { state -> Bool in
            if state.stopped { return true }
            state.connections[token] = connection
            if isCountedClient {
                state.countedClientTokens.insert(token)
            }
            return false
        }
        if isCountedClient && !alreadyStopped {
            captureStore.incrementActiveConnections()
        }
        if alreadyStopped {
            connection.cancel()
        }
    }

    private nonisolated func unregisterShutdownConnection(token: UUID) {
        let wasCounted = shutdownHandles.withLock { state -> Bool in
            _ = state.connections.removeValue(forKey: token)
            return state.countedClientTokens.remove(token) != nil
        }
        if wasCounted {
            captureStore.decrementActiveConnections()
        }
    }

    @discardableResult
    public func start() async throws -> UInt16 {
        if let existing = listener, existing.state == .ready, let port = existing.port?.rawValue {
            return port
        }
        isStopped = false
        runtimeSnapshot.withLock { $0.stopped = false }
        shutdownHandles.withLock { $0.stopped = false }

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = false
        let configuredPort = config.listenPort
        let nwPort: NWEndpoint.Port = configuredPort == 0
            ? .any
            : (NWEndpoint.Port(rawValue: configuredPort) ?? .any)
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: nwPort)

        let newListener = try NWListener(using: params)
        newListener.newConnectionHandler = { [weak self] connection in
            guard let self else {
                connection.cancel()
                return
            }
            guard self.shouldAcceptClientConnection(connection) else {
                connection.cancel()
                return
            }
            Task {
                await self.acceptAdmittedClientConnection(connection)
            }
        }

        if configuredPort != 0 {
            self.boundListenPort = configuredPort
            runtimeSnapshot.withLock { $0.boundListenPort = configuredPort }
        }

        let boundPort = try await Self.startListenerAndWaitPort(
            newListener,
            queue: listenerQueue,
            label: "Listener",
            defaultPort: configuredPort == 0 ? nil : configuredPort,
            onReady: { [weak self] port in
                self?.runtimeSnapshot.withLock { $0.boundListenPort = port }
            }
        )

        if isStopped || Task.isCancelled || shutdownHandles.withLock({ $0.stopped }) {
            newListener.cancel()
            self.boundListenPort = 0
            runtimeSnapshot.withLock { $0.boundListenPort = 0 }
            if Task.isCancelled {
                throw CancellationError()
            }
            throw MITMProxyError.failedToStartListener("Server stopped during startup")
        }
        self.listener = newListener
        self.listenerToken = registerShutdownListener(newListener)
        self.boundListenPort = boundPort
        runtimeSnapshot.withLock { $0.boundListenPort = boundPort }
        return boundPort
    }

    private nonisolated static func startListenerAndWaitPort(
        _ newListener: NWListener,
        queue: DispatchQueue,
        label: String,
        defaultPort: UInt16? = nil,
        onReady: (@Sendable (UInt16) -> Void)? = nil
    ) async throws -> UInt16 {
        struct ListenerWaitState {
            var continuation: CheckedContinuation<UInt16, Error>?
            var started = false
            var cancelled = false
            var settled = false
        }
        let waitState = Mutex(ListenerWaitState())
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                newListener.stateUpdateHandler = { state in
                    let pendingCont = waitState.withLock { s -> CheckedContinuation<UInt16, Error>? in
                        guard !s.settled else { return nil }
                        switch state {
                        case .ready, .failed, .cancelled:
                            s.settled = true
                            let c = s.continuation
                            s.continuation = nil
                            return c
                        default:
                            return nil
                        }
                    }
                    guard let pendingCont else { return }
                    switch state {
                    case .ready:
                        let resolved = newListener.port?.rawValue ?? defaultPort
                        if let port = resolved {
                            onReady?(port)
                            pendingCont.resume(returning: port)
                        } else {
                            newListener.cancel()
                            pendingCont.resume(
                                throwing: MITMProxyError.failedToStartListener("Missing \(label.lowercased()) port")
                            )
                        }
                    case let .failed(error):
                        newListener.cancel()
                        pendingCont.resume(
                            throwing: MITMProxyError.failedToStartListener(error.localizedDescription)
                        )
                    case .cancelled:
                        pendingCont.resume(
                            throwing: MITMProxyError.failedToStartListener("\(label) cancelled")
                        )
                    default:
                        break
                    }
                }
                let abortImmediately = waitState.withLock { s -> Bool in
                    if s.cancelled || Task.isCancelled {
                        s.settled = true
                        return true
                    }
                    s.continuation = continuation
                    return false
                }
                if abortImmediately {
                    newListener.stateUpdateHandler = nil
                    newListener.cancel()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                newListener.start(queue: queue)
                let cancelledAfterStart = waitState.withLock { s -> Bool in
                    s.started = true
                    return s.cancelled
                }
                if cancelledAfterStart {
                    newListener.cancel()
                }
            }
        } onCancel: {
            let result = waitState.withLock { s -> (cont: CheckedContinuation<UInt16, Error>?, shouldCancel: Bool) in
                s.cancelled = true
                let shouldCancel = s.started
                guard !s.settled, let cont = s.continuation else { return (nil, shouldCancel) }
                s.settled = true
                s.continuation = nil
                return (cont, shouldCancel)
            }
            if result.shouldCancel {
                newListener.cancel()
            }
            result.cont?.resume(throwing: CancellationError())
        }
    }

    public func stop() {
        isStopped = true
        runtimeSnapshot.withLock {
            $0.stopped = true
            $0.boundListenPort = 0
            $0.terminatorPorts.removeAll()
        }
        if let listenerToken {
            unregisterShutdownListener(token: listenerToken)
            self.listenerToken = nil
        }
        listener?.cancel()
        listener = nil
        boundListenPort = 0
        for pending in pendingTerminators.values {
            pending.cancel()
        }
        pendingTerminators.removeAll()
        for entry in terminators.values {
            entry.listener.cancel()
            unregisterShutdownListener(token: entry.token)
        }
        terminators.removeAll()
        terminatorOrder.removeAll()
        stopImmediately()
    }

    private nonisolated func shouldAcceptClientConnection(_ connection: NWConnection) -> Bool {
        let snapshot = runtimeSnapshot.withLock { $0 }
        let allowedPIDs = snapshot.allowedClientPIDs
        let listenPort = snapshot.boundListenPort
        guard allowedPIDs != nil || allowedClientBundlePrefixes != nil else {
            return true
        }
        if let allowedPIDs,
           Self.isLoopbackPeerOwnedByAnyPID(
               endpoint: connection.endpoint,
               targetPIDs: allowedPIDs,
               listenPort: listenPort
           ) {
            return true
        }
        if let bundlePrefixes = allowedClientBundlePrefixes,
           let peerPort = Self.extractLoopbackPeerPort(from: connection.endpoint) {
            return admitDynamicPeerNonisolated(
                peerPort: peerPort,
                bundlePrefixes: bundlePrefixes,
                listenPort: listenPort
            )
        }
        return false
    }

    private func acceptAdmittedClientConnection(_ connection: NWConnection) {
        let token = UUID()
        registerShutdownConnection(connection, token: token, isCountedClient: true)
        connection.start(queue: queue)

        Task {
            defer {
                connection.cancel()
                self.unregisterShutdownConnection(token: token)
            }
            await handleProxyClient(connection)
        }
    }

    private static func isProxyAuthorizationValid(
        headers: [(name: String, value: String)],
        requiredToken: String?
    ) -> Bool {
        guard let token = requiredToken, !token.isEmpty else {
            return true
        }
        guard let authHeader = headers.first(where: {
            $0.name.lowercased() == "proxy-authorization"
        })?.value.trimmingCharacters(in: .whitespacesAndNewlines),
        !authHeader.isEmpty else {
            return false
        }
        let tokenData = Data(token.utf8)
        let lower = authHeader.lowercased()
        if lower.hasPrefix("bearer ") {
            let candidate = String(authHeader.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
            return LoopbackPeerIdentity.constantTimeEquals(Data(candidate.utf8), tokenData)
        }
        if lower.hasPrefix("basic ") {
            let b64 = String(authHeader.dropFirst(6)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let decodedData = Data(base64Encoded: b64),
                  let decoded = String(data: decodedData, encoding: .utf8) else {
                return false
            }
            let password: String
            if let colon = decoded.firstIndex(of: ":") {
                password = String(decoded[decoded.index(after: colon)...])
            } else {
                password = decoded
            }
            return LoopbackPeerIdentity.constantTimeEquals(Data(password.utf8), tokenData)
        }
        return false
    }

    private static func extractLoopbackPeerPort(from endpoint: NWEndpoint) -> UInt16? {
        guard case let .hostPort(host, port) = endpoint else { return nil }
        let hostStr: String
        switch host {
        case let .ipv4(addr):
            hostStr = "\(addr)"
        case let .ipv6(addr):
            hostStr = "\(addr)"
        case let .name(name, _):
            hostStr = name
        @unknown default:
            return nil
        }
        guard isLoopbackHost(hostStr) else { return nil }
        let peerPort = port.rawValue
        return peerPort > 0 ? peerPort : nil
    }

    private static func isLoopbackPeerOwnedByAnyPID(
        endpoint: NWEndpoint,
        targetPIDs: Set<pid_t>,
        listenPort: UInt16 = 0
    ) -> Bool {
        guard !targetPIDs.isEmpty else { return false }
        guard let peerPort = extractLoopbackPeerPort(from: endpoint) else { return false }
        for pid in targetPIDs
        where LoopbackPeerIdentity.process(pid, ownsLocalTCPPort: peerPort, connectedToPort: listenPort) {
            return true
        }
        return false
    }

    func admitDynamicPeer(
        peerPort: UInt16,
        bundlePrefixes: [String],
        portOwnerLookup: @Sendable (pid_t, UInt16, UInt16) -> Bool = { pid, peerPort, listenPort in
            LoopbackPeerIdentity.process(pid, ownsLocalTCPPort: peerPort, connectedToPort: listenPort)
        },
        findSameUIDLookup: @Sendable (UInt16, UInt16) -> pid_t? = { peerPort, listenPort in
            LoopbackPeerIdentity.findSameUIDPeerPID(peerPort: peerPort, listenPort: listenPort)
        },
        executablePathLookup: (@Sendable (pid_t) -> String?)? = nil,
        responsiblePIDLookup: @Sendable (pid_t) -> pid_t? = LocalMITMProxyServer.responsiblePID(for:)
    ) -> Bool {
        admitDynamicPeerNonisolated(
            peerPort: peerPort,
            bundlePrefixes: bundlePrefixes,
            listenPort: boundListenPort,
            portOwnerLookup: portOwnerLookup,
            findSameUIDLookup: findSameUIDLookup,
            executablePathLookup: executablePathLookup,
            responsiblePIDLookup: responsiblePIDLookup
        )
    }

    private nonisolated func admitDynamicPeerNonisolated(
        peerPort: UInt16,
        bundlePrefixes: [String],
        listenPort: UInt16,
        portOwnerLookup: @Sendable (pid_t, UInt16, UInt16) -> Bool = { pid, peerPort, listenPort in
            LoopbackPeerIdentity.process(pid, ownsLocalTCPPort: peerPort, connectedToPort: listenPort)
        },
        findSameUIDLookup: @Sendable (UInt16, UInt16) -> pid_t? = { peerPort, listenPort in
            LoopbackPeerIdentity.findSameUIDPeerPID(peerPort: peerPort, listenPort: listenPort)
        },
        executablePathLookup: (@Sendable (pid_t) -> String?)? = nil,
        responsiblePIDLookup: @Sendable (pid_t) -> pid_t? = LocalMITMProxyServer.responsiblePID(for:)
    ) -> Bool {
        func resolveExecInfo(_ pid: pid_t) -> CachedPIDExecInfo? {
            if let lookup = executablePathLookup {
                return lookup(pid).map(Self.makeCachedExecInfo(from:))
            }
            return self.cachedExecutableInfo(for: pid)
        }
        func checkAdmit(_ info: CachedPIDExecInfo, _ peerPID: pid_t) -> Bool {
            if bundlePrefixes.contains(where: {
                info.standardizedPath.hasPrefix($0) || info.resolvedPath.hasPrefix($0)
            }) {
                return true
            }
            if info.isAppleHelper,
               let respPID = responsiblePIDLookup(peerPID),
               respPID > 0,
               let respInfo = resolveExecInfo(respPID),
               bundlePrefixes.contains(where: {
                   respInfo.standardizedPath.hasPrefix($0) || respInfo.resolvedPath.hasPrefix($0)
               }) {
                return true
            }
            return false
        }

        let cachedCandidates = cachedDynamicHelperPIDs.withLock { $0 }
        for (idx, cachedPID) in cachedCandidates.enumerated()
        where portOwnerLookup(cachedPID, peerPort, listenPort) {
            if let info = resolveExecInfo(cachedPID), checkAdmit(info, cachedPID) {
                if idx > 0 {
                    cachedDynamicHelperPIDs.withLock { list in
                        if let pos = list.firstIndex(of: cachedPID), pos > 0 {
                            list.remove(at: pos)
                            list.insert(cachedPID, at: 0)
                        }
                    }
                }
                return true
            }
            cachedDynamicHelperPIDs.withLock { list in
                list.removeAll { $0 == cachedPID }
            }
            return false
        }
        guard let peerPID = findSameUIDLookup(peerPort, listenPort),
              let info = resolveExecInfo(peerPID),
              checkAdmit(info, peerPID) else {
            return false
        }
        if info.isAppleHelper {
            cachedDynamicHelperPIDs.withLock { list in
                list.removeAll { $0 == peerPID }
                list.insert(peerPID, at: 0)
                if list.count > maxCachedDynamicHelperPIDs {
                    list.removeLast(list.count - maxCachedDynamicHelperPIDs)
                }
            }
        }
        return true
    }

    var currentCachedDynamicHelperPIDs: [pid_t] {
        cachedDynamicHelperPIDs.withLock { $0 }
    }

    private typealias ResponsibilityLookupFn = @convention(c) (pid_t) -> pid_t

    private static let responsibilityLookup: ResponsibilityLookupFn? = {
        let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
        guard let sym = Darwin.dlsym(rtldDefault, "responsibility_get_pid_responsible_for_pid") else {
            return nil
        }
        return unsafeBitCast(sym, to: ResponsibilityLookupFn.self)
    }()

    static func responsiblePID(for pid: pid_t) -> pid_t? {
        guard let fn = responsibilityLookup else { return nil }
        let responsible = fn(pid)
        return responsible > 0 ? responsible : nil
    }

    private static func normalizedPaths(for execPath: String) -> (standardized: String, resolved: String) {
        (
            URL(fileURLWithPath: execPath).standardizedFileURL.path,
            URL(fileURLWithPath: execPath).resolvingSymlinksInPath().standardizedFileURL.path
        )
    }

    private static func makeCachedExecInfo(from execPath: String) -> CachedPIDExecInfo {
        let (standardized, resolved) = normalizedPaths(for: execPath)
        let isAppleHelper = [standardized, resolved].contains { path in
            (path.hasPrefix("/System/") && path.hasSuffix("/com.apple.WebKit.Networking"))
                || path == "/usr/libexec/nsurlsessiond"
        }
        return CachedPIDExecInfo(
            execPath: execPath,
            standardizedPath: standardized,
            resolvedPath: resolved,
            isAppleHelper: isAppleHelper
        )
    }

    static func isAppleSystemNetworkHelperPath(_ execPath: String) -> Bool {
        makeCachedExecInfo(from: execPath).isAppleHelper
    }

    static func executablePathMatchesBundlePrefixes(_ execPath: String, prefixes: [String]) -> Bool {
        let (standardizedExec, resolvedExec) = normalizedPaths(for: execPath)
        return prefixes.contains(where: {
            standardizedExec.hasPrefix($0) || resolvedExec.hasPrefix($0)
        })
    }

    static func shouldAdmitDynamicPeer(
        peerPID: pid_t,
        bundlePrefixes: [String],
        executablePathLookup: (pid_t) -> String? = { LoopbackPeerIdentity.executablePath(for: $0) },
        responsiblePIDLookup: (pid_t) -> pid_t? = responsiblePID(for:)
    ) -> Bool {
        guard let execPath = executablePathLookup(peerPID) else { return false }
        if executablePathMatchesBundlePrefixes(execPath, prefixes: bundlePrefixes) {
            return true
        }
        if isAppleSystemNetworkHelperPath(execPath),
           let respPID = responsiblePIDLookup(peerPID),
           respPID > 0,
           let respExecPath = executablePathLookup(respPID),
           executablePathMatchesBundlePrefixes(respExecPath, prefixes: bundlePrefixes) {
            return true
        }
        return false
    }

    private nonisolated func cachedExecutableInfo(for pid: pid_t) -> CachedPIDExecInfo? {
        let bsd = LoopbackPeerIdentity.bsdInfo(for: pid)
        let pidKey: PIDIdentityKey? = bsd.map {
            PIDIdentityKey(pid: pid, startSec: $0.pbi_start_tvsec, startUSec: $0.pbi_start_tvusec)
        }
        if let pidKey, let hit = pidExecCache.withLock({ $0[pidKey] }) {
            return hit
        }
        guard let execPath = LoopbackPeerIdentity.executablePath(for: pid) else { return nil }
        let info = Self.makeCachedExecInfo(from: execPath)
        if let pidKey {
            pidExecCache.withLock { cache in
                if cache.count >= 256, let victim = cache.keys.first {
                    cache.removeValue(forKey: victim)
                }
                cache[pidKey] = info
            }
        }
        return info
    }

    private nonisolated func isBlockedLoopbackOrSelfTarget(
        host: String,
        port: Int,
        snapshot: RuntimeSnapshot
    ) -> String? {
        guard port > 0, port <= 65_535 else { return nil }
        let lowerHost = host.lowercased()
        let resolvedHost = snapshot.config.hostOverrides[lowerHost] ?? host
        let isHostLoopback = Self.isLoopbackHost(host)
        let isResolvedLoopback = Self.isLoopbackHost(resolvedHost)
        if isHostLoopback || isResolvedLoopback {
            let targetPort = UInt16(port)
            if snapshot.boundListenPort > 0 && targetPort == snapshot.boundListenPort {
                return "Blocked self-proxy loop"
            }
            if snapshot.terminatorPorts.contains(targetPort) {
                return "Blocked self-proxy loop"
            }
        }
        if snapshot.config.blockLoopbackTargets && snapshot.config.hostOverrides[lowerHost] == nil {
            if Self.isBlockedSSRFTargetIP(host) || Self.isBlockedSSRFTargetIP(resolvedHost) {
                return "Blocked loopback or private SSRF destination"
            }
        }
        return nil
    }

    private nonisolated func handleProxyClient(_ connection: NWConnection) async {
        let stream = BufferedConnection(connection: connection)
        let connectStart = ContinuousClock.now
        var activeConnectTarget: (host: String, port: Int)?
        do {
            while !Task.isCancelled {
                guard let headerData = try await stream.readHeaderBlock(),
                      let req = Self.parseHTTPRequestHead(headerData) else {
                    return
                }
                let snapshot = runtimeSnapshot.withLock { $0 }

                if !Self.isProxyAuthorizationValid(
                    headers: req.headers,
                    requiredToken: snapshot.config.requiredProxyAuthToken
                ) {
                    let resp = Data(
                        (
                            "HTTP/1.1 407 Proxy Authentication Required\r\n" +
                            "Proxy-Authenticate: Basic realm=\"MacOver\"\r\n" +
                            "Content-Length: 0\r\n" +
                            "Connection: close\r\n\r\n"
                        ).utf8
                    )
                    try? await stream.writeAll(resp)
                    return
                }

                if Self.hasDuplicateHostHeaders(req.headers) {
                    try? await stream.writeAll(
                        Self.simpleResponse(code: 400, reason: "Bad Request", body: "Duplicate Host header")
                    )
                    return
                }

                if req.method.uppercased() == "CONNECT" {
                    let (host, port) = Self.parseHostPort(req.target, defaultPort: 443)
                    guard !host.isEmpty, port > 0, port <= 65_535 else {
                        let resp = Self.simpleResponse(code: 400, reason: "Bad Request", body: "Invalid CONNECT target")
                        try? await stream.writeAll(resp)
                        return
                    }
                    if let blockReason = isBlockedLoopbackOrSelfTarget(host: host, port: port, snapshot: snapshot) {
                        let resp = Self.simpleResponse(
                            code: 403,
                            reason: "Forbidden",
                            body: blockReason
                        )
                        try? await stream.writeAll(resp)
                        let authorityHost = Self.formatAuthorityHost(host)
                        captureStore.append(MITMCaptureEntry(
                            bundleID: snapshot.config.bundleID,
                            method: "CONNECT",
                            scheme: "https",
                            host: host,
                            port: port,
                            path: "/",
                            urlString: "https://\(authorityHost):\(port)/",
                            statusCode: 403,
                            durationMs: Self.elapsedMs(since: connectStart),
                            disposition: .blocked,
                            errorDescription: blockReason
                        ))
                        return
                    }
                    activeConnectTarget = (host, port)
                    let mitmScope = snapshot.ruleEngine.evaluateMITMScope(
                        host: host,
                        urlString: nil,
                        mitmAllHosts: snapshot.config.mitmAllHosts,
                        legacyPatterns: snapshot.config.mitmHostPatterns
                    )
                    if mitmScope.decrypt {
                        try await handleCONNECTMITM(
                            host: host,
                            port: port,
                            clientStream: stream
                        )
                    } else {
                        try await handleCONNECTTunnel(
                            host: host,
                            port: port,
                            clientStream: stream,
                            snapshot: snapshot
                        )
                    }
                    return
                }

                if Self.shouldSend100Continue(headers: req.headerMap) {
                    try await stream.writeAll(Data("HTTP/1.1 100 Continue\r\n\r\n".utf8))
                }
                let keepAlive = await handlePlainHTTPRequest(req, clientStream: stream, snapshot: snapshot)
                if !keepAlive {
                    return
                }
            }
        } catch {
            if let target = activeConnectTarget {
                let bundleID = runtimeSnapshot.withLock { $0.config.bundleID }
                let portSuffix = target.port == 443 ? "" : ":\(target.port)"
                let authorityHost = Self.formatAuthorityHost(target.host)
                let errMsg = error.localizedDescription
                try? await stream.writeAll(Self.simpleResponse(code: 502, reason: "Bad Gateway", body: errMsg))
                captureStore.append(MITMCaptureEntry(
                    bundleID: bundleID,
                    method: "CONNECT",
                    scheme: "https",
                    host: target.host,
                    port: target.port,
                    path: "/",
                    urlString: "https://\(authorityHost)\(portSuffix)/",
                    statusCode: 502,
                    durationMs: Self.elapsedMs(since: connectStart),
                    disposition: .error,
                    errorDescription: errMsg
                ))
            }
        }
    }

    private nonisolated func handleCONNECTTunnel(
        host: String,
        port: Int,
        clientStream: BufferedConnection,
        snapshot: RuntimeSnapshot
    ) async throws {
        let start = ContinuousClock.now
        let currentConfig = snapshot.config
        let authorityHost = Self.formatAuthorityHost(host)
        let fullURL = "https://\(authorityHost)\(port == 443 ? "" : ":\(port)")/"
        if currentConfig.enableNetworkRules {
            let attr = snapshot.ruleEngine.evaluateHostForTunnelWithAttribution(host: host)
            if case .block = attr.decision {
                let forbidden = Self.simpleResponse(code: 403, reason: "Forbidden", body: "Blocked by MacOver")
                try await clientStream.writeAll(forbidden)
                captureStore.append(MITMCaptureEntry(
                    bundleID: currentConfig.bundleID,
                    method: "CONNECT",
                    scheme: "https",
                    host: host,
                    port: port,
                    path: "/",
                    urlString: fullURL,
                    statusCode: 403,
                    durationMs: Self.elapsedMs(since: start),
                    disposition: .blocked,
                    matchedRule: attr.matchedRule,
                    matchedRuleIndex: attr.matchedRuleIndex
                ))
                return
            }
        }

        let connectHost = currentConfig.hostOverrides[host.lowercased()] ?? host
        let upstream = try await connectUpstream(UpstreamConnectConfig(
            targetHost: host,
            connectHost: connectHost,
            port: UInt16(clamping: port),
            defaultPort: .http,
            params: .tcp,
            allowInternalTerminator: false
        ), snapshot: snapshot)
        let upstreamToken = UUID()
        registerShutdownConnection(upstream, token: upstreamToken)
        defer {
            upstream.cancel()
            unregisterShutdownConnection(token: upstreamToken)
        }

        try await clientStream.writeAll(Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8))
        captureStore.append(MITMCaptureEntry(
            bundleID: currentConfig.bundleID,
            method: "CONNECT",
            scheme: "https",
            host: host,
            port: port,
            path: "/",
            urlString: fullURL,
            statusCode: 200,
            durationMs: Self.elapsedMs(since: start),
            disposition: .tunnel
        ))

        let initialClientData = await clientStream.drainRemainder()
        await Self.pumpBidirectional(
            client: clientStream.connection,
            upstream: upstream,
            initialUpstreamBytes: initialClientData,
            byteStore: captureStore
        )
    }

    private func handleCONNECTMITM(
        host: String,
        port: Int,
        clientStream: BufferedConnection
    ) async throws {
        let cacheKey = "\(host.lowercased()):\(port)"
        let terminatorPort = try await getOrCreateTerminator(host: host, upstreamPort: port)
        activeTerminatorHandshakes[cacheKey, default: 0] += 1
        let snapshot = runtimeSnapshot.withLock { $0 }
        let bridgeConn: NWConnection
        do {
            bridgeConn = try await connectUpstream(UpstreamConnectConfig(
                targetHost: "127.0.0.1",
                connectHost: "127.0.0.1",
                port: terminatorPort,
                defaultPort: .http,
                params: .tcp,
                allowInternalTerminator: true
            ), snapshot: snapshot)
        } catch {
            releaseTerminatorHandshake(cacheKey: cacheKey)
            throw error
        }
        releaseTerminatorHandshake(cacheKey: cacheKey)
        let bridgeToken = UUID()
        registerShutdownConnection(bridgeConn, token: bridgeToken)
        let bridgePortKey: UInt32? = bridgeConn.currentPath?.localEndpoint.flatMap {
            Self.extractLoopbackPeerPort(from: $0)
        }.map { (UInt32($0) << 16) | UInt32(terminatorPort) }
        defer {
            if let bridgePortKey {
                internalBridgePorts.withLock { _ = $0.remove(bridgePortKey) }
            }
            bridgeConn.cancel()
            unregisterShutdownConnection(token: bridgeToken)
        }

        try await clientStream.writeAll(Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8))
        let initialClientData = await clientStream.drainRemainder()
        await Self.pumpBidirectional(
            client: clientStream.connection,
            upstream: bridgeConn,
            initialUpstreamBytes: initialClientData
        )
    }

    private func releaseTerminatorHandshake(cacheKey: String) {
        let next = (activeTerminatorHandshakes[cacheKey] ?? 1) - 1
        if next <= 0 {
            activeTerminatorHandshakes.removeValue(forKey: cacheKey)
        } else {
            activeTerminatorHandshakes[cacheKey] = next
        }
    }

    private func getOrCreateTerminator(host: String, upstreamPort: Int) async throws -> UInt16 {
        let cacheKey = "\(host.lowercased()):\(upstreamPort)"
        if isStopped {
            throw MITMProxyError.failedToStartListener("Server stopped")
        }
        if let existing = terminators[cacheKey] {
            return existing.port
        }
        if let pendingTask = pendingTerminators[cacheKey] {
            return try await pendingTask.value
        }

        let issuerSnapshot = self.leafIssuer
        let task = Task<UInt16, Error> {
            let nwIdentity = try issuerSnapshot.makeSecIdentity(for: host)
            let tlsOptions = NWProtocolTLS.Options()
            sec_protocol_options_set_local_identity(tlsOptions.securityProtocolOptions, nwIdentity)
            sec_protocol_options_add_tls_application_protocol(tlsOptions.securityProtocolOptions, "http/1.1")

            let params = NWParameters(tls: tlsOptions, tcp: .init())
            params.allowLocalEndpointReuse = false
            params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)

            let selfPID = getpid()
            let boundTerminatorPort = Mutex<UInt16>(0)
            let termListener = try NWListener(using: params)
            termListener.newConnectionHandler = { [weak server = self] tlsConn in
                guard let server else {
                    tlsConn.cancel()
                    return
                }
                let termPort = boundTerminatorPort.withLock { $0 }
                var admitted = false
                if let peerPort = Self.extractLoopbackPeerPort(from: tlsConn.endpoint) {
                    if termPort > 0 {
                        let key = (UInt32(peerPort) << 16) | UInt32(termPort)
                        admitted = server.internalBridgePorts.withLock { $0.contains(key) }
                    }
                    if !admitted {
                        admitted = Self.isLoopbackPeerOwnedByAnyPID(
                            endpoint: tlsConn.endpoint,
                            targetPIDs: [selfPID],
                            listenPort: termPort
                        )
                    }
                }
                guard admitted else {
                    tlsConn.cancel()
                    return
                }
                server.handleDecryptedHTTPSConnection(tlsConn, targetHost: host, targetPort: upstreamPort)
            }

            let boundPort = try await Self.startListenerAndWaitPort(
                termListener,
                queue: self.queue,
                label: "Terminator",
                onReady: { port in
                    boundTerminatorPort.withLock { $0 = port }
                }
            )

            return try registerTerminator(termListener, port: boundPort, cacheKey: cacheKey)
        }
        pendingTerminators[cacheKey] = task
        defer { pendingTerminators.removeValue(forKey: cacheKey) }
        let port = try await task.value
        if isStopped {
            throw MITMProxyError.failedToStartListener("Server stopped")
        }
        return port
    }

    private func registerTerminator(_ termListener: NWListener, port: UInt16, cacheKey: String) throws -> UInt16 {
        if isStopped || Task.isCancelled {
            termListener.cancel()
            throw CancellationError()
        }
        if let existing = terminators[cacheKey] {
            termListener.cancel()
            return existing.port
        }
        let token = registerShutdownListener(termListener)
        terminators[cacheKey] = (port, termListener, token)
        terminatorOrder.append(cacheKey)
        while terminatorOrder.count > maxTerminators {
            guard let evictIdx = terminatorOrder.firstIndex(where: {
                (activeTerminatorHandshakes[$0] ?? 0) == 0
            }) else {
                break
            }
            let evicted = terminatorOrder.remove(at: evictIdx)
            if let entry = terminators.removeValue(forKey: evicted) {
                entry.listener.cancel()
                unregisterShutdownListener(token: entry.token)
            }
        }
        let portSet = Set(terminators.values.map(\.port))
        runtimeSnapshot.withLock { $0.terminatorPorts = portSet }
        return port
    }

    private nonisolated func handleDecryptedHTTPSConnection(
        _ connection: NWConnection,
        targetHost: String,
        targetPort: Int
    ) {
        let token = UUID()
        registerShutdownConnection(connection, token: token)
        let bundleID = runtimeSnapshot.withLock { $0.config.bundleID }
        let store = captureStore
        let didReceiveRequest = Mutex(false)
        let loggedHandshakeError = Mutex(false)
        let logTLSErrorIfNeeded: @Sendable (String) -> Void = { description in
            let shouldLog = !didReceiveRequest.withLock { $0 } &&
                loggedHandshakeError.withLock { already -> Bool in
                    guard !already else { return false }
                    already = true
                    return true
                }
            if shouldLog {
                let portSuffix = targetPort == 443 ? "" : ":\(targetPort)"
                let authorityHost = Self.formatAuthorityHost(targetHost)
                store.append(MITMCaptureEntry(
                    bundleID: bundleID,
                    method: "TLS",
                    scheme: "https",
                    host: targetHost,
                    port: targetPort,
                    path: "/",
                    urlString: "https://\(authorityHost)\(portSuffix)/",
                    statusCode: nil,
                    durationMs: 0,
                    disposition: .error,
                    errorDescription: description
                ))
            }
        }
        connection.stateUpdateHandler = { state in
            switch state {
            case let .failed(error):
                logTLSErrorIfNeeded(error.localizedDescription)
            case let .waiting(error):
                // Accepted server connections do not recover from .waiting; log and tear down.
                logTLSErrorIfNeeded(error.localizedDescription)
                connection.cancel()
            default:
                break
            }
        }
        connection.start(queue: queue)

        Task {
            defer {
                logTLSErrorIfNeeded("TLS handshake aborted before HTTP request")
                connection.cancel()
                self.unregisterShutdownConnection(token: token)
            }
            let stream = BufferedConnection(connection: connection)
            while !Task.isCancelled {
                do {
                    guard let headerData = try await stream.readHeaderBlock(),
                          let head = Self.parseHTTPRequestHead(headerData) else {
                        logTLSErrorIfNeeded("TLS connection closed before HTTP request")
                        break
                    }
                    didReceiveRequest.withLock { $0 = true }
                    if Self.hasDuplicateHostHeaders(head.headers) {
                        try? await stream.writeAll(
                            Self.simpleResponse(code: 400, reason: "Bad Request", body: "Duplicate Host header")
                        )
                        break
                    }
                    if Self.shouldSend100Continue(headers: head.headerMap) {
                        try await stream.writeAll(Data("HTTP/1.1 100 Continue\r\n\r\n".utf8))
                    }
                    let snapshot = runtimeSnapshot.withLock { $0 }
                    let keepAlive = await forwardSingleRequest(
                        head,
                        target: ForwardTarget(
                            scheme: "https",
                            host: targetHost,
                            port: targetPort,
                            useTLS: true,
                            dispositionOnSuccess: .decrypted
                        ),
                        clientStream: stream,
                        snapshot: snapshot
                    )
                    if !keepAlive { break }
                } catch {
                    logTLSErrorIfNeeded(error.localizedDescription)
                    break
                }
            }
        }
    }

    @discardableResult
    private nonisolated func handlePlainHTTPRequest(
        _ req: ParsedHTTPRequestHead,
        clientStream: BufferedConnection,
        snapshot: RuntimeSnapshot
    ) async -> Bool {
        let parsed = Self.resolvePlainHTTPTarget(req.target, headers: req.headerMap)
        if parsed.host.isEmpty || parsed.port <= 0 || parsed.port > 65_535 {
            try? await clientStream.writeAll(
                Self.simpleResponse(code: 400, reason: "Bad Request", body: "Invalid HTTP target host")
            )
            return false
        }
        if let rawHostHeader = req.headers.first(where: { $0.name.lowercased() == "host" })?.value {
            let (headerHost, headerPort) = Self.parseHostPort(rawHostHeader, defaultPort: parsed.port)
            let cleanHeaderHost = Self.stripBrackets(headerHost).lowercased()
            let cleanTargetHost = Self.stripBrackets(parsed.host).lowercased()
            if !cleanHeaderHost.isEmpty && (cleanHeaderHost != cleanTargetHost || headerPort != parsed.port) {
                try? await clientStream.writeAll(
                    Self.simpleResponse(
                        code: 400,
                        reason: "Bad Request",
                        body: "Mismatched Host header '\(cleanHeaderHost):\(headerPort)' for target"
                    )
                )
                return false
            }
        }
        let useTLS = parsed.scheme == "https"
        if let blockReason = isBlockedLoopbackOrSelfTarget(host: parsed.host, port: parsed.port, snapshot: snapshot) {
            try? await clientStream.writeAll(
                Self.simpleResponse(code: 403, reason: "Forbidden", body: blockReason)
            )
            let authorityHost = Self.formatAuthorityHost(parsed.host)
            captureStore.append(MITMCaptureEntry(
                bundleID: snapshot.config.bundleID,
                method: req.method,
                scheme: parsed.scheme,
                host: parsed.host,
                port: parsed.port,
                path: parsed.path,
                urlString: "\(parsed.scheme)://\(authorityHost):\(parsed.port)\(parsed.path)",
                requestHeaders: req.headerMap,
                statusCode: 403,
                durationMs: 0,
                disposition: .blocked,
                errorDescription: blockReason
            ))
            return false
        }
        return await forwardSingleRequest(
            ParsedHTTPRequestHead(
                method: req.method,
                target: parsed.path,
                version: req.version,
                headers: req.headers,
                headerMap: req.headerMap
            ),
            target: ForwardTarget(
                scheme: parsed.scheme,
                host: parsed.host,
                port: parsed.port,
                useTLS: useTLS,
                dispositionOnSuccess: .forwarded
            ),
            clientStream: clientStream,
            snapshot: snapshot
        )
    }

    private struct ForwardTarget {
        let scheme: String
        let host: String
        let port: Int
        let useTLS: Bool
        let dispositionOnSuccess: TrafficDisposition
    }

    private struct RequestCaptureContext: Sendable {
        let bundleID: String
        let method: String
        let scheme: String
        var host: String
        var port: Int
        var path: String
        let urlString: String
        let clockStart: ContinuousClock.Instant
        let captureBodies: Bool

        func append(to store: TrafficCaptureStore, _ outcome: CaptureOutcome) {
            store.append(MITMCaptureEntry(
                id: outcome.id,
                bundleID: bundleID,
                method: method,
                scheme: scheme,
                host: host,
                port: port,
                path: path,
                urlString: urlString,
                requestHeaders: outcome.requestHeaders,
                requestBody: outcome.requestBody,
                requestBodyTruncated: outcome.requestBodyTruncated,
                statusCode: outcome.statusCode,
                responseHeaders: outcome.responseHeaders,
                responseBody: outcome.responseBody,
                responseBodyTruncated: outcome.responseBodyTruncated,
                durationMs: LocalMITMProxyServer.elapsedMs(since: clockStart),
                disposition: outcome.disposition,
                errorDescription: outcome.errorDescription,
                matchedRule: outcome.matchedRule,
                matchedRuleIndex: outcome.matchedRuleIndex,
                appliedMutations: outcome.appliedMutations,
                originalRequestHeaders: outcome.originalRequestHeaders,
                originalRequestBody: outcome.originalRequestBody,
                originalResponseHeaders: outcome.originalResponseHeaders,
                originalResponseBody: outcome.originalResponseBody,
                isWebSocket: outcome.isWebSocket
            ))
        }
    }

    private struct CaptureOutcome: Sendable {
        var id: UUID = UUID()
        var requestHeaders: [String: String] = [:]
        var requestBody: Data?
        var requestBodyTruncated = false
        var statusCode: Int?
        var responseHeaders: [String: String] = [:]
        var responseBody: Data?
        var responseBodyTruncated = false
        var disposition: TrafficDisposition
        var matchedRule: String?
        var matchedRuleIndex: Int?
        var errorDescription: String?
        var appliedMutations: [MITMMutationRecord] = []
        var originalRequestHeaders: [String: String]?
        var originalRequestBody: Data?
        var originalResponseHeaders: [String: String]?
        var originalResponseBody: Data?
        var isWebSocket = false
    }

    private struct SyntheticShortCircuit {
        let statusCode: Int
        let reasonPhrase: String
        let headers: [(name: String, value: String)]
        let body: Data
        let responseHeadersMap: [String: String]
        let logResponseBody: Data?
        let disposition: TrafficDisposition
        var matchedRule: String?
        var matchedRuleIndex: Int?
        var appliedMutations: [MITMMutationRecord] = []
    }

    private struct RejectRequestSpec {
        let statusCode: Int
        let reason: String
        let message: String
        let mutations: [MITMMutationRecord]
        let overrideHost: String?
        let overridePort: Int?
        let overridePath: String?

        init(
            statusCode: Int,
            reason: String,
            message: String,
            mutations: [MITMMutationRecord] = [],
            overrideHost: String? = nil,
            overridePort: Int? = nil,
            overridePath: String? = nil
        ) {
            self.statusCode = statusCode
            self.reason = reason
            self.message = message
            self.mutations = mutations
            self.overrideHost = overrideHost
            self.overridePort = overridePort
            self.overridePath = overridePath
        }
    }

    private struct BufferedResponseContext {
        let reqMethod: String
        let respHead: ParsedHTTPResponseHead
        let matchedRules: [NetworkRewriteRule]
        let rewriteEngine: NetworkRewriteEngine
        let captureBodies: Bool
        let captureLimit: Int
        let clientKeepAlive: Bool
    }

    @discardableResult
    private nonisolated func finishSyntheticShortCircuit(
        _ spec: SyntheticShortCircuit,
        req: ParsedHTTPRequestHead,
        framing: HTTPBodyFraming,
        captureCtx: RequestCaptureContext,
        clientStream: BufferedConnection
    ) async -> Bool {
        let limit = captureCtx.captureBodies ? captureStore.maxBodyBytes : 0
        let capturedReq = await Self.drainRequestBodyBestEffort(framing: framing, stream: clientStream, limit: limit)
        let canReuse = Self.canReuseAfterSyntheticResponse(
            clientKeepAlive: Self.shouldKeepAlive(version: req.version, headers: req.headers),
            framing: framing,
            drainedSuccessfully: capturedReq != nil
        )
        let rawResp = Self.serializeSyntheticResponse(
            statusCode: spec.statusCode,
            reasonPhrase: spec.reasonPhrase,
            headers: spec.headers,
            body: spec.body,
            method: req.method,
            keepAlive: canReuse
        )
        let reqEstBytes = req.method.utf8.count + captureCtx.urlString.utf8.count + (capturedReq?.totalBytes ?? 0)
        captureStore.recordTxBytes(UInt64(reqEstBytes))
        captureStore.recordRxBytes(UInt64(rawResp.count))
        try? await clientStream.writeAll(rawResp)
        captureCtx.append(to: captureStore, CaptureOutcome(
            requestHeaders: req.headerMap,
            requestBody: captureCtx.captureBodies ? (capturedReq?.data ?? Data()) : nil,
            requestBodyTruncated: capturedReq?.truncated ?? false,
            statusCode: spec.statusCode,
            responseHeaders: spec.responseHeadersMap,
            responseBody: captureCtx.captureBodies ? spec.logResponseBody : nil,
            disposition: spec.disposition,
            matchedRule: spec.matchedRule,
            matchedRuleIndex: spec.matchedRuleIndex,
            appliedMutations: spec.appliedMutations
        ))
        return canReuse
    }

    @discardableResult
    private nonisolated func rejectAndLogRequest(
        _ spec: RejectRequestSpec,
        req: ParsedHTTPRequestHead,
        framing: HTTPBodyFraming,
        captureCtx: RequestCaptureContext,
        clientStream: BufferedConnection
    ) async -> Bool {
        let limit = captureCtx.captureBodies ? captureStore.maxBodyBytes : 0
        let capturedReq = await Self.drainRequestBodyBestEffort(framing: framing, stream: clientStream, limit: limit)
        try? await clientStream.writeAll(
            Self.simpleResponse(code: spec.statusCode, reason: spec.reason, body: spec.message)
        )
        var effectiveCtx = captureCtx
        if let h = spec.overrideHost { effectiveCtx.host = h }
        if let p = spec.overridePort { effectiveCtx.port = p }
        if let path = spec.overridePath { effectiveCtx.path = path }
        effectiveCtx.append(to: captureStore, CaptureOutcome(
            requestHeaders: req.headerMap,
            requestBody: effectiveCtx.captureBodies ? capturedReq?.data : nil,
            requestBodyTruncated: capturedReq?.truncated ?? false,
            statusCode: spec.statusCode,
            disposition: .blocked,
            errorDescription: spec.message,
            appliedMutations: spec.mutations
        ))
        return false
    }

    private nonisolated static func applyRequestBodyMutations(
        rawData: Data,
        applyRewrite: Bool,
        headers: inout [(name: String, value: String)],
        headerMap: inout [String: String],
        ctx: (engine: NetworkRewriteEngine, rules: [NetworkRewriteRule], mutations: [MITMMutationRecord])
    ) -> (body: Data, modified: Bool, mutations: [MITMMutationRecord]) {
        var mutations = ctx.mutations
        guard applyRewrite else {
            return (rawData, false, mutations)
        }
        let bodyOut = ctx.engine.applyRequestBodyMutations(rawBody: rawData, headers: headers, rules: ctx.rules)
        headers = bodyOut.headers
        if bodyOut.modified {
            headerMap = NetworkRewriteEngine.headerMap(from: headers)
        }
        mutations.append(contentsOf: bodyOut.mutations)
        return (bodyOut.body, bodyOut.modified, mutations)
    }

    private final class SendableBoolBox: @unchecked Sendable {
        private let state = Mutex(false)
        func markTrue() { state.withLock { $0 = true } }
        var isTrue: Bool { state.withLock { $0 } }
    }

    private nonisolated func readFinalResponseHead(
        from stream: BufferedConnection,
        method: String,
        clientStream: BufferedConnection,
        onEmptyMessage: String,
        onInterimWritten: (@Sendable () -> Void)? = nil
    ) async throws -> ParsedHTTPResponseHead {
        while true {
            guard let respHeadData = try await stream.readHeaderBlock(),
                  let parsed = Self.parseHTTPResponseHead(respHeadData) else {
                throw MITMProxyError.upstreamConnectionFailed(onEmptyMessage)
            }
            if (100..<200).contains(parsed.statusCode) && parsed.statusCode != 101 {
                if parsed.statusCode != 100 {
                    let interimWire = Self.serializeResponseHeadForClient(parsed, method: method, framing: .none)
                    captureStore.recordRxBytes(UInt64(interimWire.count))
                    onInterimWritten?()
                    try await clientStream.writeAll(interimWire)
                }
                continue
            }
            return parsed
        }
    }

    private nonisolated static func rewriteResponseHeaderOnly(
        _ respHead: ParsedHTTPResponseHead,
        matchedRules: [NetworkRewriteRule],
        engine: NetworkRewriteEngine,
        allMutations: inout [MITMMutationRecord],
        origRespHeaders: inout [String: String]?
    ) -> ParsedHTTPResponseHead {
        let out = engine.applyResponseMutations(matchedRules: matchedRules, headers: respHead.headers, rawBody: nil)
        guard out.headersModified else { return respHead }
        origRespHeaders = respHead.headerMap
        allMutations.append(contentsOf: out.mutations)
        return ParsedHTTPResponseHead(
            statusCode: respHead.statusCode,
            reasonPhrase: respHead.reasonPhrase,
            version: respHead.version,
            headers: out.headers,
            headerMap: NetworkRewriteEngine.headerMap(from: out.headers)
        )
    }

    private nonisolated func writeBufferedRewrittenResponse(
        rawData: Data,
        rewriteBody: Bool,
        ctx: BufferedResponseContext,
        clientStream: BufferedConnection,
        onBeforeWriteHead: @Sendable () -> Void
    ) async throws -> (
        head: ParsedHTTPResponseHead,
        framing: HTTPBodyFraming,
        bodyForLog: Data?,
        addedMutations: [MITMMutationRecord],
        origRespHeaders: [String: String]?,
        origRespBody: Data?
    ) {
        var bodyToSend = rawData
        var finalHead = ctx.respHead
        var addedMutations: [MITMMutationRecord] = []
        var origHeaders: [String: String]?
        var origBody: Data?
        if rewriteBody {
            let out = ctx.rewriteEngine.applyResponseMutations(
                matchedRules: ctx.matchedRules,
                headers: ctx.respHead.headers,
                rawBody: rawData
            )
            if out.headersModified || out.bodyModified {
                addedMutations = out.mutations
                if out.headersModified { origHeaders = ctx.respHead.headerMap }
                if out.bodyModified, let updatedBody = out.body {
                    origBody = ctx.captureBodies ? rawData : nil
                    bodyToSend = updatedBody
                }
                finalHead = ParsedHTTPResponseHead(
                    statusCode: ctx.respHead.statusCode,
                    reasonPhrase: ctx.respHead.reasonPhrase,
                    version: ctx.respHead.version,
                    headers: out.headers,
                    headerMap: out.headersModified
                        ? NetworkRewriteEngine.headerMap(from: out.headers)
                        : ctx.respHead.headerMap
                )
            }
        }
        let finalFraming: HTTPBodyFraming = .contentLength(bodyToSend.count)
        let wireHead = Self.serializeResponseHeadForClient(
            finalHead,
            method: ctx.reqMethod,
            framing: finalFraming,
            clientKeepAlive: ctx.clientKeepAlive
        )
        var combined = wireHead
        combined.append(bodyToSend)
        onBeforeWriteHead()
        captureStore.recordRxBytes(UInt64(combined.count))
        try await clientStream.writeAll(combined)
        return (
            finalHead,
            finalFraming,
            ctx.captureBodies ? bodyToSend : nil,
            addedMutations,
            origHeaders,
            origBody
        )
    }

    @discardableResult
    private nonisolated func forwardSingleRequest(
        _ req: ParsedHTTPRequestHead,
        target: ForwardTarget,
        clientStream: BufferedConnection,
        snapshot: RuntimeSnapshot
    ) async -> Bool {
        let scheme = target.scheme
        let host = target.host
        let port = target.port
        let useTLS = target.useTLS
        let dispositionOnSuccess = target.dispositionOnSuccess
        let clockStart = ContinuousClock.now
        let currentConfig = snapshot.config
        let defaultPort = useTLS ? 443 : 80
        let portSuffix = port == defaultPort ? "" : ":\(port)"
        let authorityHost = Self.formatAuthorityHost(host)
        let path = Self.normalizeOriginPath(from: req.target)
        let fullURL = "\(scheme)://\(authorityHost)\(portSuffix)\(path)"
        let captureLimit = currentConfig.captureBodies ? captureStore.maxBodyBytes : 0
        let clientKeepAlive = Self.shouldKeepAlive(version: req.version, headers: req.headers)
        let captureCtx = RequestCaptureContext(
            bundleID: currentConfig.bundleID, method: req.method, scheme: scheme,
            host: host, port: port, path: path, urlString: fullURL,
            clockStart: clockStart, captureBodies: currentConfig.captureBodies
        )

        let reqFraming: HTTPBodyFraming
        do {
            reqFraming = try Self.determineRequestBodyFraming(headers: req.headers)
        } catch {
            let errBody = error.localizedDescription
            try? await clientStream.writeAll(Self.simpleResponse(code: 400, reason: "Bad Request", body: errBody))
            return false
        }

        if currentConfig.enableNetworkRules {
            let attr = snapshot.ruleEngine.evaluateWithAttribution(host: host, urlString: fullURL)
            if case let .block(action) = attr.decision {
                let useMock200: Bool = switch action {
                case .forceMock200: true
                case .forceFail: false
                case .defaultBlock: currentConfig.networkBlockMock200
                }
                let statusCode = useMock200 ? 200 : 403
                let reason = useMock200 ? "OK" : "Forbidden"
                let bodyText = useMock200 ? "{}" : "Blocked by MacOver"
                let contentType = useMock200 ? "application/json" : "text/plain"
                return await finishSyntheticShortCircuit(
                    SyntheticShortCircuit(
                        statusCode: statusCode,
                        reasonPhrase: reason,
                        headers: [("Content-Type", contentType)],
                        body: Data(bodyText.utf8),
                        responseHeadersMap: ["Content-Type": contentType],
                        logResponseBody: Data(bodyText.utf8),
                        disposition: useMock200 ? .mocked200 : .blocked,
                        matchedRule: attr.matchedRule,
                        matchedRuleIndex: attr.matchedRuleIndex
                    ),
                    req: req, framing: reqFraming, captureCtx: captureCtx, clientStream: clientStream
                )
            }
        }

        let rewriteLimit = max(1024, currentConfig.rewriteBufferLimit)
        let plan = snapshot.rewriteEngine.planRequest(
            method: req.method, scheme: scheme, host: host, port: port,
            urlString: fullURL, headers: req.headers, existingHeaderMap: req.headerMap
        )
        if plan.totalDelayMs > 0 {
            try? await Task.sleep(for: .milliseconds(plan.totalDelayMs))
        }

        if plan.isShortCircuited {
            if let fault = plan.fault {
                switch fault {
                case .dropConnection:
                    let capturedReq = await Self.drainRequestBodyBestEffort(
                        framing: reqFraming, stream: clientStream, limit: captureLimit
                    )
                    let reqEstBytes = req.method.utf8.count + fullURL.utf8.count + (capturedReq?.totalBytes ?? 0)
                    captureStore.recordTxBytes(UInt64(reqEstBytes))
                    clientStream.connection.cancel()
                    captureCtx.append(to: captureStore, CaptureOutcome(
                        requestHeaders: req.headerMap,
                        requestBody: currentConfig.captureBodies ? capturedReq?.data : nil,
                        requestBodyTruncated: capturedReq?.truncated ?? false,
                        disposition: .error,
                        errorDescription: "Injected fault: connection dropped",
                        appliedMutations: plan.mutations
                    ))
                    return false
                case let .httpStatus(code):
                    let reason = Self.reasonPhrase(for: code)
                    let msg = "Injected fault: HTTP \(code) \(reason)"
                    return await finishSyntheticShortCircuit(
                        SyntheticShortCircuit(
                            statusCode: code,
                            reasonPhrase: reason,
                            headers: [("Content-Type", "text/plain")],
                            body: Data(msg.utf8),
                            responseHeadersMap: ["Content-Type": "text/plain"],
                            logResponseBody: Data(msg.utf8),
                            disposition: .rewritten,
                            appliedMutations: plan.mutations
                        ),
                        req: req, framing: reqFraming, captureCtx: captureCtx, clientStream: clientStream
                    )
                }
            }
            if let mock = plan.mockResponse {
                var respHeaders = NetworkRewriteEngine.applyHeaderMutations(
                    [], set: mock.headers, remove: ["transfer-encoding", "content-length", "connection"]
                )
                if (300..<400).contains(mock.statusCode),
                   let loc = respHeaders.first(where: { $0.name.lowercased() == "location" })?.value,
                   let locURL = URL(string: loc),
                   let locHost = locURL.host,
                   let blockReason = isBlockedLoopbackOrSelfTarget(
                       host: locHost,
                       port: locURL.port ?? ((locURL.scheme?.lowercased() == "https") ? 443 : 80),
                       snapshot: snapshot
                   ) {
                    return await rejectAndLogRequest(
                        RejectRequestSpec(
                            statusCode: 403, reason: "Forbidden", message: blockReason, mutations: plan.mutations
                        ),
                        req: req, framing: reqFraming, captureCtx: captureCtx, clientStream: clientStream
                    )
                }
                if !respHeaders.contains(where: { $0.name.lowercased() == "content-type" }) {
                    respHeaders.append(("Content-Type", "application/json; charset=utf-8"))
                }
                return await finishSyntheticShortCircuit(
                    SyntheticShortCircuit(
                        statusCode: mock.statusCode,
                        reasonPhrase: Self.reasonPhrase(for: mock.statusCode),
                        headers: respHeaders,
                        body: mock.body,
                        responseHeadersMap: NetworkRewriteEngine.headerMap(from: respHeaders),
                        logResponseBody: mock.body,
                        disposition: .mocked,
                        appliedMutations: plan.mutations
                    ),
                    req: req, framing: reqFraming, captureCtx: captureCtx, clientStream: clientStream
                )
            }
            if let redir = plan.redirect {
                let targetStr = NetworkRewriteEngine.sanitizeHeaderValue(redir.targetURL)
                if let parsedRedir = URL(string: targetStr),
                   let rScheme = parsedRedir.scheme?.lowercased(),
                   let rHost = parsedRedir.host {
                    let downgraded = (scheme.lowercased() == "https" && rScheme == "http")
                    let rPort = parsedRedir.port ?? (rScheme == "https" ? 443 : 80)
                    let ssrfReason = downgraded
                        ? "Blocked HTTPS to HTTP redirect downgrade"
                        : isBlockedLoopbackOrSelfTarget(host: rHost, port: rPort, snapshot: snapshot)
                    if let ssrfReason {
                        return await rejectAndLogRequest(
                            RejectRequestSpec(
                                statusCode: 403, reason: "Forbidden", message: ssrfReason, mutations: plan.mutations
                            ),
                            req: req, framing: reqFraming, captureCtx: captureCtx, clientStream: clientStream
                        )
                    }
                }
                let redirHeaders: [(name: String, value: String)] = [
                    ("Location", targetStr),
                    ("Content-Type", "text/plain")
                ]
                return await finishSyntheticShortCircuit(
                    SyntheticShortCircuit(
                        statusCode: redir.statusCode,
                        reasonPhrase: Self.reasonPhrase(for: redir.statusCode),
                        headers: redirHeaders,
                        body: Data(),
                        responseHeadersMap: NetworkRewriteEngine.headerMap(from: redirHeaders),
                        logResponseBody: nil,
                        disposition: .redirected,
                        appliedMutations: plan.mutations
                    ),
                    req: req, framing: reqFraming, captureCtx: captureCtx, clientStream: clientStream
                )
            }
        }

        var effectiveHost = host
        var effectivePort = port
        var effectiveUseTLS = useTLS
        var effectivePath = path
        var effectiveReqHeaders = plan.requestHeaders
        var allMutations = plan.mutations

        if useTLS, plan.mapRemoteTarget == nil,
           let rawHostHeader = req.headers.first(where: { $0.name.lowercased() == "host" })?.value {
            let (headerHost, _) = Self.parseHostPort(rawHostHeader, defaultPort: defaultPort)
            let cleanHeaderHost = Self.stripBrackets(headerHost).lowercased()
            let cleanTunnelHost = Self.stripBrackets(host).lowercased()
            if !cleanHeaderHost.isEmpty && cleanHeaderHost != cleanTunnelHost {
                let errMsg = "Mismatched Host header '\(cleanHeaderHost)' for TLS tunnel '\(cleanTunnelHost)'"
                return await rejectAndLogRequest(
                    RejectRequestSpec(
                        statusCode: 421, reason: "Misdirected Request", message: errMsg, mutations: allMutations
                    ),
                    req: req, framing: reqFraming, captureCtx: captureCtx, clientStream: clientStream
                )
            }
        }

        if let mapped = plan.mapRemoteTarget {
            effectiveHost = NetworkRewriteEngine.sanitizeHeaderValue(mapped.host)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            effectivePort = mapped.port
            effectiveUseTLS = mapped.scheme.lowercased() == "https"
            if let prefix = mapped.pathPrefix, !prefix.isEmpty {
                let cleanPrefix = NetworkRewriteEngine.sanitizeHeaderValue(prefix)
                if !cleanPrefix.isEmpty {
                    let normPrefix = cleanPrefix.hasPrefix("/") ? cleanPrefix : "/\(cleanPrefix)"
                    effectivePath = (normPrefix.hasSuffix("/") && effectivePath.hasPrefix("/"))
                        ? String(normPrefix.dropLast()) + effectivePath
                        : normPrefix + effectivePath
                }
            }
            effectivePath = NetworkRewriteEngine.sanitizeHeaderValue(effectivePath)
            guard !effectiveHost.isEmpty,
                  !effectiveHost.contains("*"),
                  effectivePort > 0,
                  effectivePort <= 65_535 else {
                return await rejectAndLogRequest(
                    RejectRequestSpec(
                        statusCode: 403, reason: "Forbidden", message: "Invalid mapRemote target host/port",
                        mutations: allMutations, overrideHost: effectiveHost,
                        overridePort: effectivePort, overridePath: effectivePath
                    ),
                    req: req, framing: reqFraming, captureCtx: captureCtx, clientStream: clientStream
                )
            }
            if let blockReason = isBlockedLoopbackOrSelfTarget(
                host: effectiveHost, port: effectivePort, snapshot: snapshot
            ) {
                return await rejectAndLogRequest(
                    RejectRequestSpec(
                        statusCode: 403, reason: "Forbidden", message: blockReason,
                        mutations: allMutations, overrideHost: effectiveHost,
                        overridePort: effectivePort, overridePath: effectivePath
                    ),
                    req: req, framing: reqFraming, captureCtx: captureCtx, clientStream: clientStream
                )
            }
            let mappedDefaultPort = effectiveUseTLS ? 443 : 80
            let mappedPortSuffix = effectivePort == mappedDefaultPort ? "" : ":\(effectivePort)"
            effectiveReqHeaders = NetworkRewriteEngine.applyHeaderMutations(
                effectiveReqHeaders,
                set: ["Host": "\(Self.formatAuthorityHost(effectiveHost))\(mappedPortSuffix)"],
                remove: []
            )
        }

        let effectiveDefaultPort = effectiveUseTLS ? 443 : 80
        let effectivePortSuffix = effectivePort == effectiveDefaultPort ? "" : ":\(effectivePort)"
        let didWriteResponseHead = Mutex(false)
        var capturedReqSummary = StreamCaptureSummary(data: Data(), truncated: false, totalBytes: 0)
        var reqBodyModified = false
        var effectiveReqMap = (plan.headersModified || plan.mapRemoteTarget != nil)
            ? NetworkRewriteEngine.headerMap(from: effectiveReqHeaders)
            : req.headerMap

        let isWebSocketUpgrade = req.headers.contains { $0.name.lowercased() == "upgrade" }
            && Self.connectionTokens(from: req.headers).contains("upgrade")

        var upstreamConn: NWConnection?
        var upstreamConnToken: UUID?
        var upstreamStream: BufferedConnection?
        defer {
            upstreamConn?.cancel()
            if let token = upstreamConnToken {
                unregisterShutdownConnection(token: token)
            }
        }

        do {
            var bufferedReqResult: (body: Data, framing: HTTPBodyFraming)?
            var reqStreamedToUpstream = false
            let connectHost = currentConfig.hostOverrides[effectiveHost.lowercased()] ?? effectiveHost
            let upstreamDialSpec = UpstreamDialSpec(
                targetHost: effectiveHost,
                connectHost: connectHost,
                sniHost: effectiveHost,
                port: UInt16(clamping: effectivePort),
                useTLS: effectiveUseTLS
            )

            if plan.needsRequestBodyBuffering, Self.canBufferBody(framing: reqFraming, limit: rewriteLimit) {
                switch reqFraming {
                case .chunked:
                    let preRead = try await Self.readChunkedUpToLimit(stream: clientStream, limit: rewriteLimit)
                    switch preRead {
                    case let .complete(rawData):
                        capturedReqSummary = StreamCaptureSummary(
                            data: rawData.count <= captureLimit ? rawData : Data(rawData.prefix(captureLimit)),
                            truncated: rawData.count > captureLimit,
                            totalBytes: rawData.count
                        )
                        let mutated = Self.applyRequestBodyMutations(
                            rawData: rawData, applyRewrite: true,
                            headers: &effectiveReqHeaders, headerMap: &effectiveReqMap,
                            ctx: (snapshot.rewriteEngine, plan.requestBodyRules, allMutations)
                        )
                        reqBodyModified = mutated.modified
                        allMutations = mutated.mutations
                        bufferedReqResult = (mutated.body, .contentLength(mutated.body.count))
                    case let .overflow(bufferedPrefix, nextChunkSize):
                        let conn = try await dialUpstreamConnection(upstreamDialSpec, snapshot: snapshot)
                        let token = UUID()
                        upstreamConnToken = token
                        registerShutdownConnection(conn, token: token)
                        upstreamConn = conn
                        let upStream = BufferedConnection(connection: conn)
                        upstreamStream = upStream

                        let overflowHead = ParsedHTTPRequestHead(
                            method: req.method, target: effectivePath, version: req.version,
                            headers: effectiveReqHeaders, headerMap: effectiveReqMap
                        )
                        let wireHead = Self.serializeRequestHeadForUpstream(
                            overflowHead, host: effectiveHost, portSuffix: effectivePortSuffix,
                            path: effectivePath, framing: .chunked
                        )
                        try await upStream.writeAll(wireHead)
                        capturedReqSummary = try await clientStream.streamChunkedBody(
                            to: upStream,
                            captureLimit: captureLimit,
                            bufferedPrefix: bufferedPrefix,
                            firstChunkSize: nextChunkSize
                        )
                        reqStreamedToUpstream = true
                        captureStore.recordTxBytes(UInt64(wireHead.count + capturedReqSummary.totalBytes))
                    }
                default:
                    let rawSummary = try await Self.readBufferedBody(
                        framing: reqFraming, stream: clientStream, limit: rewriteLimit
                    )
                    capturedReqSummary = rawSummary
                    let mutated = Self.applyRequestBodyMutations(
                        rawData: rawSummary.data, applyRewrite: !rawSummary.truncated,
                        headers: &effectiveReqHeaders, headerMap: &effectiveReqMap,
                        ctx: (snapshot.rewriteEngine, plan.requestBodyRules, allMutations)
                    )
                    reqBodyModified = mutated.modified
                    allMutations = mutated.mutations
                    bufferedReqResult = (mutated.body, .contentLength(mutated.body.count))
                }
            } else {
                bufferedReqResult = nil
            }

            let poolKey = Self.makeUpstreamPoolKey(upstreamDialSpec, snapshot: snapshot)
            let smallPoolBodyLimit = 65_536
            if !reqStreamedToUpstream && !isWebSocketUpgrade && bufferedReqResult == nil,
               case let .contentLength(len) = reqFraming,
               len <= smallPoolBodyLimit,
               hasPooledUpstream(for: poolKey) {
                if len == 0 {
                    bufferedReqResult = (Data(), .contentLength(0))
                } else {
                    let bodyData = try await clientStream.readExact(count: len)
                    capturedReqSummary = StreamCaptureSummary(
                        data: bodyData.count <= captureLimit ? bodyData : Data(bodyData.prefix(captureLimit)),
                        truncated: bodyData.count > captureLimit,
                        totalBytes: bodyData.count
                    )
                    bufferedReqResult = (bodyData, .contentLength(len))
                }
            }

            let methodUpper = req.method.uppercased()
            let isIdempotentMethod = methodUpper == "GET" || methodUpper == "HEAD"
                || methodUpper == "OPTIONS" || methodUpper == "TRACE"
            let allowPooledCheckout = !isWebSocketUpgrade
                && isIdempotentMethod
                && (bufferedReqResult != nil || reqFraming == .none)
            var respHead: ParsedHTTPResponseHead?

            if !reqStreamedToUpstream,
               allowPooledCheckout,
               let pooled = checkoutPooledUpstream(for: poolKey, maxIdleTTL: .seconds(20)) {
                upstreamConn = pooled.conn
                upstreamConnToken = pooled.token
                upstreamStream = pooled.stream

                let effectiveHead = ParsedHTTPRequestHead(
                    method: req.method, target: effectivePath, version: req.version,
                    headers: effectiveReqHeaders, headerMap: effectiveReqMap
                )
                let wireHead = Self.serializeRequestHeadForUpstream(
                    effectiveHead, host: effectiveHost, portSuffix: effectivePortSuffix,
                    path: effectivePath, framing: bufferedReqResult?.framing ?? reqFraming
                )
                let wroteInterimToClient = SendableBoolBox()
                do {
                    if let bufferedReq = bufferedReqResult {
                        var fullWire = wireHead
                        if !bufferedReq.body.isEmpty { fullWire.append(bufferedReq.body) }
                        try await pooled.stream.writeAll(fullWire)
                    } else {
                        try await pooled.stream.writeAll(wireHead)
                    }
                    respHead = try await readFinalResponseHead(
                        from: pooled.stream,
                        method: req.method,
                        clientStream: clientStream,
                        onEmptyMessage: "Pooled upstream closed before response from \(effectiveHost)",
                        onInterimWritten: { wroteInterimToClient.markTrue() }
                    )
                    captureStore.recordTxBytes(UInt64(wireHead.count + (bufferedReqResult?.body.count ?? 0)))
                } catch {
                    pooled.conn.cancel()
                    unregisterShutdownConnection(token: pooled.token)
                    upstreamConn = nil
                    upstreamConnToken = nil
                    upstreamStream = nil
                    if error is CancellationError || wroteInterimToClient.isTrue || !isIdempotentMethod {
                        throw error
                    }
                }
            }

            if respHead == nil {
                if upstreamStream == nil {
                    let conn = try await dialUpstreamConnection(upstreamDialSpec, snapshot: snapshot)
                    let token = UUID()
                    upstreamConnToken = token
                    registerShutdownConnection(conn, token: token)
                    upstreamConn = conn
                    upstreamStream = BufferedConnection(connection: conn)
                }
                guard let upStream = upstreamStream else {
                    throw MITMProxyError.upstreamConnectionFailed("Missing upstream connection")
                }

                if !reqStreamedToUpstream {
                    let effectiveHead = ParsedHTTPRequestHead(
                        method: req.method, target: effectivePath, version: req.version,
                        headers: effectiveReqHeaders, headerMap: effectiveReqMap
                    )
                    let wireHead = Self.serializeRequestHeadForUpstream(
                        effectiveHead, host: effectiveHost, portSuffix: effectivePortSuffix,
                        path: effectivePath, framing: bufferedReqResult?.framing ?? reqFraming
                    )

                    if let bufferedReq = bufferedReqResult {
                        var fullWire = wireHead
                        if !bufferedReq.body.isEmpty { fullWire.append(bufferedReq.body) }
                        captureStore.recordTxBytes(UInt64(fullWire.count))
                        try await upStream.writeAll(fullWire)
                    } else {
                        switch reqFraming {
                        case .none, .closeDelimited:
                            captureStore.recordTxBytes(UInt64(wireHead.count))
                            try await upStream.writeAll(wireHead)
                        case let .contentLength(len):
                            capturedReqSummary = try await clientStream.streamFixedLength(
                                count: len, to: upStream, captureLimit: captureLimit, leadingWirePrefix: wireHead
                            )
                            captureStore.recordTxBytes(UInt64(wireHead.count + capturedReqSummary.totalBytes))
                        case .chunked:
                            try await upStream.writeAll(wireHead)
                            capturedReqSummary = try await clientStream.streamChunkedBody(
                                to: upStream, captureLimit: captureLimit
                            )
                            captureStore.recordTxBytes(UInt64(wireHead.count + capturedReqSummary.totalBytes))
                        }
                    }
                }

                respHead = try await readFinalResponseHead(
                    from: upStream,
                    method: req.method,
                    clientStream: clientStream,
                    onEmptyMessage: "Empty HTTP response from \(effectiveHost)"
                )
            }

            guard let resolvedUpstreamConn = upstreamConn,
                  let resolvedUpstreamStream = upstreamStream,
                  let resolvedUpstreamToken = upstreamConnToken,
                  let resolvedRespHead = respHead else {
                throw MITMProxyError.upstreamConnectionFailed("Missing upstream state")
            }

            let loggedReqHeaders = (plan.headersModified || reqBodyModified) ? effectiveReqMap : req.headerMap
            let origReqHeaders: [String: String]? = (plan.headersModified || reqBodyModified) ? req.headerMap : nil
            let origReqBody: Data? = (reqBodyModified && currentConfig.captureBodies) ? capturedReqSummary.data : nil
            let loggedReqBody: Data? = currentConfig.captureBodies
                ? (reqBodyModified ? bufferedReqResult?.body : capturedReqSummary.data)
                : nil

            if resolvedRespHead.statusCode == 101 {
                var upgradeWire = Self.serializeResponseHeadForClient(
                    resolvedRespHead, method: req.method, framing: .none
                )
                let upstreamExtra = await resolvedUpstreamStream.drainRemainder()
                if !upstreamExtra.isEmpty { upgradeWire.append(upstreamExtra) }
                didWriteResponseHead.withLock { $0 = true }
                captureStore.recordRxBytes(UInt64(upgradeWire.count))
                try await clientStream.writeAll(upgradeWire)
                let wsEntryID = UUID()
                captureCtx.append(to: captureStore, CaptureOutcome(
                    id: wsEntryID,
                    requestHeaders: loggedReqHeaders,
                    requestBody: loggedReqBody,
                    requestBodyTruncated: capturedReqSummary.truncated,
                    statusCode: 101,
                    responseHeaders: resolvedRespHead.headerMap,
                    disposition: dispositionOnSuccess,
                    appliedMutations: allMutations,
                    originalRequestHeaders: origReqHeaders,
                    originalRequestBody: origReqBody,
                    isWebSocket: true
                ))
                await Self.pumpBidirectional(
                    client: clientStream.connection,
                    upstream: resolvedUpstreamConn,
                    initialUpstreamBytes: await clientStream.drainRemainder(),
                    byteStore: captureStore,
                    wsEntryID: wsEntryID,
                    initialInboundWSBytes: upstreamExtra
                )
                return false
            }

            let respFraming = try Self.determineResponseBodyFraming(
                statusCode: resolvedRespHead.statusCode,
                method: req.method,
                headers: resolvedRespHead.headers
            )
            let matchedRespRules = snapshot.rewriteEngine.matchingResponseRules(
                method: req.method, host: host, urlString: fullURL, statusCode: resolvedRespHead.statusCode
            )
            let needsRespBodyRewrite = matchedRespRules.contains { rule in
                switch rule.action {
                case .replaceBody(let phase, _, _, _), .jsonPatchBody(let phase, _):
                    return phase == .response
                default:
                    return false
                }
            }
            let canBufferRespBody = needsRespBodyRewrite
                && Self.canBufferBody(framing: respFraming, limit: rewriteLimit)

            let capturedRespSummary: StreamCaptureSummary
            var finalRespHead = resolvedRespHead
            var finalRespFraming = respFraming
            var finalRespBodyForLog: Data?
            var origRespHeaders: [String: String]?
            var origRespBody: Data?

            let respCtx = BufferedResponseContext(
                reqMethod: req.method, respHead: resolvedRespHead,
                matchedRules: matchedRespRules, rewriteEngine: snapshot.rewriteEngine,
                captureBodies: currentConfig.captureBodies, captureLimit: captureLimit,
                clientKeepAlive: clientKeepAlive
            )

            if canBufferRespBody {
                switch respFraming {
                case .chunked:
                    let preRead = try await Self.readChunkedUpToLimit(
                        stream: resolvedUpstreamStream, limit: rewriteLimit
                    )
                    switch preRead {
                    case let .complete(rawData):
                        capturedRespSummary = StreamCaptureSummary(
                            data: rawData.count <= captureLimit ? rawData : Data(rawData.prefix(captureLimit)),
                            truncated: rawData.count > captureLimit,
                            totalBytes: rawData.count
                        )
                        let written = try await writeBufferedRewrittenResponse(
                            rawData: rawData, rewriteBody: true, ctx: respCtx,
                            clientStream: clientStream,
                            onBeforeWriteHead: { didWriteResponseHead.withLock { $0 = true } }
                        )
                        finalRespHead = written.head
                        finalRespFraming = written.framing
                        finalRespBodyForLog = written.bodyForLog
                        allMutations.append(contentsOf: written.addedMutations)
                        if let h = written.origRespHeaders { origRespHeaders = h }
                        if let b = written.origRespBody { origRespBody = b }
                    case let .overflow(bufferedPrefix, nextChunkSize):
                        finalRespHead = Self.rewriteResponseHeaderOnly(
                            resolvedRespHead, matchedRules: matchedRespRules, engine: snapshot.rewriteEngine,
                            allMutations: &allMutations, origRespHeaders: &origRespHeaders
                        )
                        let wireRespHead = Self.serializeResponseHeadForClient(
                            finalRespHead, method: req.method, framing: .chunked, clientKeepAlive: clientKeepAlive
                        )
                        didWriteResponseHead.withLock { $0 = true }
                        try await clientStream.writeAll(wireRespHead)
                        capturedRespSummary = try await resolvedUpstreamStream.streamChunkedBody(
                            to: clientStream, captureLimit: captureLimit,
                            bufferedPrefix: bufferedPrefix, firstChunkSize: nextChunkSize
                        )
                        captureStore.recordRxBytes(UInt64(wireRespHead.count + capturedRespSummary.totalBytes))
                        finalRespBodyForLog = currentConfig.captureBodies ? capturedRespSummary.data : nil
                    }
                case .closeDelimited:
                    let preRead = try await Self.readCloseDelimitedUpToLimit(
                        stream: resolvedUpstreamStream, limit: rewriteLimit
                    )
                    switch preRead {
                    case let .complete(rawData):
                        capturedRespSummary = StreamCaptureSummary(
                            data: rawData.count <= captureLimit ? rawData : Data(rawData.prefix(captureLimit)),
                            truncated: rawData.count > captureLimit,
                            totalBytes: rawData.count
                        )
                        let written = try await writeBufferedRewrittenResponse(
                            rawData: rawData, rewriteBody: true, ctx: respCtx,
                            clientStream: clientStream,
                            onBeforeWriteHead: { didWriteResponseHead.withLock { $0 = true } }
                        )
                        finalRespHead = written.head
                        finalRespFraming = written.framing
                        finalRespBodyForLog = written.bodyForLog
                        allMutations.append(contentsOf: written.addedMutations)
                        if let h = written.origRespHeaders { origRespHeaders = h }
                        if let b = written.origRespBody { origRespBody = b }
                    case let .overflow(bufferedPrefix):
                        finalRespHead = Self.rewriteResponseHeaderOnly(
                            resolvedRespHead, matchedRules: matchedRespRules, engine: snapshot.rewriteEngine,
                            allMutations: &allMutations, origRespHeaders: &origRespHeaders
                        )
                        let wireRespHead = Self.serializeResponseHeadForClient(
                            finalRespHead, method: req.method, framing: .closeDelimited
                        )
                        didWriteResponseHead.withLock { $0 = true }
                        try await clientStream.writeAll(wireRespHead)
                        var initialCaptured = Data()
                        var initialTruncated = false
                        BufferedConnection.appendCaptured(
                            bufferedPrefix, into: &initialCaptured, truncated: &initialTruncated, limit: captureLimit
                        )
                        try await clientStream.writeAll(bufferedPrefix)
                        capturedRespSummary = try await resolvedUpstreamStream.streamUntilEOF(
                            to: clientStream, captureLimit: captureLimit,
                            initialCaptured: initialCaptured, initialTruncated: initialTruncated,
                            initialTotalBytes: bufferedPrefix.count
                        )
                        captureStore.recordRxBytes(UInt64(wireRespHead.count + capturedRespSummary.totalBytes))
                        finalRespBodyForLog = currentConfig.captureBodies ? capturedRespSummary.data : nil
                    }
                default:
                    capturedRespSummary = try await Self.readBufferedBody(
                        framing: respFraming, stream: resolvedUpstreamStream, limit: rewriteLimit
                    )
                    let written = try await writeBufferedRewrittenResponse(
                        rawData: capturedRespSummary.data,
                        rewriteBody: !capturedRespSummary.truncated,
                        ctx: respCtx,
                        clientStream: clientStream,
                        onBeforeWriteHead: { didWriteResponseHead.withLock { $0 = true } }
                    )
                    finalRespHead = written.head
                    finalRespFraming = written.framing
                    finalRespBodyForLog = written.bodyForLog
                    allMutations.append(contentsOf: written.addedMutations)
                    if let h = written.origRespHeaders { origRespHeaders = h }
                    if let b = written.origRespBody { origRespBody = b }
                }
            } else {
                if !matchedRespRules.isEmpty {
                    finalRespHead = Self.rewriteResponseHeaderOnly(
                        resolvedRespHead, matchedRules: matchedRespRules, engine: snapshot.rewriteEngine,
                        allMutations: &allMutations, origRespHeaders: &origRespHeaders
                    )
                }
                let keepRawTE = (finalRespFraming == .closeDelimited)
                let wireRespHead = Self.serializeResponseHeadForClient(
                    finalRespHead,
                    method: req.method,
                    framing: respFraming,
                    clientKeepAlive: clientKeepAlive,
                    preserveTransferEncoding: keepRawTE
                )
                switch respFraming {
                case .none:
                    didWriteResponseHead.withLock { $0 = true }
                    captureStore.recordRxBytes(UInt64(wireRespHead.count))
                    try await clientStream.writeAll(wireRespHead)
                    capturedRespSummary = StreamCaptureSummary(data: Data(), truncated: false, totalBytes: 0)
                case let .contentLength(len):
                    capturedRespSummary = try await resolvedUpstreamStream.streamFixedLength(
                        count: len, to: clientStream, captureLimit: captureLimit,
                        leadingWirePrefix: wireRespHead,
                        onPrefixSent: { didWriteResponseHead.withLock { $0 = true } }
                    )
                    captureStore.recordRxBytes(UInt64(wireRespHead.count + capturedRespSummary.totalBytes))
                case .chunked:
                    didWriteResponseHead.withLock { $0 = true }
                    try await clientStream.writeAll(wireRespHead)
                    capturedRespSummary = try await resolvedUpstreamStream.streamChunkedBody(
                        to: clientStream, captureLimit: captureLimit
                    )
                    captureStore.recordRxBytes(UInt64(wireRespHead.count + capturedRespSummary.totalBytes))
                case .closeDelimited:
                    didWriteResponseHead.withLock { $0 = true }
                    try await clientStream.writeAll(wireRespHead)
                    capturedRespSummary = try await resolvedUpstreamStream.streamUntilEOF(
                        to: clientStream, captureLimit: captureLimit
                    )
                    captureStore.recordRxBytes(UInt64(wireRespHead.count + capturedRespSummary.totalBytes))
                }
                finalRespBodyForLog = currentConfig.captureBodies ? capturedRespSummary.data : nil
            }

            let finalDisposition: TrafficDisposition =
                (plan.mapRemoteTarget != nil || !allMutations.isEmpty) ? .rewritten : dispositionOnSuccess
            captureCtx.append(to: captureStore, CaptureOutcome(
                requestHeaders: loggedReqHeaders,
                requestBody: loggedReqBody,
                requestBodyTruncated: capturedReqSummary.truncated,
                statusCode: finalRespHead.statusCode,
                responseHeaders: finalRespHead.headerMap,
                responseBody: finalRespBodyForLog,
                responseBodyTruncated: capturedRespSummary.truncated,
                disposition: finalDisposition,
                appliedMutations: allMutations,
                originalRequestHeaders: origReqHeaders,
                originalRequestBody: origReqBody,
                originalResponseHeaders: origRespHeaders,
                originalResponseBody: origRespBody
            ))

            let hasUnreadUpstreamBytes = await resolvedUpstreamStream.hasBufferedUnreadBytes
            let canReuseUpstream = !isWebSocketUpgrade
                && respFraming != .closeDelimited
                && Self.shouldKeepAlive(version: resolvedRespHead.version, headers: resolvedRespHead.headers)
                && !hasUnreadUpstreamBytes
                && resolvedUpstreamConn.state == .ready
            if canReuseUpstream {
                upstreamConn = nil
                upstreamConnToken = nil
                upstreamStream = nil
                checkinPooledUpstream(
                    PooledUpstreamConnection(
                        conn: resolvedUpstreamConn,
                        stream: resolvedUpstreamStream,
                        token: resolvedUpstreamToken,
                        lastUsed: .now
                    ),
                    for: poolKey
                )
            }

            if finalRespFraming == .closeDelimited {
                return false
            }
            return clientKeepAlive
        } catch {
            let errBody = error.localizedDescription
            let wroteHead = didWriteResponseHead.withLock { $0 }
            if !wroteHead {
                try? await clientStream.writeAll(Self.simpleResponse(code: 502, reason: "Bad Gateway", body: errBody))
            } else {
                // Abort client connection immediately so truncated streams never appear as valid 200 OK.
                clientStream.connection.cancel()
            }
            captureCtx.append(to: captureStore, CaptureOutcome(
                requestHeaders: req.headerMap,
                requestBody: currentConfig.captureBodies ? capturedReqSummary.data : nil,
                requestBodyTruncated: capturedReqSummary.truncated,
                statusCode: wroteHead ? nil : 502,
                disposition: .error,
                errorDescription: errBody,
                appliedMutations: allMutations
            ))
            return false
        }
    }

    private struct UpstreamDialSpec {
        let targetHost: String
        let connectHost: String
        let sniHost: String
        let port: UInt16
        let useTLS: Bool
    }

    private nonisolated static func makeUpstreamPoolKey(
        _ spec: UpstreamDialSpec,
        snapshot: RuntimeSnapshot
    ) -> UpstreamPoolKey {
        let proxy = resolvedSystemProxy(
            targetHost: spec.targetHost,
            listenPort: snapshot.boundListenPort,
            hostOverrides: snapshot.config.hostOverrides
        )
        return UpstreamPoolKey(
            targetHost: spec.targetHost.lowercased(),
            connectHost: spec.connectHost.lowercased(),
            sniHost: spec.sniHost.lowercased(),
            port: spec.port,
            useTLS: spec.useTLS,
            anchorsGeneration: snapshot.anchorsGeneration,
            upstreamProxyHost: proxy?.host.lowercased(),
            upstreamProxyPort: proxy?.port
        )
    }

    private nonisolated func hasPooledUpstream(for key: UpstreamPoolKey) -> Bool {
        upstreamPool.withLock { pool in
            !(pool.buckets[key]?.isEmpty ?? true)
        }
    }

    private nonisolated func dialUpstreamConnection(
        _ spec: UpstreamDialSpec,
        snapshot: RuntimeSnapshot
    ) async throws -> NWConnection {
        if spec.useTLS {
            let tlsOptions = NWProtocolTLS.Options()
            // RFC 6066 §3: literal IPv4 and IPv6 addresses are forbidden in TLS SNI HostName.
            if !spec.sniHost.isEmpty && !Self.isIPLiteral(spec.sniHost) {
                sec_protocol_options_set_tls_server_name(tlsOptions.securityProtocolOptions, spec.sniHost)
            }
            sec_protocol_options_add_tls_application_protocol(tlsOptions.securityProtocolOptions, "http/1.1")

            let customAnchors = snapshot.upstreamCustomAnchors
            if !customAnchors.isEmpty {
                let cfAnchors = customAnchors.map(\.cert)
                sec_protocol_options_set_verify_block(tlsOptions.securityProtocolOptions, { _, secTrust, completion in
                    let trustRef = sec_trust_copy_ref(secTrust).takeRetainedValue()
                    SecTrustSetAnchorCertificates(trustRef, cfAnchors as CFArray)
                    SecTrustSetAnchorCertificatesOnly(trustRef, false)
                    var cfErr: CFError?
                    let ok = SecTrustEvaluateWithError(trustRef, &cfErr)
                    completion(ok)
                }, queue)
            }
            return try await connectUpstream(UpstreamConnectConfig(
                targetHost: spec.targetHost,
                connectHost: spec.connectHost,
                port: spec.port,
                defaultPort: .https,
                params: NWParameters(tls: tlsOptions, tcp: .init()),
                allowInternalTerminator: false
            ), snapshot: snapshot)
        }
        return try await connectUpstream(UpstreamConnectConfig(
            targetHost: spec.targetHost,
            connectHost: spec.connectHost,
            port: spec.port,
            defaultPort: .http,
            params: .tcp,
            allowInternalTerminator: false
        ), snapshot: snapshot)
    }

    private nonisolated func checkoutPooledUpstream(
        for key: UpstreamPoolKey,
        maxIdleTTL: Duration = .seconds(20)
    ) -> PooledUpstreamConnection? {
        let now = ContinuousClock.now
        var staleToCancel: [PooledUpstreamConnection] = []
        let selected: PooledUpstreamConnection? = upstreamPool.withLock { pool in
            guard var bucket = pool.buckets[key], !bucket.isEmpty else {
                return nil
            }
            var chosen: PooledUpstreamConnection?
            while let candidate = bucket.popLast() {
                pool.lruOrder.removeAll { $0.token == candidate.token }
                pool.totalCount = max(0, pool.totalCount - 1)
                if candidate.conn.state != .ready || now > candidate.lastUsed.advanced(by: maxIdleTTL) {
                    staleToCancel.append(candidate)
                    continue
                }
                chosen = candidate
                break
            }
            if bucket.isEmpty {
                pool.buckets.removeValue(forKey: key)
            } else {
                pool.buckets[key] = bucket
            }
            return chosen
        }
        for stale in staleToCancel {
            stale.conn.cancel()
            unregisterShutdownConnection(token: stale.token)
        }
        return selected
    }

    private nonisolated func checkinPooledUpstream(_ entry: PooledUpstreamConnection, for key: UpstreamPoolKey) {
        if runtimeSnapshot.withLock({ $0.stopped }) || entry.conn.state != .ready {
            entry.conn.cancel()
            unregisterShutdownConnection(token: entry.token)
            return
        }
        let maxPerOrigin = 8
        let maxTotal = 64
        var evicted: [PooledUpstreamConnection] = []
        upstreamPool.withLock { pool in
            var bucket = pool.buckets[key] ?? []
            while bucket.count >= maxPerOrigin {
                let victim = bucket.removeFirst()
                pool.lruOrder.removeAll { $0.token == victim.token }
                pool.totalCount = max(0, pool.totalCount - 1)
                evicted.append(victim)
            }
            while pool.totalCount >= maxTotal, !pool.lruOrder.isEmpty {
                let oldest = pool.lruOrder.removeFirst()
                if oldest.key == key {
                    if let idx = bucket.firstIndex(where: { $0.token == oldest.token }) {
                        evicted.append(bucket.remove(at: idx))
                        pool.totalCount = max(0, pool.totalCount - 1)
                    }
                } else if var otherBucket = pool.buckets[oldest.key],
                          let idx = otherBucket.firstIndex(where: { $0.token == oldest.token }) {
                    evicted.append(otherBucket.remove(at: idx))
                    pool.totalCount = max(0, pool.totalCount - 1)
                    if otherBucket.isEmpty {
                        pool.buckets.removeValue(forKey: oldest.key)
                    } else {
                        pool.buckets[oldest.key] = otherBucket
                    }
                }
            }
            bucket.append(entry)
            pool.buckets[key] = bucket
            pool.lruOrder.append((key: key, token: entry.token))
            pool.totalCount += 1
        }
        for victim in evicted {
            victim.conn.cancel()
            unregisterShutdownConnection(token: victim.token)
        }
    }

    private nonisolated func validateResolvedRemoteEndpoint(
        of conn: NWConnection,
        targetHost: String,
        allowInternalTerminator: Bool,
        upstreamProxy: (host: String, port: UInt16)? = nil,
        snapshot: RuntimeSnapshot
    ) throws {
        guard !allowInternalTerminator else { return }
        guard let remoteEndpoint = conn.currentPath?.remoteEndpoint,
              case let .hostPort(host, port) = remoteEndpoint else {
            return
        }
        let resolvedHost: String
        switch host {
        case let .ipv4(addr):
            resolvedHost = "\(addr)"
        case let .ipv6(addr):
            resolvedHost = "\(addr)"
        case let .name(name, _):
            resolvedHost = name
        @unknown default:
            return
        }
        guard Self.isBlockedSSRFTargetIP(resolvedHost) else { return }
        let resolvedPort = port.rawValue
        if Self.isLoopbackHost(resolvedHost) {
            if snapshot.boundListenPort > 0 && resolvedPort == snapshot.boundListenPort {
                conn.cancel()
                throw MITMProxyError.upstreamConnectionFailed("Blocked resolved self-proxy loop")
            }
            if snapshot.terminatorPorts.contains(resolvedPort) {
                conn.cancel()
                throw MITMProxyError.upstreamConnectionFailed("Blocked resolved self-proxy loop")
            }
        }
        if let proxy = upstreamProxy, resolvedPort == proxy.port {
            let sameHost = resolvedHost.caseInsensitiveCompare(proxy.host) == .orderedSame
                || (Self.isLoopbackHost(resolvedHost) && Self.isLoopbackHost(proxy.host))
            let targetIsBlocked = snapshot.config.blockLoopbackTargets
                && snapshot.config.hostOverrides[targetHost.lowercased()] == nil
                && Self.isBlockedSSRFTargetIP(targetHost)
            if sameHost && !targetIsBlocked {
                return
            }
        }
        if snapshot.config.blockLoopbackTargets && snapshot.config.hostOverrides[targetHost.lowercased()] == nil {
            conn.cancel()
            throw MITMProxyError.upstreamConnectionFailed(
                "Blocked resolved loopback/private destination: \(resolvedHost)"
            )
        }
    }

    private nonisolated func resolveConnectHostBeforeSocket(
        targetHost: String,
        connectHost: String,
        allowInternalTerminator: Bool,
        upstreamProxy: (host: String, port: UInt16)?,
        snapshot: RuntimeSnapshot
    ) async throws -> String {
        guard !allowInternalTerminator,
              snapshot.config.blockLoopbackTargets,
              snapshot.config.hostOverrides[targetHost.lowercased()] == nil else {
            return connectHost
        }
        if upstreamProxy != nil {
            if await NetworkReplayClient.isBlockedTargetHostAsync(targetHost) {
                throw MITMProxyError.upstreamConnectionFailed(
                    "Blocked loopback/private destination behind upstream proxy: \(targetHost)"
                )
            }
            return connectHost
        }
        let addrs = await NetworkReplayClient.resolveHostAddressesAsync(connectHost)
        guard !addrs.isEmpty else {
            throw MITMProxyError.upstreamConnectionFailed(
                "Failed to resolve destination host: \(connectHost)"
            )
        }
        if let blocked = addrs.first(where: { Self.isBlockedSSRFTargetIP($0) }) {
            throw MITMProxyError.upstreamConnectionFailed(
                "Blocked resolved loopback/private destination: \(blocked)"
            )
        }
        return addrs[0]
    }

    func connectTCP(
        targetHost: String,
        connectHost: String,
        port: UInt16,
        allowInternalTerminator: Bool = false
    ) async throws -> NWConnection {
        let snapshot = runtimeSnapshot.withLock { $0 }
        return try await connectUpstream(UpstreamConnectConfig(
            targetHost: targetHost,
            connectHost: connectHost,
            port: port,
            defaultPort: .http,
            params: .tcp,
            allowInternalTerminator: allowInternalTerminator
        ), snapshot: snapshot)
    }

    private struct UpstreamConnectConfig {
        let targetHost: String
        let connectHost: String
        let port: UInt16
        let defaultPort: NWEndpoint.Port
        let params: NWParameters
        let allowInternalTerminator: Bool
    }

    private nonisolated func connectUpstream(
        _ cfg: UpstreamConnectConfig,
        snapshot: RuntimeSnapshot
    ) async throws -> NWConnection {
        let upstreamProxy = Self.applyUpstreamProxyIfAvailable(
            to: cfg.params,
            targetHost: cfg.targetHost,
            listenPort: snapshot.boundListenPort,
            hostOverrides: snapshot.config.hostOverrides
        )
        let validatedHost = try await resolveConnectHostBeforeSocket(
            targetHost: cfg.targetHost,
            connectHost: cfg.connectHost,
            allowInternalTerminator: cfg.allowInternalTerminator,
            upstreamProxy: upstreamProxy,
            snapshot: snapshot
        )
        let nwPort = NWEndpoint.Port(rawValue: cfg.port) ?? cfg.defaultPort
        let conn = NWConnection(host: NWEndpoint.Host(validatedHost), port: nwPort, using: cfg.params)
        try await waitForReady(
            conn,
            registerInternalBridgeTerminatorPort: cfg.allowInternalTerminator ? cfg.port : nil
        )
        try validateResolvedRemoteEndpoint(
            of: conn,
            targetHost: cfg.targetHost,
            allowInternalTerminator: cfg.allowInternalTerminator,
            upstreamProxy: upstreamProxy,
            snapshot: snapshot
        )
        return conn
    }

    static func isIPLiteral(_ host: String) -> Bool {
        var stripped = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if stripped.hasPrefix("[") && stripped.hasSuffix("]") {
            stripped = String(stripped.dropFirst().dropLast())
        }
        if let pct = stripped.firstIndex(of: "%") {
            stripped = String(stripped[..<pct])
        }
        var ipv4 = in_addr()
        if Darwin.inet_pton(AF_INET, stripped, &ipv4) == 1 {
            return true
        }
        var ipv6 = in6_addr()
        return Darwin.inet_pton(AF_INET6, stripped, &ipv6) == 1
    }

    private static func stripBrackets(_ host: String) -> String {
        var cleaned = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("[") && cleaned.hasSuffix("]") {
            cleaned = String(cleaned.dropFirst().dropLast())
        }
        return cleaned
    }

    static func formatAuthorityHost(_ host: String) -> String {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains(":") && !(trimmed.hasPrefix("[") && trimmed.hasSuffix("]")) {
            return "[\(trimmed)]"
        }
        return trimmed
    }

    static func isLoopbackHost(_ host: String) -> Bool {
        let normalized = HostIPClassifier.normalizeHost(host)
        guard !normalized.isEmpty else { return false }
        if normalized == "localhost" || normalized.hasSuffix(".localhost") { return true }
        switch HostIPClassifier.classify(normalized) {
        case .loopback, .unspecified, .linkLocal:
            return true
        default:
            return false
        }
    }

    /// Separate from `isLoopbackHost` so local client admission keeps admitting only true loopback
    /// peers while outbound SSRF targets also block RFC1918, CGNAT, multicast, reserved, and ULA fc00::/7.
    public static func isBlockedSSRFTargetIP(_ host: String) -> Bool {
        if isLoopbackHost(host) { return true }
        switch HostIPClassifier.classify(host) {
        case .loopback, .unspecified, .linkLocal, .privateLAN, .cgnat, .multicastReserved:
            return true
        default:
            return false
        }
    }

    private static func hostMatchesProxyExceptions(_ host: String, exceptions: [String]) -> Bool {
        let lower = host.lowercased()
        for rawPattern in exceptions {
            let pattern = rawPattern.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if pattern.isEmpty { continue }
            if pattern.hasPrefix("*.") {
                let suffix = String(pattern.dropFirst(1))
                let bare = String(pattern.dropFirst(2))
                if lower == bare || lower.hasSuffix(suffix) {
                    return true
                }
            } else if lower == pattern {
                return true
            }
        }
        return false
    }

    private nonisolated static func resolvedSystemProxy(
        targetHost: String,
        listenPort: UInt16,
        hostOverrides: [String: String]
    ) -> CachedSystemProxyConfig? {
        let lowerTarget = targetHost.lowercased()
        if hostOverrides[lowerTarget] != nil || isLoopbackHost(lowerTarget) {
            return nil
        }
        let now = ContinuousClock.now
        let selected: CachedSystemProxyConfig?
        let cachedEntry = cachedSystemProxy.withLock { state -> (found: Bool, config: CachedSystemProxyConfig?) in
            guard let state, state.expiresAt > now else { return (false, nil) }
            return (true, state.config)
        }
        if cachedEntry.found {
            selected = cachedEntry.config
        } else {
            let parsed = readCurrentSystemProxyConfig()
            cachedSystemProxy.withLock {
                $0 = (parsed, now.advanced(by: .seconds(5)))
            }
            selected = parsed
        }
        guard let proxy = selected else { return nil }
        if listenPort > 0 && proxy.port == listenPort && isLoopbackHost(proxy.host) {
            return nil
        }
        if hostMatchesProxyExceptions(lowerTarget, exceptions: proxy.exceptions) {
            return nil
        }
        return proxy
    }

    private nonisolated static func readCurrentSystemProxyConfig() -> CachedSystemProxyConfig? {
        guard let ep = SystemProxyConfig.preferredUpstreamProxy(requirePort: true),
              let port = ep.port else { return nil }
        return CachedSystemProxyConfig(host: ep.host, port: port, isSOCKS: ep.isSOCKS, exceptions: ep.exceptions)
    }

    @discardableResult
    private static func applyUpstreamProxyIfAvailable(
        to params: NWParameters,
        targetHost: String,
        listenPort: UInt16,
        hostOverrides: [String: String]
    ) -> (host: String, port: UInt16)? {
        guard let proxy = resolvedSystemProxy(
            targetHost: targetHost,
            listenPort: listenPort,
            hostOverrides: hostOverrides
        ), let nwPort = NWEndpoint.Port(rawValue: proxy.port) else {
            return nil
        }
        var proxyConfig: ProxyConfiguration = proxy.isSOCKS
            ? ProxyConfiguration(socksv5Proxy: .hostPort(host: .init(proxy.host), port: nwPort))
            : ProxyConfiguration(httpCONNECTProxy: .hostPort(host: .init(proxy.host), port: nwPort))
        proxyConfig.allowFailover = false
        let privacyCtx = NWParameters.PrivacyContext(description: "MacOverMITMUpstream")
        privacyCtx.proxyConfigurations = [proxyConfig]
        params.setPrivacyContext(privacyCtx)
        return (proxy.host, proxy.port)
    }

    private nonisolated func waitForReady(
        _ connection: NWConnection,
        timeoutSeconds: Double = 15.0,
        registerInternalBridgeTerminatorPort: UInt16? = nil
    ) async throws {
        if runtimeSnapshot.withLock({ $0.stopped }) {
            connection.cancel()
            throw MITMProxyError.upstreamConnectionFailed("Server stopped")
        }
        let token = UUID()
        defer {
            unregisterShutdownConnection(token: token)
        }

        struct ReadyWaitState {
            var continuation: CheckedContinuation<Void, Error>?
            var started = false
            var cancelled = false
            var timedOut = false
            var settled = false
        }
        let waitState = Mutex(ReadyWaitState())

        let timeoutTask = Task { [weak connection] in
            try await Task.sleep(for: .seconds(timeoutSeconds))
            let result = waitState.withLock { s -> (cont: CheckedContinuation<Void, Error>?, shouldCancel: Bool) in
                s.timedOut = true
                let shouldCancel = s.started
                guard !s.settled, let cont = s.continuation else { return (nil, shouldCancel) }
                s.settled = true
                s.continuation = nil
                return (cont, shouldCancel)
            }
            if result.shouldCancel {
                connection?.cancel()
            }
            result.cont?.resume(
                throwing: MITMProxyError.upstreamConnectionFailed("Connection timed out")
            )
        }
        defer { timeoutTask.cancel() }

        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    connection.stateUpdateHandler = { state in
                        let pendingCont = waitState.withLock { s -> CheckedContinuation<Void, Error>? in
                            guard !s.settled else { return nil }
                            switch state {
                            case .ready, .failed, .cancelled, .waiting:
                                s.settled = true
                                let c = s.continuation
                                s.continuation = nil
                                return c
                            default:
                                return nil
                            }
                        }
                        guard let pendingCont else { return }
                        switch state {
                        case .ready:
                            if let termPort = registerInternalBridgeTerminatorPort,
                               let localEndpoint = connection.currentPath?.localEndpoint,
                               let localPort = Self.extractLoopbackPeerPort(from: localEndpoint) {
                                let key = (UInt32(localPort) << 16) | UInt32(termPort)
                                self.internalBridgePorts.withLock { _ = $0.insert(key) }
                            }
                            pendingCont.resume()
                        case let .waiting(error):
                            connection.cancel()
                            pendingCont.resume(
                                throwing: MITMProxyError.upstreamConnectionFailed(error.localizedDescription)
                            )
                        case let .failed(error):
                            connection.cancel()
                            pendingCont.resume(
                                throwing: MITMProxyError.upstreamConnectionFailed(error.localizedDescription)
                            )
                        case .cancelled:
                            pendingCont.resume(
                                throwing: MITMProxyError.upstreamConnectionFailed("Connection cancelled")
                            )
                        default:
                            break
                        }
                    }
                    enum ImmediateAbort { case none, cancelled, timedOut, stopped }
                    let serverStopped = runtimeSnapshot.withLock { $0.stopped }
                    let abortReason = waitState.withLock { s -> ImmediateAbort in
                        if s.cancelled || Task.isCancelled {
                            s.settled = true
                            return .cancelled
                        }
                        if s.timedOut {
                            s.settled = true
                            return .timedOut
                        }
                        if serverStopped {
                            s.settled = true
                            return .stopped
                        }
                        s.continuation = continuation
                        return .none
                    }
                    switch abortReason {
                    case .none:
                        connection.start(queue: self.queue)
                        let postStartAborted = waitState.withLock { s -> Bool in
                            s.started = true
                            return s.cancelled || s.timedOut
                        }
                        if postStartAborted {
                            connection.cancel()
                        } else {
                            registerShutdownConnection(connection, token: token)
                        }
                    case .cancelled:
                        connection.stateUpdateHandler = nil
                        connection.cancel()
                        continuation.resume(throwing: CancellationError())
                    case .timedOut:
                        connection.stateUpdateHandler = nil
                        connection.cancel()
                        continuation.resume(
                            throwing: MITMProxyError.upstreamConnectionFailed("Connection timed out")
                        )
                    case .stopped:
                        connection.stateUpdateHandler = nil
                        connection.cancel()
                        continuation.resume(
                            throwing: MITMProxyError.upstreamConnectionFailed("Server stopped")
                        )
                    }
                }
            } onCancel: {
                let result = waitState.withLock { s -> (cont: CheckedContinuation<Void, Error>?, shouldCancel: Bool) in
                    s.cancelled = true
                    let shouldCancel = s.started
                    guard !s.settled, let cont = s.continuation else { return (nil, shouldCancel) }
                    s.settled = true
                    s.continuation = nil
                    return (cont, shouldCancel)
                }
                if result.shouldCancel {
                    connection.cancel()
                }
                result.cont?.resume(throwing: CancellationError())
            }
        } catch {
            connection.cancel()
            throw error
        }
    }

    private static func hasBareCRorLF(_ string: String) -> Bool {
        string.unicodeScalars.contains { $0.value == 0x0A || $0.value == 0x0D }
    }

    private static func isValidHeaderName(_ name: String) -> Bool {
        guard !name.isEmpty else { return false }
        return name.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return v > 0x20 && v < 0x7F && v != 0x3A // printable ASCII, no space/CTL/colon
        }
    }

    static func hasDuplicateHostHeaders(_ headers: [(name: String, value: String)]) -> Bool {
        var hostCount = 0
        for header in headers where header.name.lowercased() == "host" {
            hostCount += 1
            if hostCount > 1 {
                return true
            }
        }
        return false
    }

    static func appendHeaderMapValue(_ value: String, forName name: String, into map: inout [String: String]) {
        let lowerName = name.lowercased()
        if let existingKey = map.keys.first(where: { $0.lowercased() == lowerName }),
           let existing = map[existingKey] {
            if lowerName == "set-cookie" {
                map[existingKey] = existing + "\n" + value
            } else {
                map[existingKey] = existing + ", " + value
            }
        } else {
            map[name] = value
        }
    }

    private static func appendHeaderMapValueIndexed(
        _ value: String,
        forName name: String,
        lowerToKey: inout [String: String],
        into map: inout [String: String]
    ) {
        let lowerName = name.lowercased()
        if let existingKey = lowerToKey[lowerName], let existing = map[existingKey] {
            if lowerName == "set-cookie" {
                map[existingKey] = existing + "\n" + value
            } else {
                map[existingKey] = existing + ", " + value
            }
        } else {
            lowerToKey[lowerName] = name
            map[name] = value
        }
    }

    private static func isValidMethodToken(_ method: String) -> Bool {
        guard !method.isEmpty else { return false }
        return method.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            if (v >= 0x30 && v <= 0x39) || (v >= 0x41 && v <= 0x5A) || (v >= 0x61 && v <= 0x7A) {
                return true
            }
            switch v {
            case 0x21, 0x23, 0x24, 0x25, 0x26, 0x27, 0x2A, 0x2B,
                 0x2D, 0x2E, 0x5E, 0x5F, 0x60, 0x7C, 0x7E:
                return true
            default:
                return false
            }
        }
    }

    private static func parseHTTPRequestHead(_ data: Data) -> ParsedHTTPRequestHead? {
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            return nil
        }
        let lines = text.components(separatedBy: "\r\n")
        guard let requestLine = lines.first,
              !hasBareCRorLF(requestLine),
              !requestLine.contains("\t") else { return nil }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2, parts.count <= 3 else { return nil }

        let method = String(parts[0])
        guard isValidMethodToken(method) else { return nil }
        let target = String(parts[1])
        let version = parts.count >= 3 ? String(parts[2]) : "HTTP/1.1"

        var headers: [(String, String)] = []
        headers.reserveCapacity(max(0, lines.count - 1))
        var map: [String: String] = [:]
        map.reserveCapacity(max(0, lines.count - 1))
        var lowerToKey: [String: String] = [:]
        lowerToKey.reserveCapacity(max(0, lines.count - 1))
        for line in lines.dropFirst() {
            if line.isEmpty { continue }
            guard !hasBareCRorLF(line),
                  let colon = line.firstIndex(of: ":") else {
                return nil
            }
            let name = String(line[..<colon])
            guard isValidHeaderName(name) else { return nil }
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            headers.append((name, value))
            appendHeaderMapValueIndexed(value, forName: name, lowerToKey: &lowerToKey, into: &map)
        }
        return ParsedHTTPRequestHead(
            method: method,
            target: target,
            version: version,
            headers: headers,
            headerMap: map
        )
    }

    private static func parseHTTPResponseHead(_ data: Data) -> ParsedHTTPResponseHead? {
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            return nil
        }
        let lines = text.components(separatedBy: "\r\n")
        guard let statusLine = lines.first, !hasBareCRorLF(statusLine) else { return nil }
        let parts = statusLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard parts.count >= 2, let code = Int(parts[1]) else { return nil }

        let version = String(parts[0])
        let reason = parts.count >= 3 ? String(parts[2]) : HTTPURLResponse.localizedString(forStatusCode: code)
        var headers: [(String, String)] = []
        headers.reserveCapacity(max(0, lines.count - 1))
        var map: [String: String] = [:]
        map.reserveCapacity(max(0, lines.count - 1))
        var lowerToKey: [String: String] = [:]
        lowerToKey.reserveCapacity(max(0, lines.count - 1))
        for line in lines.dropFirst() {
            if line.isEmpty { continue }
            guard !hasBareCRorLF(line),
                  let colon = line.firstIndex(of: ":") else {
                return nil
            }
            let name = String(line[..<colon])
            guard isValidHeaderName(name) else { return nil }
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            headers.append((name, value))
            appendHeaderMapValueIndexed(value, forName: name, lowerToKey: &lowerToKey, into: &map)
        }
        return ParsedHTTPResponseHead(
            statusCode: code,
            reasonPhrase: reason,
            version: version,
            headers: headers,
            headerMap: map
        )
    }

    private static func parseNonNegativeContentLength(_ raw: String) -> Int? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.unicodeScalars.allSatisfy({ $0.value >= 0x30 && $0.value <= 0x39 }),
              let length = Int(trimmed),
              length >= 0 else {
            return nil
        }
        return length
    }

    private static func validatedSingleContentLength(
        from headers: [(name: String, value: String)],
        isRequest: Bool
    ) throws -> Int? {
        let clValues = headers.filter { $0.name.lowercased() == "content-length" }.map(\.value)
        guard !clValues.isEmpty else { return nil }
        var resolvedLength: Int?
        for rawHeader in clValues {
            let parts = rawHeader.split(separator: ",", omittingEmptySubsequences: false)
            for part in parts {
                guard let parsed = parseNonNegativeContentLength(String(part)) else {
                    if isRequest {
                        throw MITMProxyError.invalidHTTPRequest("Invalid Content-Length: \(rawHeader)")
                    }
                    throw MITMProxyError.upstreamConnectionFailed("Invalid upstream Content-Length: \(rawHeader)")
                }
                if let existing = resolvedLength, existing != parsed {
                    if isRequest {
                        throw MITMProxyError.invalidHTTPRequest("Conflicting Content-Length headers")
                    }
                    throw MITMProxyError.upstreamConnectionFailed("Conflicting upstream Content-Length headers")
                }
                resolvedLength = parsed
            }
        }
        return resolvedLength
    }

    private static func parseTransferEncodingCodings(
        from headers: [(name: String, value: String)]
    ) -> [String] {
        headers
            .filter { $0.name.lowercased() == "transfer-encoding" }
            .flatMap { $0.value.split(separator: ",", omittingEmptySubsequences: false) }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
    }

    private static func determineRequestBodyFraming(
        headers: [(name: String, value: String)]
    ) throws -> HTTPBodyFraming {
        let teHeaders = headers.filter { $0.name.lowercased() == "transfer-encoding" }
        let clLength = try validatedSingleContentLength(from: headers, isRequest: true)
        if !teHeaders.isEmpty {
            // RFC 9112 §6.3: reject requests carrying both Transfer-Encoding and Content-Length (smuggling defense).
            if clLength != nil {
                throw MITMProxyError.invalidHTTPRequest(
                    "Ambiguous request with both Transfer-Encoding and Content-Length"
                )
            }
            let codings = parseTransferEncodingCodings(from: headers)
            let chunkedCount = codings.filter { $0 == "chunked" }.count
            if chunkedCount == 1 && codings.last == "chunked" {
                return .chunked
            }
            throw MITMProxyError.invalidHTTPRequest("Unsupported or invalid Transfer-Encoding")
        }
        if let clLength {
            return .contentLength(clLength)
        }
        return .none
    }

    private static func determineResponseBodyFraming(
        statusCode: Int,
        method: String,
        headers: [(name: String, value: String)]
    ) throws -> HTTPBodyFraming {
        if method.uppercased() == "HEAD" || (100..<200).contains(statusCode) || statusCode == 204 || statusCode == 304 {
            return .none
        }
        let teHeaders = headers.filter { $0.name.lowercased() == "transfer-encoding" }
        let clLength = try validatedSingleContentLength(from: headers, isRequest: false)
        if !teHeaders.isEmpty {
            let codings = parseTransferEncodingCodings(from: headers)
            let chunkedCount = codings.filter { $0 == "chunked" }.count
            if chunkedCount > 1 || (chunkedCount == 1 && codings.last != "chunked") {
                throw MITMProxyError.upstreamConnectionFailed("Invalid upstream Transfer-Encoding")
            }
            if codings.last == "chunked" {
                return .chunked
            }
            // Non-chunked Transfer-Encoding (e.g. gzip/deflate without chunked) is close-delimited per RFC 9112.
            return .closeDelimited
        }
        if let clLength {
            return .contentLength(clLength)
        }
        return .closeDelimited
    }

    private static func shouldSend100Continue(headers: [String: String]) -> Bool {
        guard let expect = headers.first(where: { $0.key.lowercased() == "expect" })?.value,
              expect.lowercased().contains("100-continue") else {
            return false
        }
        if let te = headers.first(where: { $0.key.lowercased() == "transfer-encoding" })?.value.lowercased(),
           te.contains("chunked") {
            return true
        }
        if let cl = headers.first(where: { $0.key.lowercased() == "content-length" })?.value,
           let len = parseNonNegativeContentLength(cl), len > 0 {
            return true
        }
        return false
    }

    private static func normalizeOriginPath(from target: String) -> String {
        let lower = target.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://"),
           let components = URLComponents(string: target) {
            var path = components.percentEncodedPath
            if path.isEmpty {
                path = "/"
            }
            if let query = components.percentEncodedQuery {
                path += "?" + query
            }
            return path
        }
        return target.hasPrefix("/") ? target : "/\(target)"
    }

    static func connectionTokens(from headers: [(name: String, value: String)]) -> Set<String> {
        var tokens = Set<String>()
        for header in headers where header.name.lowercased() == "connection" {
            for rawPart in header.value.split(separator: ",") {
                let token = rawPart.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !token.isEmpty {
                    tokens.insert(token)
                }
            }
        }
        return tokens
    }

    static func shouldKeepAlive(version: String, headers: [(name: String, value: String)]) -> Bool {
        let tokens = connectionTokens(from: headers)
        if tokens.contains("close") {
            return false
        }
        let upperVersion = version.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if upperVersion == "HTTP/1.0" {
            return tokens.contains("keep-alive")
        }
        if upperVersion.hasPrefix("HTTP/1.") {
            return true
        }
        return false
    }

    private static func serializeRequestHeadForUpstream(
        _ req: ParsedHTTPRequestHead,
        host: String,
        portSuffix: String,
        path: String,
        framing: HTTPBodyFraming
    ) -> Data {
        let safeMethod = NetworkRewriteEngine.sanitizeHeaderValue(req.method)
        let safePath = NetworkRewriteEngine.sanitizeHeaderValue(path)
        var headerLines = ["\(safeMethod) \(safePath) HTTP/1.1"]
        var hasHost = false
        let hasUpgradeHeader = req.headers.contains { $0.name.lowercased() == "upgrade" }
        let isWebSocketUpgrade = hasUpgradeHeader && connectionTokens(from: req.headers).contains("upgrade")
        for (name, value) in req.headers {
            let lower = name.lowercased()
            if lower == "proxy-connection" || lower == "proxy-authorization" ||
                lower == "transfer-encoding" || lower == "content-length" ||
                lower == "connection" || lower == "expect" {
                continue
            }
            guard isValidHeaderName(name) else { continue }
            if lower == "host" {
                hasHost = true
            }
            let safeValue = NetworkRewriteEngine.sanitizeHeaderValue(value)
            headerLines.append("\(name): \(safeValue)")
        }
        if !hasHost {
            let safeHost = NetworkRewriteEngine.sanitizeHeaderValue(formatAuthorityHost(host))
            headerLines.append("Host: \(safeHost)\(portSuffix)")
        }
        headerLines.append(isWebSocketUpgrade ? "Connection: Upgrade" : "Connection: keep-alive")
        switch framing {
        case .chunked:
            headerLines.append("Transfer-Encoding: chunked")
        case let .contentLength(length):
            headerLines.append("Content-Length: \(length)")
        case .none, .closeDelimited:
            let upperMethod = req.method.uppercased()
            if upperMethod == "POST" || upperMethod == "PUT" || upperMethod == "PATCH" {
                headerLines.append("Content-Length: 0")
            }
        }
        return Data((headerLines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
    }

    private static func serializeResponseHeadForClient(
        _ resp: ParsedHTTPResponseHead,
        method: String,
        framing: HTTPBodyFraming,
        clientKeepAlive: Bool = true,
        preserveTransferEncoding: Bool = false
    ) -> Data {
        let safeReason = NetworkRewriteEngine.sanitizeHeaderValue(resp.reasonPhrase)
        var headerLines = ["HTTP/1.1 \(resp.statusCode) \(safeReason)"]
        if resp.statusCode == 101 {
            for (name, value) in resp.headers {
                let lower = name.lowercased()
                if lower == "transfer-encoding" || lower == "content-length" {
                    continue
                }
                guard isValidHeaderName(name) else { continue }
                headerLines.append("\(name): \(NetworkRewriteEngine.sanitizeHeaderValue(value))")
            }
            return Data((headerLines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        }

        let isHead = method.uppercased() == "HEAD"

        for (name, value) in resp.headers {
            let lower = name.lowercased()
            if (lower == "transfer-encoding" && !preserveTransferEncoding) || lower == "connection" {
                continue
            }
            if lower == "content-length" && !isHead {
                continue
            }
            guard isValidHeaderName(name) else { continue }
            headerLines.append("\(name): \(NetworkRewriteEngine.sanitizeHeaderValue(value))")
        }

        switch framing {
        case .none:
            break
        case let .contentLength(length):
            headerLines.append("Content-Length: \(length)")
        case .chunked:
            headerLines.append("Transfer-Encoding: chunked")
        case .closeDelimited:
            break
        }

        if !(100..<200).contains(resp.statusCode) {
            let keepOpen = framing != .closeDelimited && clientKeepAlive
            headerLines.append(keepOpen ? "Connection: keep-alive" : "Connection: close")
        }
        return Data((headerLines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
    }

    private static let maxRewriteBufferBytes = 2 * 1024 * 1024

    private static func canBufferBody(framing: HTTPBodyFraming, limit: Int) -> Bool {
        switch framing {
        case .none:
            return false
        case let .contentLength(len):
            return len > 0 && len <= limit
        case .chunked, .closeDelimited:
            return true
        }
    }

    private static func drainRequestBodyBestEffort(
        framing: HTTPBodyFraming,
        stream: BufferedConnection,
        limit: Int
    ) async -> StreamCaptureSummary? {
        switch framing {
        case let .contentLength(len) where len > 0 && len <= max(limit, maxRewriteBufferBytes):
            return try? await stream.streamFixedLength(count: len, to: nil, captureLimit: limit)
        case .chunked:
            return try? await stream.streamChunkedBody(to: nil, captureLimit: limit)
        default:
            return nil
        }
    }

    private static func readBufferedBody(
        framing: HTTPBodyFraming,
        stream: BufferedConnection,
        limit: Int
    ) async throws -> StreamCaptureSummary {
        switch framing {
        case .none:
            return StreamCaptureSummary(data: Data(), truncated: false, totalBytes: 0)
        case let .contentLength(len):
            return try await stream.streamFixedLength(count: len, to: nil, captureLimit: limit)
        case .chunked:
            return try await stream.streamChunkedBody(to: nil, captureLimit: limit)
        case .closeDelimited:
            return try await stream.streamUntilEOF(to: nil, captureLimit: limit)
        }
    }

    private static func readChunkedUpToLimit(
        stream: BufferedConnection,
        limit: Int
    ) async throws -> ChunkedBufferPreRead {
        var buffered = Data()
        while true {
            guard let sizeLine = try await stream.readLine() else {
                throw MITMProxyError.upstreamConnectionFailed("Premature EOF before chunk size")
            }
            let chunkSize = try BufferedConnection.parseChunkSize(from: sizeLine)
            if chunkSize == 0 {
                try await stream.consumeChunkedTrailers()
                return .complete(buffered)
            }
            if buffered.count + chunkSize > limit {
                return .overflow(bufferedPrefix: buffered, nextChunkSize: chunkSize)
            }
            let payload = try await stream.readExact(count: chunkSize)
            let trailingCRLF = try await stream.readExact(count: 2)
            guard trailingCRLF == Data([0x0D, 0x0A]) else {
                throw MITMProxyError.invalidHTTPRequest("Missing CRLF after HTTP chunk payload")
            }
            buffered.append(payload)
        }
    }

    private static func readCloseDelimitedUpToLimit(
        stream: BufferedConnection,
        limit: Int
    ) async throws -> CloseDelimitedBufferPreRead {
        var buffered = Data()
        while true {
            let chunk = try await stream.readUpTo(maxCount: 65_536)
            if chunk.isEmpty {
                return .complete(buffered)
            }
            if buffered.count + chunk.count > limit {
                buffered.append(chunk)
                return .overflow(bufferedPrefix: buffered)
            }
            buffered.append(chunk)
        }
    }

    private static func reasonPhrase(for statusCode: Int) -> String {
        switch statusCode {
        case 200: return "OK"
        case 201: return "Created"
        case 204: return "No Content"
        case 301: return "Moved Permanently"
        case 302: return "Found"
        case 307: return "Temporary Redirect"
        case 308: return "Permanent Redirect"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 429: return "Too Many Requests"
        case 500: return "Internal Server Error"
        case 502: return "Bad Gateway"
        case 503: return "Service Unavailable"
        default: return "Status"
        }
    }

    private static func canReuseAfterSyntheticResponse(
        clientKeepAlive: Bool,
        framing: HTTPBodyFraming,
        drainedSuccessfully: Bool
    ) -> Bool {
        guard clientKeepAlive else { return false }
        switch framing {
        case .none:
            return true
        case let .contentLength(len):
            return len == 0 || drainedSuccessfully
        case .chunked:
            return drainedSuccessfully
        case .closeDelimited:
            return false
        }
    }

    private static func responseMustSuppressBody(method: String?, statusCode: Int) -> Bool {
        if method?.caseInsensitiveCompare("HEAD") == .orderedSame {
            return true
        }
        return (100..<200).contains(statusCode) || statusCode == 204 || statusCode == 304
    }

    private static func serializeSyntheticResponse(
        statusCode: Int,
        reasonPhrase customReason: String? = nil,
        headers: [(name: String, value: String)],
        body: Data,
        method: String? = nil,
        keepAlive: Bool = false
    ) -> Data {
        let suppressBody = responseMustSuppressBody(method: method, statusCode: statusCode)
        let omitContentLength = (100..<200).contains(statusCode) || statusCode == 204
        let reason = customReason ?? reasonPhrase(for: statusCode)
        var lines = ["HTTP/1.1 \(statusCode) \(reason)"]
        for (name, value) in headers {
            guard isValidHeaderName(name) else { continue }
            if omitContentLength && name.caseInsensitiveCompare("content-length") == .orderedSame {
                continue
            }
            lines.append("\(name): \(NetworkRewriteEngine.sanitizeHeaderValue(value))")
        }
        if !omitContentLength {
            lines.append("Content-Length: \(body.count)")
        }
        lines.append(keepAlive ? "Connection: keep-alive" : "Connection: close")
        var out = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        if !suppressBody {
            out.append(body)
        }
        return out
    }

    private static func simpleResponse(
        code: Int,
        reason: String,
        contentType: String = "text/plain",
        body: String,
        method: String? = nil,
        keepAlive: Bool = false
    ) -> Data {
        serializeSyntheticResponse(
            statusCode: code,
            reasonPhrase: reason,
            headers: [("Content-Type", contentType)],
            body: Data(body.utf8),
            method: method,
            keepAlive: keepAlive
        )
    }

    private static func parseHostPort(_ authority: String, defaultPort: Int) -> (host: String, port: Int) {
        let trimmed = authority.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("["), let closeBracket = trimmed.firstIndex(of: "]") {
            let host = String(trimmed[trimmed.index(after: trimmed.startIndex)..<closeBracket])
            let after = trimmed[trimmed.index(after: closeBracket)...]
            if after.hasPrefix(":"), let port = Int(after.dropFirst()) {
                return (host, port)
            }
            return (host, defaultPort)
        }
        if let colon = trimmed.lastIndex(of: ":"), let port = Int(trimmed[trimmed.index(after: colon)...]) {
            return (String(trimmed[..<colon]), port)
        }
        return (trimmed, defaultPort)
    }

    private static func resolvePlainHTTPTarget(
        _ target: String,
        headers: [String: String]
    ) -> (scheme: String, host: String, port: Int, path: String) {
        if let components = URLComponents(string: target), let host = components.host, !host.isEmpty {
            let scheme = (components.scheme?.lowercased() == "https") ? "https" : "http"
            let port = components.port ?? (scheme == "https" ? 443 : 80)
            var path = components.percentEncodedPath
            if path.isEmpty { path = "/" }
            if let query = components.percentEncodedQuery {
                path += "?" + query
            }
            return (scheme, host, port, path)
        }
        let hostHeader = headers.first { $0.key.lowercased() == "host" }?.value ?? ""
        let (host, port) = parseHostPort(hostHeader, defaultPort: 80)
        return ("http", host, port, target.hasPrefix("/") ? target : "/\(target)")
    }

    static func elapsedMs(since start: ContinuousClock.Instant) -> Double {
        let dur = start.duration(to: .now)
        return Double(dur.components.seconds) * 1000.0 + Double(dur.components.attoseconds) / 1e15
    }

    private struct WebSocketFrameTap {
        let direction: MITMWebSocketFrame.Direction
        let entryID: UUID
        let store: TrafficCaptureStore
        private var buffer = Data()
        private static let maxBufferBytes = 1024 * 1024

        mutating func feed(_ chunk: Data) {
            guard !chunk.isEmpty else { return }
            if buffer.count + chunk.count > Self.maxBufferBytes {
                buffer.removeAll(keepingCapacity: false)
                return
            }
            buffer.append(chunk)
            drainFrames()
        }

        private mutating func drainFrames() {
            while buffer.count >= 2 {
                let b0 = buffer[buffer.startIndex]
                let b1 = buffer[buffer.startIndex + 1]
                let isFin = (b0 & 0x80) != 0
                let opcode = b0 & 0x0F
                let isMasked = (b1 & 0x80) != 0
                var len64 = UInt64(b1 & 0x7F)
                var headerLen = 2

                if len64 == 126 {
                    guard buffer.count >= 4 else { return }
                    let hi = UInt64(buffer[buffer.startIndex + 2])
                    let lo = UInt64(buffer[buffer.startIndex + 3])
                    len64 = (hi << 8) | lo
                    headerLen = 4
                } else if len64 == 127 {
                    guard buffer.count >= 10 else { return }
                    var acc: UInt64 = 0
                    for idx in 0..<8 {
                        acc = (acc << 8) | UInt64(buffer[buffer.startIndex + 2 + idx])
                    }
                    len64 = acc
                    headerLen = 10
                }

                if len64 > UInt64(Self.maxBufferBytes) {
                    buffer.removeAll(keepingCapacity: false)
                    return
                }
                let payloadLen = Int(len64)
                let maskLen = isMasked ? 4 : 0
                let totalLen = headerLen + maskLen + payloadLen
                guard buffer.count >= totalLen else { return }

                let payloadStart = buffer.startIndex + headerLen + maskLen
                var payload = Data(buffer[payloadStart..<(payloadStart + payloadLen)])
                if isMasked {
                    let maskStart = buffer.startIndex + headerLen
                    let mask = [
                        buffer[maskStart],
                        buffer[maskStart + 1],
                        buffer[maskStart + 2],
                        buffer[maskStart + 3]
                    ]
                    payload.withUnsafeMutableBytes { rawBuf in
                        guard let ptr = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                        for idx in 0..<payloadLen {
                            ptr[idx] ^= mask[idx & 3]
                        }
                    }
                }

                buffer.removeFirst(totalLen)
                let isText = (opcode == 1)
                let previewText: String?
                if (opcode == 1 || opcode == 8) && !payload.isEmpty {
                    let slice = payload.prefix(4096)
                    if opcode == 8 && slice.count >= 2 {
                        let code = (UInt16(slice[slice.startIndex]) << 8) | UInt16(slice[slice.startIndex + 1])
                        let reason = String(data: slice.dropFirst(2), encoding: .utf8) ?? ""
                        previewText = "Close \(code)\(reason.isEmpty ? "" : ": \(reason)")"
                    } else {
                        previewText = String(data: slice, encoding: .utf8)
                    }
                } else {
                    previewText = nil
                }
                let hex = payload.prefix(256).map { String(format: "%02x", $0) }.joined()
                store.appendWebSocketFrame(
                    MITMWebSocketFrame(
                        direction: direction,
                        opcode: opcode,
                        isText: isText,
                        isFin: isFin,
                        payloadSize: payloadLen,
                        previewText: previewText,
                        payloadHex: hex
                    ),
                    for: entryID
                )
            }
        }
    }

    private static func pumpBidirectional(
        client: NWConnection,
        upstream: NWConnection,
        initialUpstreamBytes: Data,
        byteStore: TrafficCaptureStore? = nil,
        wsEntryID: UUID? = nil,
        initialInboundWSBytes: Data = Data()
    ) async {
        var initialOutboundTap = wsEntryID.flatMap { id in
            byteStore.map { WebSocketFrameTap(direction: .outbound, entryID: id, store: $0) }
        }
        var initialInboundTap = wsEntryID.flatMap { id in
            byteStore.map { WebSocketFrameTap(direction: .inbound, entryID: id, store: $0) }
        }
        if !initialUpstreamBytes.isEmpty {
            byteStore?.recordTxBytes(UInt64(initialUpstreamBytes.count))
            initialOutboundTap?.feed(initialUpstreamBytes)
            await sendAsync(initialUpstreamBytes, on: upstream)
        }
        if !initialInboundWSBytes.isEmpty {
            initialInboundTap?.feed(initialInboundWSBytes)
        }
        let outboundTap = initialOutboundTap
        let inboundTap = initialInboundTap
        await withTaskCancellationHandler {
            await withTaskGroup(of: Bool.self) { group in
                group.addTask {
                    await copyLoop(
                        from: client,
                        to: upstream,
                        initialTap: outboundTap
                    ) { bytes in
                        byteStore?.recordTxBytes(bytes)
                    }
                }
                group.addTask {
                    await copyLoop(
                        from: upstream,
                        to: client,
                        initialTap: inboundTap
                    ) { bytes in
                        byteStore?.recordRxBytes(bytes)
                    }
                }
                var graceTask: Task<Void, Never>?
                while let didError = await group.next() {
                    if didError {
                        graceTask?.cancel()
                        group.cancelAll()
                        client.cancel()
                        upstream.cancel()
                        break
                    }
                    if graceTask == nil {
                        graceTask = Task {
                            try? await Task.sleep(for: .seconds(5))
                            if !Task.isCancelled {
                                client.cancel()
                                upstream.cancel()
                            }
                        }
                    }
                }
                graceTask?.cancel()
                client.cancel()
                upstream.cancel()
            }
        } onCancel: {
            client.cancel()
            upstream.cancel()
        }
    }

    @discardableResult
    private static func copyLoop(
        from src: NWConnection,
        to dst: NWConnection,
        initialTap: WebSocketFrameTap? = nil,
        idleTimeoutSeconds: Double = 300.0,
        onBytesTransferred: (@Sendable (UInt64) -> Void)? = nil
    ) async -> Bool {
        var tap = initialTap
        while !Task.isCancelled {
            typealias ChunkOutcome = (data: Data?, isComplete: Bool, didError: Bool)
            let result: ChunkOutcome =
                await withTaskCancellationHandler {
                    await withCheckedContinuation { continuation in
                        let waitState = Mutex<(cont: CheckedContinuation<ChunkOutcome, Never>?, done: Bool)>(
                            (continuation, false)
                        )
                        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
                        timer.schedule(deadline: .now() + idleTimeoutSeconds)
                        timer.setEventHandler {
                            let cont = waitState.withLock { state -> CheckedContinuation<ChunkOutcome, Never>? in
                                guard !state.done else { return nil }
                                state.done = true
                                let c = state.cont
                                state.cont = nil
                                return c
                            }
                            timer.cancel()
                            if let cont {
                                src.cancel()
                                cont.resume(returning: (nil, true, true))
                            }
                        }
                        timer.resume()
                        src.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
                            timer.cancel()
                            let cont = waitState.withLock { state -> CheckedContinuation<ChunkOutcome, Never>? in
                                guard !state.done else { return nil }
                                state.done = true
                                let c = state.cont
                                state.cont = nil
                                return c
                            }
                            guard let cont else { return }
                            if error != nil {
                                cont.resume(returning: (nil, true, true))
                            } else if let data, !data.isEmpty {
                                cont.resume(returning: (data, isComplete, false))
                            } else if isComplete {
                                cont.resume(returning: (nil, true, false))
                            } else {
                                cont.resume(returning: (nil, false, true))
                            }
                        }
                    }
                } onCancel: {
                    src.cancel()
                }
            if result.didError {
                return true
            }
            if let chunk = result.data, !chunk.isEmpty {
                tap?.feed(chunk)
                let ok = await sendAsync(chunk, on: dst, isComplete: result.isComplete)
                if ok {
                    onBytesTransferred?(UInt64(chunk.count))
                }
                if !ok {
                    return true
                }
                if result.isComplete {
                    return false
                }
            } else {
                if result.isComplete {
                    _ = await sendAsync(nil, on: dst, isComplete: true)
                }
                return false
            }
        }
        return true
    }

    @discardableResult
    static func sendAsync(
        _ data: Data?,
        on connection: NWConnection,
        isComplete: Bool = false,
        timeoutSeconds: Double = 30.0
    ) async -> Bool {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let waitState = Mutex<(cont: CheckedContinuation<Bool, Never>?, done: Bool)>((continuation, false))
                let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
                timer.schedule(deadline: .now() + timeoutSeconds)
                timer.setEventHandler {
                    let cont = waitState.withLock { state -> CheckedContinuation<Bool, Never>? in
                        guard !state.done else { return nil }
                        state.done = true
                        let c = state.cont
                        state.cont = nil
                        return c
                    }
                    timer.cancel()
                    if let cont {
                        connection.cancel()
                        cont.resume(returning: false)
                    }
                }
                timer.resume()
                connection.send(
                    content: data,
                    contentContext: isComplete ? .finalMessage : .defaultMessage,
                    isComplete: isComplete,
                    completion: .contentProcessed { error in
                        timer.cancel()
                        let cont = waitState.withLock { state -> CheckedContinuation<Bool, Never>? in
                            guard !state.done else { return nil }
                            state.done = true
                            let c = state.cont
                            state.cont = nil
                            return c
                        }
                        cont?.resume(returning: error == nil)
                    }
                )
            }
        } onCancel: {
            connection.cancel()
        }
    }
}
