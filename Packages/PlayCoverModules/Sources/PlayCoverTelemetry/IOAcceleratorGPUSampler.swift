import Darwin
import Foundation
import IOKit
import Synchronization

/// Samples host Apple GPU utilization, memory allocation, thermal state, and VM memory pressure.
public enum IOAcceleratorGPUSampler {
    private struct CachedAccelerator: Sendable {
        let service: io_service_t
        let name: String
    }

    private static let cachedAccelerator = Mutex<CachedAccelerator?>(nil)

    private struct ParsedGPUStats {
        var deviceUtil = 0
        var rendererUtil = 0
        var tilerUtil = 0
        var inUseBytes: UInt64 = 0
        var allocBytes: UInt64 = 0
    }

    public static func sample(now: Date = Date()) -> HostGPUMetrics {
        var name = "Apple GPU"
        var parsedStats = ParsedGPUStats()

        var gotCachedStats = false
        if let cached = cachedAccelerator.withLock({ state -> CachedAccelerator? in
            guard let state else { return nil }
            IOObjectRetain(state.service)
            return state
        }) {
            defer { IOObjectRelease(cached.service) }
            if let stats = copyPerformanceStatistics(for: cached.service) {
                name = cached.name
                extractStats(stats, into: &parsedStats)
                gotCachedStats = true
            }
        }
        if !gotCachedStats, let matching = IOServiceMatching("IOAccelerator") {
            var iterator: io_iterator_t = 0
            let status = IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator)
            if status == KERN_SUCCESS {
                defer { IOObjectRelease(iterator) }
                var chosenService: io_service_t = 0
                while case let service = IOIteratorNext(iterator), service != 0 {
                    defer { IOObjectRelease(service) }
                    if let model = copyStringProperty(for: service, key: "Model")
                        ?? copyStringProperty(for: service, key: "IOClass"),
                       !model.isEmpty {
                        name = model
                    }
                    if let stats = copyPerformanceStatistics(for: service) {
                        var devStats = ParsedGPUStats()
                        extractStats(stats, into: &devStats)

                        if devStats.deviceUtil > 0 || devStats.inUseBytes > 0 || devStats.allocBytes > 0 {
                            parsedStats.deviceUtil = max(parsedStats.deviceUtil, devStats.deviceUtil)
                            parsedStats.rendererUtil = max(parsedStats.rendererUtil, devStats.rendererUtil)
                            parsedStats.tilerUtil = max(parsedStats.tilerUtil, devStats.tilerUtil)
                            parsedStats.inUseBytes = max(parsedStats.inUseBytes, devStats.inUseBytes)
                            parsedStats.allocBytes = max(parsedStats.allocBytes, devStats.allocBytes)
                            IOObjectRetain(service)
                            chosenService = service
                            break
                        }
                    }
                }
                if chosenService != 0 {
                    let nextCached = CachedAccelerator(service: chosenService, name: name)
                    let oldService = cachedAccelerator.withLock { state -> io_service_t in
                        let prev = state?.service ?? 0
                        state = nextCached
                        return prev
                    }
                    if oldService != 0 {
                        IOObjectRelease(oldService)
                    }
                }
            }
        }

        return HostGPUMetrics(
            sampledAt: now,
            acceleratorName: name,
            deviceUtilizationPercent: parsedStats.deviceUtil,
            rendererUtilizationPercent: parsedStats.rendererUtil,
            tilerUtilizationPercent: parsedStats.tilerUtil,
            inUseSystemMemoryBytes: parsedStats.inUseBytes,
            allocSystemMemoryBytes: parsedStats.allocBytes,
            hostThermalState: thermalStateString(ProcessInfo.processInfo.thermalState),
            hostMemoryPressure: sampleMemoryPressureString()
        )
    }

    private static func extractStats(_ stats: [String: Any], into out: inout ParsedGPUStats) {
        out.deviceUtil = max(out.deviceUtil, intValue(stats["Device Utilization %"]))
        out.rendererUtil = max(out.rendererUtil, intValue(stats["Renderer Utilization %"]))
        out.tilerUtil = max(out.tilerUtil, intValue(stats["Tiler Utilization %"]))
        let inUse = uint64Value(stats["In use system memory"])
            ?? uint64Value(stats["In use system memory (driver)"])
            ?? 0
        let alloc = uint64Value(stats["Alloc system memory"]) ?? 0
        out.inUseBytes = max(out.inUseBytes, inUse)
        out.allocBytes = max(out.allocBytes, alloc)
    }

    private static func copyPerformanceStatistics(for service: io_registry_entry_t) -> [String: Any]? {
        guard let raw = IORegistryEntryCreateCFProperty(
            service,
            "PerformanceStatistics" as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue() else {
            return nil
        }
        return raw as? [String: Any]
    }

    private static func copyStringProperty(for service: io_registry_entry_t, key: String) -> String? {
        guard let raw = IORegistryEntryCreateCFProperty(
            service,
            key as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue() else {
            return nil
        }
        return raw as? String
    }

    private static func intValue(_ raw: Any?) -> Int {
        if let n = raw as? NSNumber { return n.intValue }
        return 0
    }

    private static func uint64Value(_ raw: Any?) -> UInt64? {
        if let n = raw as? NSNumber { return n.uint64Value }
        return nil
    }

    private static func thermalStateString(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "nominal"
        }
    }

    private static func sampleMemoryPressureString() -> String {
        var level: Int32 = 1
        var size = MemoryLayout<Int32>.stride
        guard sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 else {
            return "nominal"
        }
        switch level {
        case 2: return "warning"
        case 4: return "critical"
        default: return "nominal"
        }
    }
}
