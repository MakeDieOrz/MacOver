import Foundation
import PlayCoverCore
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

public struct MITMCaptureSnapshot: Sendable {
    public let entries: [MITMCaptureEntry]
    public let revision: UInt64

    public init(entries: [MITMCaptureEntry], revision: UInt64) {
        self.entries = entries
        self.revision = revision
    }
}

public final class TrafficCaptureStore: Sendable {
    public let bundleID: String
    public let maxEntries: Int
    public let maxBodyBytes: Int
    public let maxTotalBodyBytes: Int

    private struct ObserverEntry {
        let yield: @Sendable (MITMCaptureSnapshot) -> Void
        let finish: @Sendable () -> Void
    }

    private struct Storage {
        var entries: [MITMCaptureEntry] = []
        var headIndex: Int = 0
        var bodyEvictIndex: Int = 0
        var totalBodyBytes: Int = 0
        var entryByID: [UUID: MITMCaptureEntry] = [:]
        var hostCounts: [String: Int] = [:]
        var webSocketFrames: [UUID: RingBuffer<MITMWebSocketFrame>] = [:]
        var webSocketOrder: [UUID] = []
        var observers: [UUID: ObserverEntry] = [:]
        var observerOrder: [UUID] = []
        var pendingDebounceItem: DispatchWorkItem?

        func activeEntries() -> [MITMCaptureEntry] {
            headIndex == 0 ? entries : Array(entries[headIndex...])
        }
    }

    private static let defaultMaxTotalBodyBytes = 64 * 1024 * 1024
    private static let maxObservers = 64
    private static let maxFramesPerSocket = 200
    private static let debounceIntervalSeconds: TimeInterval = 0.25
    private let storage = Mutex<Storage>(Storage())
    private let debounceQueue = DispatchQueue(label: "app.makedie.MacOver.TrafficCaptureDebounce")

    private let revisionAtomic = Atomic<UInt64>(0)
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

    public init(
        bundleID: String,
        maxEntries: Int = 2000,
        maxBodyBytes: Int = 512 * 1024,
        maxTotalBodyBytes: Int = 64 * 1024 * 1024
    ) {
        self.bundleID = bundleID
        self.maxEntries = max(1, maxEntries)
        self.maxBodyBytes = max(1024, maxBodyBytes)
        self.maxTotalBodyBytes = max(1024, maxTotalBodyBytes)
    }

    private static func entryBodyBytes(_ entry: MITMCaptureEntry) -> Int {
        (entry.requestBody?.count ?? 0)
            + (entry.responseBody?.count ?? 0)
            + (entry.originalRequestBody?.count ?? 0)
            + (entry.originalResponseBody?.count ?? 0)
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

    public var revision: UInt64 {
        revisionAtomic.load(ordering: .relaxed)
    }

    public func statsSnapshot() -> MITMNetworkStatsSnapshot {
        let hostCounts = storage.withLock { $0.hostCounts }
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
        let origReqTooLarge = (entry.originalRequestBody?.count ?? 0) > maxBodyBytes
        let origRespTooLarge = (entry.originalResponseBody?.count ?? 0) > maxBodyBytes
        let clipped: MITMCaptureEntry
        if reqTooLarge || respTooLarge || origReqTooLarge || origRespTooLarge {
            clipped = entry.withClippedBodies(
                requestBody: reqTooLarge ? entry.requestBody?.prefix(maxBodyBytes) : entry.requestBody,
                requestBodyTruncated: reqTooLarge || entry.requestBodyTruncated,
                responseBody: respTooLarge ? entry.responseBody?.prefix(maxBodyBytes) : entry.responseBody,
                responseBodyTruncated: respTooLarge || entry.responseBodyTruncated,
                originalRequestBody: origReqTooLarge
                    ? .some(entry.originalRequestBody?.prefix(maxBodyBytes))
                    : nil,
                originalResponseBody: origRespTooLarge
                    ? .some(entry.originalResponseBody?.prefix(maxBodyBytes))
                    : nil
            )
        } else {
            clipped = entry
        }

        storage.withLock { state in
            state.entries.append(clipped)
            state.entryByID[clipped.id] = clipped
            state.totalBodyBytes += Self.entryBodyBytes(clipped)
            if !clipped.host.isEmpty {
                state.hostCounts[clipped.host, default: 0] += 1
            }
            while state.entries.count - state.headIndex > maxEntries {
                let evicted = state.entries[state.headIndex]
                state.headIndex += 1
                state.bodyEvictIndex = max(state.headIndex, state.bodyEvictIndex)
                state.totalBodyBytes = max(0, state.totalBodyBytes - Self.entryBodyBytes(evicted))
                if state.webSocketFrames.removeValue(forKey: evicted.id) != nil {
                    state.webSocketOrder.removeAll { $0 == evicted.id }
                }
                state.entryByID.removeValue(forKey: evicted.id)
                if !evicted.host.isEmpty, let prev = state.hostCounts[evicted.host] {
                    if prev <= 1 {
                        state.hostCounts.removeValue(forKey: evicted.host)
                    } else {
                        state.hostCounts[evicted.host] = prev - 1
                    }
                }
            }
            while state.totalBodyBytes > maxTotalBodyBytes,
                  state.bodyEvictIndex < state.entries.count - 1 {
                let idx = state.bodyEvictIndex
                state.bodyEvictIndex += 1
                let target = state.entries[idx]
                let freedBytes = Self.entryBodyBytes(target)
                guard freedBytes > 0 else { continue }
                let reqWasStripped = target.requestBody?.isEmpty == false
                    || target.originalRequestBody?.isEmpty == false
                let respWasStripped = target.responseBody?.isEmpty == false
                    || target.originalResponseBody?.isEmpty == false
                let stripped = target.withClippedBodies(
                    requestBody: nil,
                    requestBodyTruncated: target.requestBodyTruncated || reqWasStripped,
                    responseBody: nil,
                    responseBodyTruncated: target.responseBodyTruncated || respWasStripped,
                    originalRequestBody: .some(nil),
                    originalResponseBody: .some(nil)
                )
                state.entries[idx] = stripped
                state.entryByID[stripped.id] = stripped
                state.totalBodyBytes = max(0, state.totalBodyBytes - freedBytes)
            }
            if state.headIndex >= max(64, maxEntries / 2) {
                state.entries.removeFirst(state.headIndex)
                state.bodyEvictIndex = max(0, state.bodyEvictIndex - state.headIndex)
                state.headIndex = 0
            }
            _ = revisionAtomic.add(1, ordering: .relaxed)
            scheduleFlushLocked(&state)
        }
    }

    public func appendWebSocketFrame(_ frame: MITMWebSocketFrame, for entryID: UUID) {
        _ = wsFrameCountAtomic.add(1, ordering: .relaxed)
        storage.withLock { state in
            if state.webSocketFrames[entryID] == nil {
                let socketCap = max(maxEntries, 64)
                while state.webSocketFrames.count >= socketCap, !state.webSocketOrder.isEmpty {
                    let evictedID = state.webSocketOrder.removeFirst()
                    state.webSocketFrames.removeValue(forKey: evictedID)
                }
                state.webSocketOrder.append(entryID)
            }
            var ring = state.webSocketFrames[entryID]
                ?? RingBuffer<MITMWebSocketFrame>(capacity: Self.maxFramesPerSocket)
            ring.append(frame)
            state.webSocketFrames[entryID] = ring
        }
    }

    public func webSocketFrames(for entryID: UUID) -> [MITMWebSocketFrame] {
        storage.withLock { $0.webSocketFrames[entryID]?.orderedElements() ?? [] }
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
            MITMCaptureSnapshot, [@Sendable (MITMCaptureSnapshot) -> Void]
        ) in
            state.pendingDebounceItem = nil
            let rev = revisionAtomic.load(ordering: .relaxed)
            let snap = MITMCaptureSnapshot(entries: state.activeEntries(), revision: rev)
            return (snap, state.observers.values.map(\.yield))
        }
        for observer in observers {
            observer(snapshot)
        }
    }

    public func entries() -> [MITMCaptureEntry] {
        storage.withLock { $0.activeEntries() }
    }

    public func snapshot() -> MITMCaptureSnapshot {
        storage.withLock { state in
            MITMCaptureSnapshot(
                entries: state.activeEntries(),
                revision: revisionAtomic.load(ordering: .relaxed)
            )
        }
    }

    public func entry(id: UUID) -> MITMCaptureEntry? {
        storage.withLock { $0.entryByID[id] }
    }

    public func clear() {
        let (snapshot, observers) = storage.withLock { state -> (
            MITMCaptureSnapshot, [@Sendable (MITMCaptureSnapshot) -> Void]
        ) in
            state.pendingDebounceItem?.cancel()
            state.pendingDebounceItem = nil
            state.entries.removeAll(keepingCapacity: true)
            state.headIndex = 0
            state.bodyEvictIndex = 0
            state.totalBodyBytes = 0
            state.entryByID.removeAll(keepingCapacity: true)
            state.hostCounts.removeAll(keepingCapacity: true)
            state.webSocketFrames.removeAll(keepingCapacity: true)
            state.webSocketOrder.removeAll(keepingCapacity: true)
            let rev = revisionAtomic.add(1, ordering: .relaxed).newValue
            return (MITMCaptureSnapshot(entries: [], revision: rev), state.observers.values.map(\.yield))
        }
        for observer in observers {
            observer(snapshot)
        }
    }

    public func exportHAR(appVersion: String = "1.3.0-rc3", redactSensitive: Bool = true) throws -> Data {
        try HARExporter.export(entries: entries(), appVersion: appVersion, redactSensitive: redactSensitive)
    }

    public func updates() -> AsyncStream<[MITMCaptureEntry]> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let token = UUID()
            let (initial, evictedFinishes) = storage.withLock { state -> (
                MITMCaptureSnapshot, [@Sendable () -> Void]
            ) in
                state.observers[token] = ObserverEntry(
                    yield: { snapshot in continuation.yield(snapshot.entries) },
                    finish: { continuation.finish() }
                )
                state.observerOrder.append(token)
                var finishes: [@Sendable () -> Void] = []
                while state.observerOrder.count > Self.maxObservers {
                    let evicted = state.observerOrder.removeFirst()
                    if let removed = state.observers.removeValue(forKey: evicted) {
                        finishes.append(removed.finish)
                    }
                }
                return (
                    MITMCaptureSnapshot(
                        entries: state.activeEntries(),
                        revision: revisionAtomic.load(ordering: .relaxed)
                    ),
                    finishes
                )
            }
            for finish in evictedFinishes {
                finish()
            }
            continuation.yield(initial.entries)
            continuation.onTermination = { [weak self] _ in
                self?.storage.withLock { state in
                    _ = state.observers.removeValue(forKey: token)
                    state.observerOrder.removeAll { $0 == token }
                }
            }
        }
    }

    public func snapshotUpdates() -> AsyncStream<MITMCaptureSnapshot> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let token = UUID()
            let (initial, evictedFinishes) = storage.withLock { state -> (
                MITMCaptureSnapshot, [@Sendable () -> Void]
            ) in
                state.observers[token] = ObserverEntry(
                    yield: { snapshot in continuation.yield(snapshot) },
                    finish: { continuation.finish() }
                )
                state.observerOrder.append(token)
                var finishes: [@Sendable () -> Void] = []
                while state.observerOrder.count > Self.maxObservers {
                    let evicted = state.observerOrder.removeFirst()
                    if let removed = state.observers.removeValue(forKey: evicted) {
                        finishes.append(removed.finish)
                    }
                }
                return (
                    MITMCaptureSnapshot(
                        entries: state.activeEntries(),
                        revision: revisionAtomic.load(ordering: .relaxed)
                    ),
                    finishes
                )
            }
            for finish in evictedFinishes {
                finish()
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
