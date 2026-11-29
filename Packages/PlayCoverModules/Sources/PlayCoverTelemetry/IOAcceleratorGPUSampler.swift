import Foundation
import Darwin
import IOKit

/// Samples host Apple GPU utilization, memory allocation, thermal state, and VM memory pressure.
public enum IOAcceleratorGPUSampler {
    public static func sample(now: Date = Date()) -> HostGPUMetrics {
        var name = "Apple GPU"
        var deviceUtil = 0
        var rendererUtil = 0
        var tilerUtil = 0
        var inUseBytes: UInt64 = 0
        var allocBytes: UInt64 = 0

        if let matching = IOServiceMatching("IOAccelerator") {
            var iterator: io_iterator_t = 0
            let status = IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator)
            if status == KERN_SUCCESS {
                defer { IOObjectRelease(iterator) }
                var service = IOIteratorNext(iterator)
                while service != 0 {
                    defer { IOObjectRelease(service) }
                    if let props = copyProperties(for: service) {
                        if let model = (props["Model"] as? String) ?? (props["IOClass"] as? String),
                           !model.isEmpty {
                            name = model
                        }
                        if let stats = props["PerformanceStatistics"] as? [String: Any] {
                            let dev = intValue(stats["Device Utilization %"])
                            let ren = intValue(stats["Renderer Utilization %"])
                            let til = intValue(stats["Tiler Utilization %"])
                            let inUse = uint64Value(stats["In use system memory"])
                                ?? uint64Value(stats["In use system memory (driver)"])
                                ?? 0
                            let alloc = uint64Value(stats["Alloc system memory"]) ?? 0

                            if dev > 0 || inUse > 0 || alloc > 0 {
                                deviceUtil = max(deviceUtil, dev)
                                rendererUtil = max(rendererUtil, ren)
                                tilerUtil = max(tilerUtil, til)
                                inUseBytes = max(inUseBytes, inUse)
                                allocBytes = max(allocBytes, alloc)
                                break
                            }
                        }
                    }
                    service = IOIteratorNext(iterator)
                }
            }
        }

        return HostGPUMetrics(
            sampledAt: now,
            acceleratorName: name,
            deviceUtilizationPercent: deviceUtil,
            rendererUtilizationPercent: rendererUtil,
            tilerUtilizationPercent: tilerUtil,
            inUseSystemMemoryBytes: inUseBytes,
            allocSystemMemoryBytes: allocBytes,
            hostThermalState: thermalStateString(ProcessInfo.processInfo.thermalState),
            hostMemoryPressure: sampleMemoryPressureString()
        )
    }

    private static func copyProperties(for service: io_registry_entry_t) -> [String: Any]? {
        var unmanaged: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(service, &unmanaged, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let dict = unmanaged?.takeRetainedValue() as? [String: Any] else {
            return nil
        }
        return dict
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
