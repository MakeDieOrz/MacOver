import Foundation
import Observation

/// Observable MainActor facade holding live telemetry, shield summaries, storage, GPU, and crash diagnostics.
@MainActor
@Observable
public final class TelemetryStore {
    public struct AggregateSummary: Sendable, Equatable {
        public let runningCount: Int
        public let totalGuestCPUPercent: Double
        public let totalMemoryBytes: UInt64
        public let averageFPS: Double
        public let activeThreads: Int
        public let rxBytesPerSec: UInt64
        public let txBytesPerSec: UInt64
        public let totalShieldHits: UInt64

        public init(
            runningCount: Int = 0,
            totalGuestCPUPercent: Double = 0,
            totalMemoryBytes: UInt64 = 0,
            averageFPS: Double = 0,
            activeThreads: Int = 0,
            rxBytesPerSec: UInt64 = 0,
            txBytesPerSec: UInt64 = 0,
            totalShieldHits: UInt64 = 0
        ) {
            self.runningCount = runningCount
            self.totalGuestCPUPercent = totalGuestCPUPercent
            self.totalMemoryBytes = totalMemoryBytes
            self.averageFPS = averageFPS
            self.activeThreads = activeThreads
            self.rxBytesPerSec = rxBytesPerSec
            self.txBytesPerSec = txBytesPerSec
            self.totalShieldHits = totalShieldHits
        }
    }

    @MainActor
    @Observable
    public final class BundleChannel {
        public let bundleID: String
        public internal(set) var snapshot: AppTelemetrySnapshot?
        public internal(set) var history: [TelemetryHistoryPoint] = []

        public init(bundleID: String) {
            self.bundleID = bundleID
        }
    }

    public var snapshots: [String: AppTelemetrySnapshot] = [:]
    public var histories: [String: [TelemetryHistoryPoint]] = [:]
    public var storageBreakdowns: [String: AppStorageBreakdown] = [:]
    public var crashSummaries: [String: [IPSCrashSummary]] = [:]
    public var recentGlobalCrashes: [IPSCrashSummary] = []
    public var hostGPU: HostGPUMetrics = HostGPUMetrics()
    public var alerts: [TelemetryHealthAlert] = []
    public var isStreamingPaused: Bool = false
    public private(set) var cachedSummary: AggregateSummary = AggregateSummary()

    @ObservationIgnored private var channels: [String: BundleChannel] = [:]

    public init() {}

    public func channel(for bundleID: String) -> BundleChannel {
        if let existing = channels[bundleID] {
            return existing
        }
        let created = BundleChannel(bundleID: bundleID)
        created.snapshot = snapshots[bundleID]
        created.history = histories[bundleID] ?? []
        channels[bundleID] = created
        return created
    }

    public func snapshot(for bundleID: String) -> AppTelemetrySnapshot? {
        snapshots[bundleID]
    }

    public func history(for bundleID: String) -> [TelemetryHistoryPoint] {
        histories[bundleID] ?? []
    }

    public func storage(for bundleID: String) -> AppStorageBreakdown? {
        storageBreakdowns[bundleID]
    }

    public func crashes(for bundleID: String) -> [IPSCrashSummary] {
        crashSummaries[bundleID] ?? []
    }

    public func aggregateSummary() -> AggregateSummary {
        cachedSummary
    }

    private static func computeAggregateSummary(_ snapshots: [String: AppTelemetrySnapshot]) -> AggregateSummary {
        let active = snapshots.values.filter { $0.pid != nil }
        guard !active.isEmpty else {
            return AggregateSummary()
        }
        var cpuSum = 0.0
        var memSum: UInt64 = 0
        var fpsSum = 0.0
        var fpsCount = 0
        var threads = 0
        var rxRate: UInt64 = 0
        var txRate: UInt64 = 0
        var shieldSum: UInt64 = 0

        for snap in active {
            if let tier0 = snap.tier0 {
                cpuSum += tier0.cpuPercent
                memSum = memSum.addingReportingOverflow(tier0.physFootprintBytes).overflow
                    ? .max : memSum + tier0.physFootprintBytes
                threads += tier0.threadCount
            }
            if let tier1 = snap.tier1, tier1.presentedFps > 0 {
                fpsSum += tier1.presentedFps
                fpsCount += 1
            }
            if let net = snap.network {
                rxRate = rxRate.addingReportingOverflow(net.rxBytesPerSec).overflow
                    ? .max : rxRate + net.rxBytesPerSec
                txRate = txRate.addingReportingOverflow(net.txBytesPerSec).overflow
                    ? .max : txRate + net.txBytesPerSec
            }
            shieldSum = shieldSum.addingReportingOverflow(snap.totalShieldHits).overflow
                ? .max : shieldSum + snap.totalShieldHits
        }

        let avgFPS = fpsCount > 0 ? fpsSum / Double(fpsCount) : 0
        return AggregateSummary(
            runningCount: active.count,
            totalGuestCPUPercent: cpuSum,
            totalMemoryBytes: memSum,
            averageFPS: avgFPS,
            activeThreads: threads,
            rxBytesPerSec: rxRate,
            txBytesPerSec: txRate,
            totalShieldHits: shieldSum
        )
    }

    private static func areSnapshotsSemanticallyEqual(
        _ lhs: [String: AppTelemetrySnapshot],
        _ rhs: [String: AppTelemetrySnapshot]
    ) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for (key, leftValue) in lhs {
            guard let rightValue = rhs[key], leftValue.isSemanticallyEqual(to: rightValue) else {
                return false
            }
        }
        return true
    }

    private static func isSnapshotEqual(_ lhs: AppTelemetrySnapshot?, _ rhs: AppTelemetrySnapshot?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil):
            return true
        case let (left?, right?):
            return left.isSemanticallyEqual(to: right)
        default:
            return false
        }
    }

    internal func applyUpdate(
        snapshots: [String: AppTelemetrySnapshot],
        histories: [String: [TelemetryHistoryPoint]],
        hostGPU: HostGPUMetrics,
        alerts: [TelemetryHealthAlert]
    ) {
        guard !isStreamingPaused else { return }
        let snapshotsChanged = !Self.areSnapshotsSemanticallyEqual(self.snapshots, snapshots)
        let historiesChanged = (self.histories != histories)
        if snapshotsChanged {
            self.snapshots = snapshots
            self.cachedSummary = Self.computeAggregateSummary(snapshots)
        }
        if historiesChanged {
            self.histories = histories
        }
        if !self.hostGPU.isSemanticallyEqual(to: hostGPU) {
            self.hostGPU = hostGPU
        }
        if self.alerts != alerts {
            self.alerts = alerts
        }
        if snapshotsChanged || historiesChanged {
            for (bundleID, chan) in channels {
                let nextSnap = snapshots[bundleID]
                if !Self.isSnapshotEqual(chan.snapshot, nextSnap) {
                    chan.snapshot = nextSnap
                }
                let nextHist = histories[bundleID] ?? []
                if chan.history != nextHist {
                    chan.history = nextHist
                }
            }
        }
    }

    internal func applyStorage(_ breakdown: AppStorageBreakdown) {
        storageBreakdowns[breakdown.bundleID] = breakdown
    }

    internal func applyCrashes(_ crashes: [IPSCrashSummary], bundleID: String?) {
        if let bundleID, !bundleID.isEmpty {
            crashSummaries[bundleID] = crashes
        } else {
            recentGlobalCrashes = crashes
            var grouped: [String: [IPSCrashSummary]] = [:]
            for crash in crashes {
                grouped[crash.bundleID, default: []].append(crash)
            }
            for (bid, list) in grouped {
                crashSummaries[bid] = list
            }
        }
    }
}
