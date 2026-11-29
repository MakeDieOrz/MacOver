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

    public var snapshots: [String: AppTelemetrySnapshot] = [:]
    public var histories: [String: [TelemetryHistoryPoint]] = [:]
    public var storageBreakdowns: [String: AppStorageBreakdown] = [:]
    public var crashSummaries: [String: [IPSCrashSummary]] = [:]
    public var recentGlobalCrashes: [IPSCrashSummary] = []
    public var hostGPU: HostGPUMetrics = HostGPUMetrics()
    public var alerts: [TelemetryHealthAlert] = []
    public var isStreamingPaused: Bool = false

    public init() {}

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
                memSum += tier0.physFootprintBytes
                threads += tier0.threadCount
            }
            if let tier1 = snap.tier1, tier1.presentedFps > 0 {
                fpsSum += tier1.presentedFps
                fpsCount += 1
            }
            if let net = snap.network {
                rxRate += net.rxBytesPerSec
                txRate += net.txBytesPerSec
            }
            shieldSum += snap.totalShieldHits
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

    internal func applyUpdate(
        snapshots: [String: AppTelemetrySnapshot],
        histories: [String: [TelemetryHistoryPoint]],
        hostGPU: HostGPUMetrics,
        alerts: [TelemetryHealthAlert]
    ) {
        guard !isStreamingPaused else { return }
        self.snapshots = snapshots
        self.histories = histories
        self.hostGPU = hostGPU
        self.alerts = alerts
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
