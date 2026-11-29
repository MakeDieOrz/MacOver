import Foundation
import Synchronization

public struct NetworkTrafficCountersSnapshot: Codable, Equatable, Sendable {
    public let bundleID: String
    public let rxBytesTotal: UInt64
    public let txBytesTotal: UInt64
    public let activeConnections: Int
    public let totalRequests: UInt64
    public let blockedCount: UInt64
    public let mock200Count: UInt64
    public let mitmCount: UInt64
    public let passthroughCount: UInt64
    public let tlsFailureCount: UInt64
    public let errorCount: UInt64

    public init(
        bundleID: String,
        rxBytesTotal: UInt64 = 0,
        txBytesTotal: UInt64 = 0,
        activeConnections: Int = 0,
        totalRequests: UInt64 = 0,
        blockedCount: UInt64 = 0,
        mock200Count: UInt64 = 0,
        mitmCount: UInt64 = 0,
        passthroughCount: UInt64 = 0,
        tlsFailureCount: UInt64 = 0,
        errorCount: UInt64 = 0
    ) {
        self.bundleID = bundleID
        self.rxBytesTotal = rxBytesTotal
        self.txBytesTotal = txBytesTotal
        self.activeConnections = activeConnections
        self.totalRequests = totalRequests
        self.blockedCount = blockedCount
        self.mock200Count = mock200Count
        self.mitmCount = mitmCount
        self.passthroughCount = passthroughCount
        self.tlsFailureCount = tlsFailureCount
        self.errorCount = errorCount
    }
}

public final class TrafficCaptureStore: Sendable {
    public let bundleID: String
    public let maxEntries: Int
    public let maxBodyBytes: Int

    private struct Storage {
        var entries: [MITMCaptureEntry] = []
        var observers: [UUID: @Sendable ([MITMCaptureEntry]) -> Void] = [:]
        var observerOrder: [UUID] = []
        var pendingDebounceItem: DispatchWorkItem?
    }

    private static let maxObservers = 64
    private static let debounceIntervalSeconds: TimeInterval = 0.25
    private let storage = Mutex<Storage>(Storage())
    private let debounceQueue = DispatchQueue(label: "app.makedie.MacOver.TrafficCaptureDebounce")

    private let rxBytesAtomic = Atomic<UInt64>(0)
    private let txBytesAtomic = Atomic<UInt64>(0)
    private let activeConnectionsAtomic = Atomic<Int>(0)
    private let totalRequestsAtomic = Atomic<UInt64>(0)
    private let blockedCountAtomic = Atomic<UInt64>(0)
    private let mock200CountAtomic = Atomic<UInt64>(0)
    private let mitmCountAtomic = Atomic<UInt64>(0)
    private let passthroughCountAtomic = Atomic<UInt64>(0)
    private let tlsFailureCountAtomic = Atomic<UInt64>(0)
    private let errorCountAtomic = Atomic<UInt64>(0)

    public init(bundleID: String, maxEntries: Int = 2000, maxBodyBytes: Int = 512 * 1024) {
        self.bundleID = bundleID
        self.maxEntries = max(1, maxEntries)
        self.maxBodyBytes = max(1024, maxBodyBytes)
    }

    public func recordRxBytes(_ count: UInt64) {
        guard count > 0 else { return }
        _ = rxBytesAtomic.add(count, ordering: .relaxed)
    }

    public func recordTxBytes(_ count: UInt64) {
        guard count > 0 else { return }
        _ = txBytesAtomic.add(count, ordering: .relaxed)
    }

    public func incrementActiveConnections() {
        _ = activeConnectionsAtomic.add(1, ordering: .relaxed)
    }

    public func decrementActiveConnections() {
        var cur = activeConnectionsAtomic.load(ordering: .relaxed)
        while cur > 0 {
            let (exchanged, next) = activeConnectionsAtomic.compareExchange(
                expected: cur,
                desired: cur - 1,
                ordering: .relaxed
            )
            if exchanged { return }
            cur = next
        }
    }

    public func countersSnapshot() -> NetworkTrafficCountersSnapshot {
        NetworkTrafficCountersSnapshot(
            bundleID: bundleID,
            rxBytesTotal: rxBytesAtomic.load(ordering: .relaxed),
            txBytesTotal: txBytesAtomic.load(ordering: .relaxed),
            activeConnections: max(0, activeConnectionsAtomic.load(ordering: .relaxed)),
            totalRequests: totalRequestsAtomic.load(ordering: .relaxed),
            blockedCount: blockedCountAtomic.load(ordering: .relaxed),
            mock200Count: mock200CountAtomic.load(ordering: .relaxed),
            mitmCount: mitmCountAtomic.load(ordering: .relaxed),
            passthroughCount: passthroughCountAtomic.load(ordering: .relaxed),
            tlsFailureCount: tlsFailureCountAtomic.load(ordering: .relaxed),
            errorCount: errorCountAtomic.load(ordering: .relaxed)
        )
    }

    public func append(_ entry: MITMCaptureEntry) {
        _ = totalRequestsAtomic.add(1, ordering: .relaxed)
        switch entry.disposition {
        case .blocked:
            _ = blockedCountAtomic.add(1, ordering: .relaxed)
        case .mocked200:
            _ = mock200CountAtomic.add(1, ordering: .relaxed)
        case .decrypted:
            _ = mitmCountAtomic.add(1, ordering: .relaxed)
        case .forwarded, .tunnel:
            _ = passthroughCountAtomic.add(1, ordering: .relaxed)
        case .error:
            _ = errorCountAtomic.add(1, ordering: .relaxed)
            if entry.method == "TLS" {
                _ = tlsFailureCountAtomic.add(1, ordering: .relaxed)
            }
        }

        var clipped = entry
        if let reqBody = clipped.requestBody, reqBody.count > maxBodyBytes {
            clipped = MITMCaptureEntry(
                id: clipped.id,
                timestamp: clipped.timestamp,
                bundleID: clipped.bundleID,
                method: clipped.method,
                scheme: clipped.scheme,
                host: clipped.host,
                port: clipped.port,
                path: clipped.path,
                urlString: clipped.urlString,
                requestHeaders: clipped.requestHeaders,
                requestBody: reqBody.prefix(maxBodyBytes),
                requestBodyTruncated: true,
                statusCode: clipped.statusCode,
                responseHeaders: clipped.responseHeaders,
                responseBody: clipped.responseBody,
                responseBodyTruncated: clipped.responseBodyTruncated,
                durationMs: clipped.durationMs,
                disposition: clipped.disposition,
                errorDescription: clipped.errorDescription
            )
        }
        if let respBody = clipped.responseBody, respBody.count > maxBodyBytes {
            clipped = MITMCaptureEntry(
                id: clipped.id,
                timestamp: clipped.timestamp,
                bundleID: clipped.bundleID,
                method: clipped.method,
                scheme: clipped.scheme,
                host: clipped.host,
                port: clipped.port,
                path: clipped.path,
                urlString: clipped.urlString,
                requestHeaders: clipped.requestHeaders,
                requestBody: clipped.requestBody,
                requestBodyTruncated: clipped.requestBodyTruncated,
                statusCode: clipped.statusCode,
                responseHeaders: clipped.responseHeaders,
                responseBody: respBody.prefix(maxBodyBytes),
                responseBodyTruncated: true,
                durationMs: clipped.durationMs,
                disposition: clipped.disposition,
                errorDescription: clipped.errorDescription
            )
        }

        storage.withLock { state in
            state.entries.append(clipped)
            if state.entries.count > maxEntries {
                state.entries.removeFirst(state.entries.count - maxEntries)
            }
            guard !state.observers.isEmpty else { return }
            if state.pendingDebounceItem == nil {
                let item = DispatchWorkItem { [weak self] in
                    self?.flushDebouncedObservers()
                }
                state.pendingDebounceItem = item
                debounceQueue.asyncAfter(deadline: .now() + Self.debounceIntervalSeconds, execute: item)
            }
        }
    }

    private func flushDebouncedObservers() {
        let (snapshot, observers) = storage.withLock { state -> (
            [MITMCaptureEntry], [@Sendable ([MITMCaptureEntry]) -> Void]
        ) in
            state.pendingDebounceItem = nil
            return (state.entries, Array(state.observers.values))
        }
        for observer in observers {
            observer(snapshot)
        }
    }

    public func entries() -> [MITMCaptureEntry] {
        storage.withLock { $0.entries }
    }

    public func clear() {
        let observers = storage.withLock { state -> [@Sendable ([MITMCaptureEntry]) -> Void] in
            state.pendingDebounceItem?.cancel()
            state.pendingDebounceItem = nil
            state.entries.removeAll(keepingCapacity: true)
            return Array(state.observers.values)
        }
        for observer in observers {
            observer([])
        }
    }

    public func exportHAR(appVersion: String = "1.0.8", redactSensitive: Bool = true) throws -> Data {
        try HARExporter.export(entries: entries(), appVersion: appVersion, redactSensitive: redactSensitive)
    }

    public func updates() -> AsyncStream<[MITMCaptureEntry]> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let token = UUID()
            let initial = storage.withLock { state -> [MITMCaptureEntry] in
                state.observers[token] = { snapshot in
                    continuation.yield(snapshot)
                }
                state.observerOrder.append(token)
                while state.observerOrder.count > Self.maxObservers {
                    let evicted = state.observerOrder.removeFirst()
                    state.observers.removeValue(forKey: evicted)
                }
                return state.entries
            }
            continuation.yield(initial)
            continuation.onTermination = { [weak self] _ in
                self?.storage.withLock { state in
                    _ = state.observers.removeValue(forKey: token)
                    state.observerOrder.removeAll { $0 == token }
                }
            }
        }
    }
}
