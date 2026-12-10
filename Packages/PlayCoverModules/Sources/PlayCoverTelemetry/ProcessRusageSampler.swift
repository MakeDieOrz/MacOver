import Foundation
import Darwin

/// Previous raw sample stored per PID to compute instantaneous rates between ticks.
public struct PreviousProcessSample: Sendable {
    public let cpuTimeNs: UInt64
    public let diskReadBytes: UInt64
    public let diskWriteBytes: UInt64
    public let interruptWakeups: UInt64
    public let idleWakeups: UInt64
    public let sampledAt: Date

    public init(
        cpuTimeNs: UInt64,
        diskReadBytes: UInt64,
        diskWriteBytes: UInt64,
        interruptWakeups: UInt64,
        idleWakeups: UInt64,
        sampledAt: Date
    ) {
        self.cpuTimeNs = cpuTimeNs
        self.diskReadBytes = diskReadBytes
        self.diskWriteBytes = diskWriteBytes
        self.interruptWakeups = interruptWakeups
        self.idleWakeups = idleWakeups
        self.sampledAt = sampledAt
    }
}

/// Samples Tier 0 per-process CPU, memory footprint, disk I/O, wakeups, threads, and optional sockets via libproc.
public enum ProcessRusageSampler {
    private static let machTimebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        if info.denom == 0 {
            info.numer = 1
            info.denom = 1
        }
        return info
    }()

    public static func sample(
        pid: Int32,
        previous: PreviousProcessSample?,
        spoofedRamBytes: UInt64,
        now: Date = Date(),
        includeSocketCount: Bool = false
    ) -> (metrics: ProcessTier0Metrics, current: PreviousProcessSample)? {
        guard pid > 0 else { return nil }

        var rusage = rusage_info_v6()
        let rc = withUnsafeMutablePointer(to: &rusage) { ptr in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rusagePtr in
                proc_pid_rusage(pid, RUSAGE_INFO_V6, rusagePtr)
            }
        }
        guard rc == 0 else { return nil }

        let totalMachTicks = rusage.ri_user_time &+ rusage.ri_system_time
        let cpuTimeNs = (totalMachTicks &* UInt64(machTimebase.numer)) / UInt64(machTimebase.denom)

        var taskInfo = proc_taskinfo()
        let taskInfoSize = Int32(MemoryLayout<proc_taskinfo>.stride)
        let gotTaskInfo = withUnsafeMutablePointer(to: &taskInfo) { ptr in
            proc_pidinfo(pid, PROC_PIDTASKINFO, 0, ptr, taskInfoSize)
        }
        let threadCount = gotTaskInfo == taskInfoSize ? Int(taskInfo.pti_threadnum) : 0

        var cpuPercent = 0.0
        var diskReadPerSec: UInt64 = 0
        var diskWritePerSec: UInt64 = 0
        var irqWakeupsPerSec = 0.0
        var idleWakeupsPerSec = 0.0

        if let prev = previous {
            let dt = now.timeIntervalSince(prev.sampledAt)
            if dt > 0.05 {
                if cpuTimeNs >= prev.cpuTimeNs {
                    cpuPercent = (Double(cpuTimeNs - prev.cpuTimeNs) / 1_000_000_000.0) / dt * 100.0
                }
                if rusage.ri_diskio_bytesread >= prev.diskReadBytes {
                    diskReadPerSec = UInt64(Double(rusage.ri_diskio_bytesread - prev.diskReadBytes) / dt)
                }
                if rusage.ri_diskio_byteswritten >= prev.diskWriteBytes {
                    diskWritePerSec = UInt64(Double(rusage.ri_diskio_byteswritten - prev.diskWriteBytes) / dt)
                }
                if rusage.ri_interrupt_wkups >= prev.interruptWakeups {
                    irqWakeupsPerSec = Double(rusage.ri_interrupt_wkups - prev.interruptWakeups) / dt
                }
                if rusage.ri_pkg_idle_wkups >= prev.idleWakeups {
                    idleWakeupsPerSec = Double(rusage.ri_pkg_idle_wkups - prev.idleWakeups) / dt
                }
            }
        }

        let coreCount = max(1, ProcessInfo.processInfo.activeProcessorCount)
        let hostCPUPercent = cpuPercent / Double(coreCount)

        let physFootprint = rusage.ri_phys_footprint
        let peakFootprint = max(physFootprint, rusage.ri_lifetime_max_phys_footprint)
        let jetsamRatio = spoofedRamBytes > 0 ? Double(physFootprint) / Double(spoofedRamBytes) : 0.0
        let jetsamPressure: JetsamPressureBand
        if jetsamRatio >= 0.90 {
            jetsamPressure = .critical
        } else if jetsamRatio >= 0.70 {
            jetsamPressure = .warning
        } else {
            jetsamPressure = .nominal
        }

        let metrics = ProcessTier0Metrics(
            pid: pid,
            sampledAt: now,
            cpuPercent: cpuPercent,
            hostCPUPercent: hostCPUPercent,
            threadCount: threadCount,
            physFootprintBytes: physFootprint,
            peakFootprintBytes: peakFootprint,
            spoofedRamBytes: spoofedRamBytes,
            jetsamUsageRatio: jetsamRatio,
            jetsamPressure: jetsamPressure,
            diskReadBytesPerSec: diskReadPerSec,
            diskWriteBytesPerSec: diskWritePerSec,
            logicalWriteBytesTotal: rusage.ri_logical_writes,
            neuralFootprintBytes: rusage.ri_neural_footprint,
            interruptWakeupsPerSec: irqWakeupsPerSec,
            idleWakeupsPerSec: idleWakeupsPerSec,
            activeSocketCount: includeSocketCount ? sampleSocketCount(pid: pid) : nil
        )

        let current = PreviousProcessSample(
            cpuTimeNs: cpuTimeNs,
            diskReadBytes: rusage.ri_diskio_bytesread,
            diskWriteBytes: rusage.ri_diskio_byteswritten,
            interruptWakeups: rusage.ri_interrupt_wkups,
            idleWakeups: rusage.ri_pkg_idle_wkups,
            sampledAt: now
        )

        return (metrics, current)
    }

    private static func sampleSocketCount(pid: Int32) -> Int? {
        let maxFDs = 2048
        let stride = MemoryLayout<proc_fdinfo>.stride
        let neededBytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard neededBytes > 0 else { return nil }
        let capacity = min(maxFDs, Int(neededBytes) / stride + 16)
        var buffer = [proc_fdinfo](repeating: proc_fdinfo(), count: capacity)
        let actualBytes = buffer.withUnsafeMutableBytes { raw in
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, raw.baseAddress, Int32(capacity * stride))
        }
        guard actualBytes > 0 else { return nil }
        let count = Int(actualBytes) / stride
        var socketCount = 0
        for idx in 0..<count where buffer[idx].proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
            socketCount += 1
        }
        return socketCount
    }
}
