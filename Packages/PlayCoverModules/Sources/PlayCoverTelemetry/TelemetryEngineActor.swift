import Foundation
import PlayCoverNetwork

/// Adaptive background sampler combining Tier 0, GPU, Tier 1 SHM, Network counters, Storage, and IPS crashes.
public actor TelemetryEngineActor {
    public struct TrackedProcess: Sendable {
        public let bundleID: String
        public let pid: Int32
        public let defaultSpoofedRamBytes: UInt64
        public let shmPathOverride: String?
        public let captureStore: TrafficCaptureStore?
        public let isMITMActive: Bool

        public init(
            bundleID: String,
            pid: Int32,
            defaultSpoofedRamBytes: UInt64 = 0,
            shmPathOverride: String? = nil,
            captureStore: TrafficCaptureStore? = nil,
            isMITMActive: Bool = false
        ) {
            self.bundleID = bundleID
            self.pid = pid
            self.defaultSpoofedRamBytes = defaultSpoofedRamBytes
            self.shmPathOverride = shmPathOverride
            self.captureStore = captureStore
            self.isMITMActive = isMITMActive
        }
    }

    private struct LaunchMetadata: Sendable {
        var durationMs: Double
        var usedFastPath: Bool
    }

    private struct PrevNetSample: Sendable {
        var rx: UInt64
        var tx: UInt64
        var sampledAt: Date
    }

    private struct PrevProbesSample: Sendable {
        var probes: [UInt64]
        var sampledAt: Date
    }

    private struct NetFlowCursor: Sendable {
        var pid: Int32
        var lastSeq: UInt64
    }

    private let store: TelemetryStore
    private let storageAnalyzer: AppStorageAnalyzer
    private let crashReportsDirectory: URL

    private var trackedProcesses: [String: TrackedProcess] = [:]
    private var launchMetadataByBundle: [String: LaunchMetadata] = [:]
    private var rusagePrevByPID: [Int32: PreviousProcessSample] = [:]
    private var probesPrevByBundle: [String: PrevProbesSample] = [:]
    private var netPrevByBundle: [String: PrevNetSample] = [:]
    private var netFlowCursorByBundle: [String: NetFlowCursor] = [:]
    private var historyBuffers: [String: TelemetryRingBuffer<TelemetryHistoryPoint>] = [:]
    private var latestSnapshots: [String: AppTelemetrySnapshot] = [:]

    private var isUIVisible: Bool = false
    private var loopTask: Task<Void, Never>?

    public init(
        store: TelemetryStore,
        storageAnalyzer: AppStorageAnalyzer = AppStorageAnalyzer(),
        crashReportsDirectory: URL = IPSCrashReportParser.defaultReportsDirectory()
    ) {
        self.store = store
        self.storageAnalyzer = storageAnalyzer
        self.crashReportsDirectory = crashReportsDirectory
    }

    deinit {
        loopTask?.cancel()
    }

    public func setUIVisible(_ visible: Bool) {
        let changed = isUIVisible != visible
        isUIVisible = visible
        if changed && loopTask != nil {
            restartLoop()
        }
    }

    public func updateTrackedProcesses(_ processes: [TrackedProcess]) {
        var nextMap: [String: TrackedProcess] = [:]
        for proc in processes where proc.pid > 0 {
            nextMap[proc.bundleID] = proc
        }
        trackedProcesses = nextMap

        let activePIDs = Set(nextMap.values.map(\.pid))
        rusagePrevByPID = rusagePrevByPID.filter { activePIDs.contains($0.key) }

        let activeBundles = Set(nextMap.keys)
        probesPrevByBundle = probesPrevByBundle.filter { activeBundles.contains($0.key) }
        netPrevByBundle = netPrevByBundle.filter { activeBundles.contains($0.key) }
        netFlowCursorByBundle = netFlowCursorByBundle.filter { activeBundles.contains($0.key) }
        latestSnapshots = latestSnapshots.filter { activeBundles.contains($0.key) }

        ensureLoopState()
    }

    public func recordLaunchMetric(bundleID: String, durationMs: Double, usedFastPath: Bool) {
        launchMetadataByBundle[bundleID] = LaunchMetadata(durationMs: durationMs, usedFastPath: usedFastPath)
        if let existing = latestSnapshots[bundleID] {
            let updated = AppTelemetrySnapshot(
                bundleID: existing.bundleID,
                pid: existing.pid,
                sampledAt: existing.sampledAt,
                tier0: existing.tier0,
                tier1: existing.tier1,
                shieldDomains: existing.shieldDomains,
                totalShieldHits: existing.totalShieldHits,
                securityProbesPerSec: existing.securityProbesPerSec,
                probeIntensity: existing.probeIntensity,
                network: existing.network,
                lastLaunchDurationMs: durationMs,
                usedFastPathLaunch: usedFastPath
            )
            latestSnapshots[bundleID] = updated
        }
    }

    public func refreshStorage(
        for bundleID: String,
        targets: AppStorageAnalyzer.Targets,
        forceRefresh: Bool = false
    ) async -> AppStorageBreakdown {
        let breakdown = await storageAnalyzer.analyze(
            bundleID: bundleID,
            targets: targets,
            forceRefresh: forceRefresh
        )
        await MainActor.run {
            store.applyStorage(breakdown)
        }
        return breakdown
    }

    public func invalidateStorageCache(bundleID: String? = nil) async {
        await storageAnalyzer.invalidate(bundleID: bundleID)
    }

    public func refreshCrashes(for bundleID: String? = nil, limit: Int = 20) async -> [IPSCrashSummary] {
        let directory = crashReportsDirectory
        let summaries = await Task.detached(priority: .utility) {
            IPSCrashReportParser.scanRecentReports(for: bundleID, in: directory, limit: limit)
        }.value
        await MainActor.run {
            store.applyCrashes(summaries, bundleID: bundleID)
        }
        return summaries
    }

    @discardableResult
    public func pollOnce(now: Date = Date()) async -> [String: AppTelemetrySnapshot] {
        let gpu = IOAcceleratorGPUSampler.sample(now: now)
        var newSnapshots: [String: AppTelemetrySnapshot] = [:]
        var collectedAlerts: [TelemetryHealthAlert] = []
        var historiesOut: [String: [TelemetryHistoryPoint]] = [:]

        for (bundleID, proc) in trackedProcesses {
            let tier1 = proc.shmPathOverride.map {
                PTTelemetryShmReader.read(atPath: $0, expectedPID: proc.pid)
            } ?? PTTelemetryShmReader.read(for: bundleID, expectedPID: proc.pid)

            let effectiveRam = (tier1?.spoofedRamBytes ?? 0) > 0
                ? (tier1?.spoofedRamBytes ?? proc.defaultSpoofedRamBytes)
                : proc.defaultSpoofedRamBytes

            var tier0: ProcessTier0Metrics?
            if let sampled = ProcessRusageSampler.sample(
                pid: proc.pid,
                previous: rusagePrevByPID[proc.pid],
                spoofedRamBytes: effectiveRam,
                now: now
            ) {
                tier0 = sampled.metrics
                rusagePrevByPID[proc.pid] = sampled.current
            }

            var shieldDomains: [ShieldDomainSummary] = []
            var totalShieldHits: UInt64 = 0
            var securityProbesPerSec = 0.0
            var intensity: ProbeIntensityBand = .quiet

            if let tier1 {
                let prev = probesPrevByBundle[bundleID]
                let elapsed = prev.map { max(0.25, now.timeIntervalSince($0.sampledAt)) } ?? 1.0
                let summary = ShieldProbeCatalog.summarizeDomains(
                    probes: tier1.shieldProbes,
                    previousProbes: prev?.probes,
                    elapsedSeconds: elapsed
                )
                shieldDomains = summary.domains
                totalShieldHits = summary.totalHits
                securityProbesPerSec = summary.securityPerSec
                intensity = summary.intensity
                probesPrevByBundle[bundleID] = PrevProbesSample(probes: tier1.shieldProbes, sampledAt: now)
            }

            if let tier1, let captureStore = proc.captureStore, !tier1.recentNetFlows.isEmpty {
                ingestNetFlows(
                    tier1.recentNetFlows,
                    bundleID: bundleID,
                    pid: proc.pid,
                    isMITMActive: proc.isMITMActive,
                    into: captureStore
                )
            }

            let netSnap = buildNetworkTelemetry(
                bundleID: bundleID,
                captureStore: proc.captureStore,
                tier1: tier1,
                now: now
            )
            let launchMeta = launchMetadataByBundle[bundleID]

            let snapshot = AppTelemetrySnapshot(
                bundleID: bundleID,
                pid: proc.pid,
                sampledAt: now,
                tier0: tier0,
                tier1: tier1,
                shieldDomains: shieldDomains,
                totalShieldHits: totalShieldHits,
                securityProbesPerSec: securityProbesPerSec,
                probeIntensity: intensity,
                network: netSnap,
                lastLaunchDurationMs: launchMeta?.durationMs,
                usedFastPathLaunch: launchMeta?.usedFastPath
            )
            newSnapshots[bundleID] = snapshot

            var ring = historyBuffers[bundleID] ?? TelemetryRingBuffer<TelemetryHistoryPoint>(capacity: 60)
            ring.append(TelemetryHistoryPoint(
                timestamp: now,
                fps: tier1?.presentedFps ?? 0,
                cpuPercent: tier0?.cpuPercent ?? 0,
                memoryMB: Double(tier0?.physFootprintBytes ?? 0) / (1024.0 * 1024.0),
                gpuFrameMs: Double(tier1?.gpuFrameUs ?? 0) / 1000.0,
                rxBytesPerSec: netSnap?.rxBytesPerSec ?? 0,
                txBytesPerSec: netSnap?.txBytesPerSec ?? 0,
                securityProbesPerSec: securityProbesPerSec
            ))
            historyBuffers[bundleID] = ring
            historiesOut[bundleID] = ring.orderedElements()

            collectedAlerts.append(contentsOf: evaluateAlerts(
                bundleID: bundleID,
                snapshot: snapshot,
                now: now
            ))
        }

        if gpu.hostThermalState == "serious" || gpu.hostThermalState == "critical" {
            collectedAlerts.append(TelemetryHealthAlert(
                id: "host.thermal.\(gpu.hostThermalState)",
                bundleID: "host",
                severity: gpu.hostThermalState == "critical" ? .critical : .warning,
                code: "HOST_THERMAL",
                detail: "Host thermal state is \(gpu.hostThermalState)",
                timestamp: now
            ))
        }

        latestSnapshots = newSnapshots

        await MainActor.run {
            store.applyUpdate(
                snapshots: newSnapshots,
                histories: historiesOut,
                hostGPU: gpu,
                alerts: collectedAlerts
            )
        }
        return newSnapshots
    }

    private func ensureLoopState() {
        if trackedProcesses.isEmpty {
            loopTask?.cancel()
            loopTask = nil
            Task {
                _ = await pollOnce()
            }
        } else if loopTask == nil {
            restartLoop()
        }
    }

    private func restartLoop() {
        loopTask?.cancel()
        let interval: Duration = isUIVisible ? .seconds(1) : .seconds(5)
        loopTask = Task { [weak self] in
            while let self, !Task.isCancelled {
                _ = await self.pollOnce()
                try? await Task.sleep(for: interval)
            }
        }
    }

    private func buildNetworkTelemetry(
        bundleID: String,
        captureStore: TrafficCaptureStore?,
        tier1: Tier1ShmSnapshot?,
        now: Date
    ) -> AppNetworkTelemetrySnapshot? {
        guard let captureStore else {
            guard let tier1 else { return nil }
            return AppNetworkTelemetrySnapshot(
                counters: NetworkTrafficCountersSnapshot(bundleID: bundleID),
                inprocUrlBlocked: tier1.inprocUrlBlocked,
                inprocDnsBlocked: tier1.inprocDnsBlocked,
                inprocMock200: tier1.inprocMock200
            )
        }

        let counters = captureStore.countersSnapshot()
        var rxRate: UInt64 = 0
        var txRate: UInt64 = 0
        if let prev = netPrevByBundle[bundleID] {
            let dt = now.timeIntervalSince(prev.sampledAt)
            if dt > 0.05 {
                if counters.rxBytesTotal >= prev.rx {
                    rxRate = UInt64(Double(counters.rxBytesTotal - prev.rx) / dt)
                }
                if counters.txBytesTotal >= prev.tx {
                    txRate = UInt64(Double(counters.txBytesTotal - prev.tx) / dt)
                }
            }
        }
        netPrevByBundle[bundleID] = PrevNetSample(
            rx: counters.rxBytesTotal,
            tx: counters.txBytesTotal,
            sampledAt: now
        )

        return AppNetworkTelemetrySnapshot(
            counters: counters,
            rxBytesPerSec: rxRate,
            txBytesPerSec: txRate,
            inprocUrlBlocked: tier1?.inprocUrlBlocked ?? 0,
            inprocDnsBlocked: tier1?.inprocDnsBlocked ?? 0,
            inprocMock200: tier1?.inprocMock200 ?? 0
        )
    }

    private func ingestNetFlows(
        _ flows: [TelemetryNetFlowRecord],
        bundleID: String,
        pid: Int32,
        isMITMActive: Bool,
        into captureStore: TrafficCaptureStore
    ) {
        var lastSeq: UInt64 = 0
        if let prev = netFlowCursorByBundle[bundleID], prev.pid == pid {
            lastSeq = prev.lastSeq
            if let newestSeq = flows.last?.flowSeq, newestSeq < lastSeq {
                lastSeq = 0
            }
        }

        for flow in flows where flow.flowSeq > lastSeq {
            lastSeq = flow.flowSeq
            let disposition = mapDisposition(flow.disposition)
            if isMITMActive && disposition == .direct &&
                (flow.sourceLayer == 1 || (flow.sourceLayer == 2 && flow.proto != 6 && flow.proto != 7)) {
                continue
            }

            let scheme = mapProtoScheme(flow.proto)
            let method = mapMethodName(flow.methodID)
            let transportLayer = mapSourceLayer(flow.sourceLayer)
            let path = flow.path.isEmpty ? "/" : flow.path
            let urlString = buildFlowURLString(
                scheme: scheme,
                host: flow.host,
                port: Int(flow.port),
                rawPath: flow.path,
                proto: flow.proto
            )
            let timestamp = flow.timestampMs > 0
                ? Date(timeIntervalSince1970: Double(flow.timestampMs) / 1000.0)
                : Date()

            let entry = MITMCaptureEntry(
                timestamp: timestamp,
                bundleID: bundleID,
                method: method,
                scheme: scheme,
                host: flow.host,
                port: Int(flow.port),
                path: path,
                urlString: urlString,
                disposition: disposition,
                matchedRule: flow.matchedRule.isEmpty ? nil : flow.matchedRule,
                isWebSocket: flow.proto == 3 || flow.proto == 4,
                isMetadataOnly: true,
                transportLayer: transportLayer
            )
            captureStore.append(entry)
        }

        netFlowCursorByBundle[bundleID] = NetFlowCursor(pid: pid, lastSeq: lastSeq)
    }

    private func mapDisposition(_ raw: UInt8) -> TrafficDisposition {
        switch raw {
        case 1: return .blocked
        case 2: return .mocked200
        case 3: return .error
        default: return .direct
        }
    }

    private func mapProtoScheme(_ raw: UInt8) -> String {
        switch raw {
        case 1: return "http"
        case 2: return "https"
        case 3: return "ws"
        case 4: return "wss"
        case 6: return "udp"
        case 7: return "quic"
        default: return "tcp"
        }
    }

    private func mapMethodName(_ raw: UInt8) -> String {
        switch raw {
        case 1: return "GET"
        case 2: return "POST"
        case 3: return "PUT"
        case 4: return "DELETE"
        case 5: return "HEAD"
        case 6: return "PATCH"
        case 7: return "OPTIONS"
        case 8: return "UDP"
        default: return "CONNECT"
        }
    }

    private func mapSourceLayer(_ raw: UInt8) -> String? {
        switch raw {
        case 1: return "URLSession"
        case 2: return "NWConnection"
        case 3: return "Socket"
        case 4: return "DNS"
        default: return nil
        }
    }

    private func buildFlowURLString(
        scheme: String,
        host: String,
        port: Int,
        rawPath: String,
        proto: UInt8
    ) -> String {
        if proto >= 1 && proto <= 4 {
            let isDefaultPort = ((proto == 1 || proto == 3) && port == 80)
                || ((proto == 2 || proto == 4) && port == 443)
                || port <= 0
            let hostPort = isDefaultPort ? host : "\(host):\(port)"
            let suffix = rawPath.isEmpty ? "/" : rawPath
            return "\(scheme)://\(hostPort)\(suffix)"
        }
        return port > 0 ? "\(scheme)://\(host):\(port)" : "\(scheme)://\(host)"
    }

    private func evaluateAlerts(
        bundleID: String,
        snapshot: AppTelemetrySnapshot,
        now: Date
    ) -> [TelemetryHealthAlert] {
        var out: [TelemetryHealthAlert] = []
        if let tier0 = snapshot.tier0, tier0.jetsamPressure == .critical {
            let pct = tier0.jetsamUsageRatio * 100
            out.append(TelemetryHealthAlert(
                id: "\(bundleID).jetsam.critical",
                bundleID: bundleID,
                severity: .critical,
                code: "JETSAM_CRITICAL",
                detail: String(format: "Guest footprint reached %.0f%% of virtualized RAM budget", pct),
                timestamp: now
            ))
        } else if let tier0 = snapshot.tier0, tier0.jetsamPressure == .warning {
            let pct = tier0.jetsamUsageRatio * 100
            out.append(TelemetryHealthAlert(
                id: "\(bundleID).jetsam.warning",
                bundleID: bundleID,
                severity: .warning,
                code: "JETSAM_WARNING",
                detail: String(format: "Guest footprint at %.0f%% of virtualized RAM budget", pct),
                timestamp: now
            ))
        }

        if snapshot.probeIntensity == .activeAntiCheat {
            let secRate = snapshot.securityProbesPerSec
            out.append(TelemetryHealthAlert(
                id: "\(bundleID).shield.intense",
                bundleID: bundleID,
                severity: .info,
                code: "ACTIVE_PROBE_BURST",
                detail: String(format: "%.1f security probes/s intercepted across domains", secRate),
                timestamp: now
            ))
        }

        if let net = snapshot.network, net.counters.tlsFailureCount >= 3 {
            out.append(TelemetryHealthAlert(
                id: "\(bundleID).net.tls",
                bundleID: bundleID,
                severity: .warning,
                code: "TLS_HANDSHAKE_FAILURES",
                detail: "\(net.counters.tlsFailureCount) TLS MITM handshake failures observed",
                timestamp: now
            ))
        }
        return out
    }
}
