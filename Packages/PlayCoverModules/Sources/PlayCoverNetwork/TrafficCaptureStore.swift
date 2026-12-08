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
        var webSocketFrames: [UUID: [MITMWebSocketFrame]] = [:]
        var observers: [UUID: @Sendable ([MITMCaptureEntry]) -> Void] = [:]
        var observerOrder: [UUID] = []
        var pendingDebounceItem: DispatchWorkItem?
    }

    private static let maxObservers = 64
    private static let maxFramesPerSocket = 200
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
    private let rewrittenCountAtomic = Atomic<UInt64>(0)
    private let customMockCountAtomic = Atomic<UInt64>(0)
    private let redirectedCountAtomic = Atomic<UInt64>(0)
    private let replayedCountAtomic = Atomic<UInt64>(0)
    private let wsFrameCountAtomic = Atomic<UInt64>(0)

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

    public func statsSnapshot() -> MITMNetworkStatsSnapshot {
        let hostCounts = storage.withLock { state -> [String: Int] in
            var counts: [String: Int] = [:]
            for entry in state.entries where !entry.host.isEmpty {
                counts[entry.host, default: 0] += 1
            }
            return counts
        }
        let topHosts = hostCounts
            .sorted { lhs, rhs in
                if lhs.value != rhs.value { return lhs.value > rhs.value }
                return lhs.key < rhs.key
            }
            .prefix(8)
            .map { MITMHostStat(host: $0.key, count: $0.value) }

        return MITMNetworkStatsSnapshot(
            counters: countersSnapshot(),
            rewrittenCount: rewrittenCountAtomic.load(ordering: .relaxed),
            customMockCount: customMockCountAtomic.load(ordering: .relaxed),
            redirectedCount: redirectedCountAtomic.load(ordering: .relaxed),
            replayedCount: replayedCountAtomic.load(ordering: .relaxed),
            wsFrameCount: wsFrameCountAtomic.load(ordering: .relaxed),
            topHosts: topHosts
        )
    }

    public func append(_ entry: MITMCaptureEntry) {
        _ = totalRequestsAtomic.add(1, ordering: .relaxed)
        if entry.isReplayed {
            _ = replayedCountAtomic.add(1, ordering: .relaxed)
        }
        switch entry.disposition {
        case .blocked:
            _ = blockedCountAtomic.add(1, ordering: .relaxed)
        case .mocked200:
            _ = mock200CountAtomic.add(1, ordering: .relaxed)
        case .mocked:
            _ = customMockCountAtomic.add(1, ordering: .relaxed)
        case .redirected:
            _ = redirectedCountAtomic.add(1, ordering: .relaxed)
        case .rewritten:
            _ = rewrittenCountAtomic.add(1, ordering: .relaxed)
            _ = mitmCountAtomic.add(1, ordering: .relaxed)
        case .decrypted:
            _ = mitmCountAtomic.add(1, ordering: .relaxed)
        case .forwarded, .tunnel, .direct:
            _ = passthroughCountAtomic.add(1, ordering: .relaxed)
        case .error:
            _ = errorCountAtomic.add(1, ordering: .relaxed)
            if entry.method == "TLS" {
                _ = tlsFailureCountAtomic.add(1, ordering: .relaxed)
            }
        }

        let reqTooLarge = (entry.requestBody?.count ?? 0) > maxBodyBytes
        let respTooLarge = (entry.responseBody?.count ?? 0) > maxBodyBytes
        let clipped: MITMCaptureEntry
        if reqTooLarge || respTooLarge {
            clipped = entry.withClippedBodies(
                requestBody: reqTooLarge ? entry.requestBody?.prefix(maxBodyBytes) : entry.requestBody,
                requestBodyTruncated: reqTooLarge || entry.requestBodyTruncated,
                responseBody: respTooLarge ? entry.responseBody?.prefix(maxBodyBytes) : entry.responseBody,
                responseBodyTruncated: respTooLarge || entry.responseBodyTruncated
            )
        } else {
            clipped = entry
        }

        storage.withLock { state in
            state.entries.append(clipped)
            if state.entries.count > maxEntries {
                let overflow = state.entries.count - maxEntries
                for evicted in state.entries.prefix(overflow) {
                    state.webSocketFrames.removeValue(forKey: evicted.id)
                }
                state.entries.removeFirst(overflow)
            }
            scheduleFlushLocked(&state)
        }
    }

    public func appendWebSocketFrame(_ frame: MITMWebSocketFrame, for entryID: UUID) {
        _ = wsFrameCountAtomic.add(1, ordering: .relaxed)
        storage.withLock { state in
            var frames = state.webSocketFrames[entryID] ?? []
            frames.append(frame)
            if frames.count > Self.maxFramesPerSocket {
                frames.removeFirst(frames.count - Self.maxFramesPerSocket)
            }
            state.webSocketFrames[entryID] = frames
        }
    }

    public func webSocketFrames(for entryID: UUID) -> [MITMWebSocketFrame] {
        storage.withLock { $0.webSocketFrames[entryID] ?? [] }
    }

    private func scheduleFlushLocked(_ state: inout Storage) {
        guard !state.observers.isEmpty else { return }
        if state.pendingDebounceItem == nil {
            let item = DispatchWorkItem { [weak self] in
                self?.flushDebouncedObservers()
            }
            state.pendingDebounceItem = item
            debounceQueue.asyncAfter(deadline: .now() + Self.debounceIntervalSeconds, execute: item)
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

    public func entry(id: UUID) -> MITMCaptureEntry? {
        storage.withLock { state in
            state.entries.first { $0.id == id }
        }
    }

    public func clear() {
        let observers = storage.withLock { state -> [@Sendable ([MITMCaptureEntry]) -> Void] in
            state.pendingDebounceItem?.cancel()
            state.pendingDebounceItem = nil
            state.entries.removeAll(keepingCapacity: true)
            state.webSocketFrames.removeAll(keepingCapacity: true)
            return Array(state.observers.values)
        }
        for observer in observers {
            observer([])
        }
    }

    public func exportHAR(appVersion: String = "1.3.0-alpha2", redactSensitive: Bool = true) throws -> Data {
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
