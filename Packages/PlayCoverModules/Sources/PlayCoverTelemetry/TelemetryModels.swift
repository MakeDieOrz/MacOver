import Foundation
import PlayCoverNetwork

public enum JetsamPressureBand: String, Codable, Sendable, Equatable {
    case nominal
    case warning
    case critical
}

public enum ProbeIntensityBand: String, Codable, Sendable, Equatable {
    case quiet
    case standardSDK
    case activeAntiCheat
}

public enum CrashCategory: String, Codable, Sendable, Equatable {
    case guestApp
    case playToolsHook
    case userPlugin
    case codesigning
    case jetsamMemory
    case unknown
}

public enum TelemetryHealthSeverity: String, Codable, Sendable, Equatable {
    case info
    case warning
    case critical
}

public struct ProcessTier0Metrics: Codable, Equatable, Sendable {
    public let pid: Int32
    public let sampledAt: Date
    public let cpuPercent: Double
    public let hostCPUPercent: Double
    public let threadCount: Int
    public let physFootprintBytes: UInt64
    public let peakFootprintBytes: UInt64
    public let spoofedRamBytes: UInt64
    public let jetsamUsageRatio: Double
    public let jetsamPressure: JetsamPressureBand
    public let diskReadBytesPerSec: UInt64
    public let diskWriteBytesPerSec: UInt64
    public let logicalWriteBytesTotal: UInt64
    public let neuralFootprintBytes: UInt64
    public let interruptWakeupsPerSec: Double
    public let idleWakeupsPerSec: Double
    public let activeSocketCount: Int?

    public init(
        pid: Int32,
        sampledAt: Date = Date(),
        cpuPercent: Double = 0,
        hostCPUPercent: Double = 0,
        threadCount: Int = 0,
        physFootprintBytes: UInt64 = 0,
        peakFootprintBytes: UInt64 = 0,
        spoofedRamBytes: UInt64 = 0,
        jetsamUsageRatio: Double = 0,
        jetsamPressure: JetsamPressureBand = .nominal,
        diskReadBytesPerSec: UInt64 = 0,
        diskWriteBytesPerSec: UInt64 = 0,
        logicalWriteBytesTotal: UInt64 = 0,
        neuralFootprintBytes: UInt64 = 0,
        interruptWakeupsPerSec: Double = 0,
        idleWakeupsPerSec: Double = 0,
        activeSocketCount: Int? = nil
    ) {
        self.pid = pid
        self.sampledAt = sampledAt
        self.cpuPercent = cpuPercent
        self.hostCPUPercent = hostCPUPercent
        self.threadCount = threadCount
        self.physFootprintBytes = physFootprintBytes
        self.peakFootprintBytes = peakFootprintBytes
        self.spoofedRamBytes = spoofedRamBytes
        self.jetsamUsageRatio = jetsamUsageRatio
        self.jetsamPressure = jetsamPressure
        self.diskReadBytesPerSec = diskReadBytesPerSec
        self.diskWriteBytesPerSec = diskWriteBytesPerSec
        self.logicalWriteBytesTotal = logicalWriteBytesTotal
        self.neuralFootprintBytes = neuralFootprintBytes
        self.interruptWakeupsPerSec = interruptWakeupsPerSec
        self.idleWakeupsPerSec = idleWakeupsPerSec
        self.activeSocketCount = activeSocketCount
    }

    public func isSemanticallyEqual(to other: ProcessTier0Metrics) -> Bool {
        pid == other.pid
            && cpuPercent == other.cpuPercent
            && hostCPUPercent == other.hostCPUPercent
            && threadCount == other.threadCount
            && physFootprintBytes == other.physFootprintBytes
            && peakFootprintBytes == other.peakFootprintBytes
            && spoofedRamBytes == other.spoofedRamBytes
            && jetsamUsageRatio == other.jetsamUsageRatio
            && jetsamPressure == other.jetsamPressure
            && diskReadBytesPerSec == other.diskReadBytesPerSec
            && diskWriteBytesPerSec == other.diskWriteBytesPerSec
            && logicalWriteBytesTotal == other.logicalWriteBytesTotal
            && neuralFootprintBytes == other.neuralFootprintBytes
            && interruptWakeupsPerSec == other.interruptWakeupsPerSec
            && idleWakeupsPerSec == other.idleWakeupsPerSec
            && activeSocketCount == other.activeSocketCount
    }
}

public struct HostGPUMetrics: Codable, Equatable, Sendable {
    public let sampledAt: Date
    public let acceleratorName: String
    public let deviceUtilizationPercent: Int
    public let rendererUtilizationPercent: Int
    public let tilerUtilizationPercent: Int
    public let inUseSystemMemoryBytes: UInt64
    public let allocSystemMemoryBytes: UInt64
    public let hostThermalState: String
    public let hostMemoryPressure: String

    public init(
        sampledAt: Date = Date(),
        acceleratorName: String = "Apple GPU",
        deviceUtilizationPercent: Int = 0,
        rendererUtilizationPercent: Int = 0,
        tilerUtilizationPercent: Int = 0,
        inUseSystemMemoryBytes: UInt64 = 0,
        allocSystemMemoryBytes: UInt64 = 0,
        hostThermalState: String = "nominal",
        hostMemoryPressure: String = "nominal"
    ) {
        self.sampledAt = sampledAt
        self.acceleratorName = acceleratorName
        self.deviceUtilizationPercent = deviceUtilizationPercent
        self.rendererUtilizationPercent = rendererUtilizationPercent
        self.tilerUtilizationPercent = tilerUtilizationPercent
        self.inUseSystemMemoryBytes = inUseSystemMemoryBytes
        self.allocSystemMemoryBytes = allocSystemMemoryBytes
        self.hostThermalState = hostThermalState
        self.hostMemoryPressure = hostMemoryPressure
    }

    public func isSemanticallyEqual(to other: HostGPUMetrics) -> Bool {
        acceleratorName == other.acceleratorName
            && deviceUtilizationPercent == other.deviceUtilizationPercent
            && rendererUtilizationPercent == other.rendererUtilizationPercent
            && tilerUtilizationPercent == other.tilerUtilizationPercent
            && inUseSystemMemoryBytes == other.inUseSystemMemoryBytes
            && allocSystemMemoryBytes == other.allocSystemMemoryBytes
            && hostThermalState == other.hostThermalState
            && hostMemoryPressure == other.hostMemoryPressure
    }
}

public struct TelemetryHotEntry: Codable, Equatable, Sendable, Identifiable {
    public let keyID: UInt32
    public let name: String
    public let hits: UInt64

    public var id: UInt32 { keyID }

    public init(keyID: UInt32, name: String, hits: UInt64) {
        self.keyID = keyID
        self.name = name
        self.hits = hits
    }
}

public struct TelemetryRingEvent: Codable, Equatable, Sendable {
    public let timestampNs: UInt64
    public let kind: UInt32
    public let probeOrID: UInt32
    public let durationUs: UInt32
    public let detailU64: UInt64

    public init(
        timestampNs: UInt64,
        kind: UInt32,
        probeOrID: UInt32,
        durationUs: UInt32,
        detailU64: UInt64
    ) {
        self.timestampNs = timestampNs
        self.kind = kind
        self.probeOrID = probeOrID
        self.durationUs = durationUs
        self.detailU64 = detailU64
    }
}

public struct TelemetryNetFlowRecord: Codable, Equatable, Sendable {
    public let flowSeq: UInt64
    public let timestampMs: UInt64
    public let port: UInt16
    public let proto: UInt8
    public let disposition: UInt8
    public let methodID: UInt8
    public let sourceLayer: UInt8
    public let host: String
    public let path: String
    public let matchedRule: String

    public init(
        flowSeq: UInt64,
        timestampMs: UInt64,
        port: UInt16,
        proto: UInt8,
        disposition: UInt8,
        methodID: UInt8,
        sourceLayer: UInt8,
        host: String,
        path: String = "",
        matchedRule: String = ""
    ) {
        self.flowSeq = flowSeq
        self.timestampMs = timestampMs
        self.port = port
        self.proto = proto
        self.disposition = disposition
        self.methodID = methodID
        self.sourceLayer = sourceLayer
        self.host = host
        self.path = path
        self.matchedRule = matchedRule
    }
}

public struct Tier1ShmSnapshot: Codable, Equatable, Sendable {
    public struct Flags: OptionSet, Codable, Equatable, Sendable {
        public let rawValue: UInt32
        public init(rawValue: UInt32) { self.rawValue = rawValue }

        public static let shmActive = Flags(rawValue: 1 << 0)
        public static let bypassEnabled = Flags(rawValue: 1 << 1)
        public static let svcActive = Flags(rawValue: 1 << 2)
        public static let netRulesActive = Flags(rawValue: 1 << 3)
        public static let strictMode = Flags(rawValue: 1 << 4)
        public static let bridgeActive = Flags(rawValue: 1 << 5)
        public static let safeMode = Flags(rawValue: 1 << 6)
    }

    public let pid: Int32
    public let flags: Flags
    public let sequence: UInt64
    public let lastUpdateContinuousNs: UInt64
    public let startContinuousNs: UInt64
    public let spoofedRamBytes: UInt64
    public let targetFps: UInt32
    public let svcPatchedSitesCount: UInt32
    public let coercedMachine: String
    public let coercedIOSVersion: String
    public let presentedFps: Double
    public let frameTimeP95Us: UInt32
    public let frameTimeP99Us: UInt32
    public let hitchesTotal: UInt32
    public let gpuFrameUs: UInt32
    public let kernelWaitUs: UInt32
    public let shaderCompileCount: UInt32
    public let maxSingleCompileUs: UInt32
    public let shaderCompileTotalUs: UInt64
    public let drawableWidth: UInt32
    public let drawableHeight: UInt32
    public let drawableScale: Float
    public let logicalWidth: UInt32
    public let logicalHeight: UInt32
    public let inputLatencyP95Us: UInt32
    public let inputEventsPerSec: UInt32
    public let svcTrapsPerSec: UInt32
    public let svcTrapsTotal: UInt64
    public let svcBlockedSyscallCount: UInt64
    public let inprocUrlBlocked: UInt64
    public let inprocDnsBlocked: UInt64
    public let inprocMock200: UInt64
    public let bridgeConnected: Bool
    public let bridgeRpcCount: UInt32
    public let shieldProbes: [UInt64]
    public let topSvc: [TelemetryHotEntry]
    public let topSysctl: [TelemetryHotEntry]
    public let recentEvents: [TelemetryRingEvent]
    public let droppedEvents: UInt64
    public let recentNetFlows: [TelemetryNetFlowRecord]
    public let droppedNetFlows: UInt64
    public let isStale: Bool

    public init(
        pid: Int32,
        flags: Flags,
        sequence: UInt64,
        lastUpdateContinuousNs: UInt64,
        startContinuousNs: UInt64,
        spoofedRamBytes: UInt64,
        targetFps: UInt32,
        svcPatchedSitesCount: UInt32,
        coercedMachine: String,
        coercedIOSVersion: String,
        presentedFps: Double,
        frameTimeP95Us: UInt32,
        frameTimeP99Us: UInt32,
        hitchesTotal: UInt32,
        gpuFrameUs: UInt32,
        kernelWaitUs: UInt32,
        shaderCompileCount: UInt32,
        maxSingleCompileUs: UInt32,
        shaderCompileTotalUs: UInt64,
        drawableWidth: UInt32,
        drawableHeight: UInt32,
        drawableScale: Float,
        logicalWidth: UInt32,
        logicalHeight: UInt32,
        inputLatencyP95Us: UInt32,
        inputEventsPerSec: UInt32,
        svcTrapsPerSec: UInt32,
        svcTrapsTotal: UInt64,
        svcBlockedSyscallCount: UInt64,
        inprocUrlBlocked: UInt64,
        inprocDnsBlocked: UInt64,
        inprocMock200: UInt64,
        bridgeConnected: Bool,
        bridgeRpcCount: UInt32,
        shieldProbes: [UInt64],
        topSvc: [TelemetryHotEntry],
        topSysctl: [TelemetryHotEntry],
        recentEvents: [TelemetryRingEvent],
        droppedEvents: UInt64,
        recentNetFlows: [TelemetryNetFlowRecord] = [],
        droppedNetFlows: UInt64 = 0,
        isStale: Bool
    ) {
        self.pid = pid
        self.flags = flags
        self.sequence = sequence
        self.lastUpdateContinuousNs = lastUpdateContinuousNs
        self.startContinuousNs = startContinuousNs
        self.spoofedRamBytes = spoofedRamBytes
        self.targetFps = targetFps
        self.svcPatchedSitesCount = svcPatchedSitesCount
        self.coercedMachine = coercedMachine
        self.coercedIOSVersion = coercedIOSVersion
        self.presentedFps = presentedFps
        self.frameTimeP95Us = frameTimeP95Us
        self.frameTimeP99Us = frameTimeP99Us
        self.hitchesTotal = hitchesTotal
        self.gpuFrameUs = gpuFrameUs
        self.kernelWaitUs = kernelWaitUs
        self.shaderCompileCount = shaderCompileCount
        self.maxSingleCompileUs = maxSingleCompileUs
        self.shaderCompileTotalUs = shaderCompileTotalUs
        self.drawableWidth = drawableWidth
        self.drawableHeight = drawableHeight
        self.drawableScale = drawableScale
        self.logicalWidth = logicalWidth
        self.logicalHeight = logicalHeight
        self.inputLatencyP95Us = inputLatencyP95Us
        self.inputEventsPerSec = inputEventsPerSec
        self.svcTrapsPerSec = svcTrapsPerSec
        self.svcTrapsTotal = svcTrapsTotal
        self.svcBlockedSyscallCount = svcBlockedSyscallCount
        self.inprocUrlBlocked = inprocUrlBlocked
        self.inprocDnsBlocked = inprocDnsBlocked
        self.inprocMock200 = inprocMock200
        self.bridgeConnected = bridgeConnected
        self.bridgeRpcCount = bridgeRpcCount
        self.shieldProbes = shieldProbes
        self.topSvc = topSvc
        self.topSysctl = topSysctl
        self.recentEvents = recentEvents
        self.droppedEvents = droppedEvents
        self.recentNetFlows = recentNetFlows
        self.droppedNetFlows = droppedNetFlows
        self.isStale = isStale
    }
}

public struct ShieldDomainSummary: Codable, Equatable, Sendable, Identifiable {
    public let domainID: Int
    public let code: String
    public let routineHits: UInt64
    public let securityHits: UInt64
    public let totalHits: UInt64
    public let deltaPerSec: Double

    public var id: Int { domainID }

    public init(
        domainID: Int,
        code: String,
        routineHits: UInt64,
        securityHits: UInt64,
        totalHits: UInt64,
        deltaPerSec: Double
    ) {
        self.domainID = domainID
        self.code = code
        self.routineHits = routineHits
        self.securityHits = securityHits
        self.totalHits = totalHits
        self.deltaPerSec = deltaPerSec
    }
}

public struct AppStorageBreakdown: Codable, Equatable, Sendable {
    public let bundleID: String
    public let appBundleBytes: UInt64
    public let guestDataBytes: UInt64
    public let guestCachesBytes: UInt64
    public let metalShaderCacheBytes: UInt64
    public let backupsBytes: UInt64
    public let metadataBytes: UInt64
    public let totalBytes: UInt64
    public let sampledAt: Date

    public init(
        bundleID: String,
        appBundleBytes: UInt64 = 0,
        guestDataBytes: UInt64 = 0,
        guestCachesBytes: UInt64 = 0,
        metalShaderCacheBytes: UInt64 = 0,
        backupsBytes: UInt64 = 0,
        metadataBytes: UInt64 = 0,
        sampledAt: Date = Date()
    ) {
        self.bundleID = bundleID
        self.appBundleBytes = appBundleBytes
        self.guestDataBytes = guestDataBytes
        self.guestCachesBytes = guestCachesBytes
        self.metalShaderCacheBytes = metalShaderCacheBytes
        self.backupsBytes = backupsBytes
        self.metadataBytes = metadataBytes
        self.totalBytes = appBundleBytes + guestDataBytes + guestCachesBytes + backupsBytes + metadataBytes
        self.sampledAt = sampledAt
    }
}

public struct IPSCrashSummary: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let bundleID: String
    public let processName: String
    public let timestamp: Date
    public let exceptionType: String
    public let signal: String
    public let terminationNamespace: String
    public let terminationReason: String
    public let blamedBinary: String
    public let category: CrashCategory
    public let topFrames: [String]
    public let filePath: String

    public init(
        id: String,
        bundleID: String,
        processName: String,
        timestamp: Date,
        exceptionType: String,
        signal: String,
        terminationNamespace: String,
        terminationReason: String,
        blamedBinary: String,
        category: CrashCategory,
        topFrames: [String],
        filePath: String
    ) {
        self.id = id
        self.bundleID = bundleID
        self.processName = processName
        self.timestamp = timestamp
        self.exceptionType = exceptionType
        self.signal = signal
        self.terminationNamespace = terminationNamespace
        self.terminationReason = terminationReason
        self.blamedBinary = blamedBinary
        self.category = category
        self.topFrames = topFrames
        self.filePath = filePath
    }
}

public struct AppNetworkTelemetrySnapshot: Codable, Equatable, Sendable {
    public let counters: NetworkTrafficCountersSnapshot
    public let rxBytesPerSec: UInt64
    public let txBytesPerSec: UInt64
    public let inprocUrlBlocked: UInt64
    public let inprocDnsBlocked: UInt64
    public let inprocMock200: UInt64

    public init(
        counters: NetworkTrafficCountersSnapshot,
        rxBytesPerSec: UInt64 = 0,
        txBytesPerSec: UInt64 = 0,
        inprocUrlBlocked: UInt64 = 0,
        inprocDnsBlocked: UInt64 = 0,
        inprocMock200: UInt64 = 0
    ) {
        self.counters = counters
        self.rxBytesPerSec = rxBytesPerSec
        self.txBytesPerSec = txBytesPerSec
        self.inprocUrlBlocked = inprocUrlBlocked
        self.inprocDnsBlocked = inprocDnsBlocked
        self.inprocMock200 = inprocMock200
    }
}

public struct TelemetryHistoryPoint: Codable, Equatable, Sendable {
    public let timestamp: Date
    public let fps: Double
    public let cpuPercent: Double
    public let memoryMB: Double
    public let gpuFrameMs: Double
    public let rxBytesPerSec: UInt64
    public let txBytesPerSec: UInt64
    public let securityProbesPerSec: Double

    public init(
        timestamp: Date = Date(),
        fps: Double = 0,
        cpuPercent: Double = 0,
        memoryMB: Double = 0,
        gpuFrameMs: Double = 0,
        rxBytesPerSec: UInt64 = 0,
        txBytesPerSec: UInt64 = 0,
        securityProbesPerSec: Double = 0
    ) {
        self.timestamp = timestamp
        self.fps = fps
        self.cpuPercent = cpuPercent
        self.memoryMB = memoryMB
        self.gpuFrameMs = gpuFrameMs
        self.rxBytesPerSec = rxBytesPerSec
        self.txBytesPerSec = txBytesPerSec
        self.securityProbesPerSec = securityProbesPerSec
    }
}

public struct TelemetryRingBuffer<Element: Sendable>: Sendable {
    private var storage: [Element?]
    private var head: Int = 0
    public private(set) var count: Int = 0
    public let capacity: Int

    public init(capacity: Int = 60) {
        self.capacity = max(1, capacity)
        self.storage = Array(repeating: nil, count: max(1, capacity))
    }

    public mutating func append(_ element: Element) {
        storage[head] = element
        head = (head + 1) % capacity
        if count < capacity {
            count += 1
        }
    }

    public func orderedElements() -> [Element] {
        guard count > 0 else { return [] }
        var result: [Element] = []
        result.reserveCapacity(count)
        let start = (head - count + capacity) % capacity
        for idx in 0..<count {
            let slot = (start + idx) % capacity
            if let item = storage[slot] {
                result.append(item)
            }
        }
        return result
    }
}

public struct TelemetryHealthAlert: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let bundleID: String
    public let severity: TelemetryHealthSeverity
    public let code: String
    public let detail: String
    public let timestamp: Date

    public init(
        id: String,
        bundleID: String,
        severity: TelemetryHealthSeverity,
        code: String,
        detail: String,
        timestamp: Date = Date()
    ) {
        self.id = id
        self.bundleID = bundleID
        self.severity = severity
        self.code = code
        self.detail = detail
        self.timestamp = timestamp
    }
}

public struct AppTelemetrySnapshot: Codable, Equatable, Sendable, Identifiable {
    public let bundleID: String
    public let pid: Int32?
    public let sampledAt: Date
    public let tier0: ProcessTier0Metrics?
    public let tier1: Tier1ShmSnapshot?
    public let shieldDomains: [ShieldDomainSummary]
    public let totalShieldHits: UInt64
    public let securityProbesPerSec: Double
    public let probeIntensity: ProbeIntensityBand
    public let network: AppNetworkTelemetrySnapshot?
    public let lastLaunchDurationMs: Double?
    public let usedFastPathLaunch: Bool?

    public var id: String { bundleID }

    public init(
        bundleID: String,
        pid: Int32? = nil,
        sampledAt: Date = Date(),
        tier0: ProcessTier0Metrics? = nil,
        tier1: Tier1ShmSnapshot? = nil,
        shieldDomains: [ShieldDomainSummary] = [],
        totalShieldHits: UInt64 = 0,
        securityProbesPerSec: Double = 0,
        probeIntensity: ProbeIntensityBand = .quiet,
        network: AppNetworkTelemetrySnapshot? = nil,
        lastLaunchDurationMs: Double? = nil,
        usedFastPathLaunch: Bool? = nil
    ) {
        self.bundleID = bundleID
        self.pid = pid
        self.sampledAt = sampledAt
        self.tier0 = tier0
        self.tier1 = tier1
        self.shieldDomains = shieldDomains
        self.totalShieldHits = totalShieldHits
        self.securityProbesPerSec = securityProbesPerSec
        self.probeIntensity = probeIntensity
        self.network = network
        self.lastLaunchDurationMs = lastLaunchDurationMs
        self.usedFastPathLaunch = usedFastPathLaunch
    }

    public func isSemanticallyEqual(to other: AppTelemetrySnapshot) -> Bool {
        guard bundleID == other.bundleID,
              pid == other.pid,
              tier1 == other.tier1,
              shieldDomains == other.shieldDomains,
              totalShieldHits == other.totalShieldHits,
              securityProbesPerSec == other.securityProbesPerSec,
              probeIntensity == other.probeIntensity,
              network == other.network,
              lastLaunchDurationMs == other.lastLaunchDurationMs,
              usedFastPathLaunch == other.usedFastPathLaunch else {
            return false
        }
        switch (tier0, other.tier0) {
        case (nil, nil):
            return true
        case let (lhs?, rhs?):
            return lhs.isSemanticallyEqual(to: rhs)
        default:
            return false
        }
    }
}
