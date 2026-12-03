import Foundation
import Darwin

/// Reads PlayTools Tier 1 telemetry from zero-FD Seqlock-protected 16 KB shared memory pages.
public enum PTTelemetryShmReader {
    public static let shmSize = 16_384
    public static let expectedMagic: UInt32 = 0x4D43544D // 'MCTM'
    public static let expectedVersion: UInt32 = 1
    private static let ringCapacity = 32
    private static let netFlowRingCapacity = 48
    private static let netFlowEntrySize = 248
    private static let staleThresholdNs: UInt64 = 5_000_000_000

    private static let machTimebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        if info.denom == 0 {
            info.numer = 1
            info.denom = 1
        }
        return info
    }()

    public static func defaultContainerURL(for bundleID: String) -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Containers", isDirectory: true)
            .appendingPathComponent(bundleID, isDirectory: true)
            .appendingPathComponent("Data/Library/Caches/MacOverTelemetry.shm", isDirectory: false)
    }

    /// Resolves the shared memory path in MacOver's host container telemetry directory.
    public static func telemetryFileURL(for bundleID: String) -> URL {
        let sanitized = sanitizeBundleIDForFilename(bundleID)
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Containers/app.makedie.MacOver/Telemetry", isDirectory: true)
            .appendingPathComponent("\(sanitized).shm", isDirectory: false)
    }

    public static func sanitizeBundleIDForFilename(_ bundleID: String) -> String {
        let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "unknown" }
        var sanitized = String(trimmed.map { ch in
            if ch.isASCII && (ch.isLetter || ch.isNumber || ch == "." || ch == "_" || ch == "-") {
                return ch
            }
            return "_"
        })
        while sanitized.hasPrefix(".") {
            sanitized.replaceSubrange(sanitized.startIndex...sanitized.startIndex, with: "_")
        }
        while sanitized.contains("..") {
            sanitized = sanitized.replacingOccurrences(of: "..", with: "__")
        }
        if sanitized.isEmpty || sanitized == "." || sanitized == ".." {
            return "unknown"
        }
        return sanitized
    }

    public static func read(
        for bundleID: String,
        expectedPID: Int32? = nil,
        continuousNowNs: UInt64? = nil
    ) -> Tier1ShmSnapshot? {
        let primaryURL = telemetryFileURL(for: bundleID)
        return read(atPath: primaryURL.path, expectedPID: expectedPID, continuousNowNs: continuousNowNs)
    }

    public static func read(
        atPath path: String,
        expectedPID: Int32? = nil,
        continuousNowNs: UInt64? = nil
    ) -> Tier1ShmSnapshot? {
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { _ = Darwin.close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size >= off_t(shmSize) else {
            return nil
        }

        // Use pread(2) into a user-space buffer instead of mmap(2) so concurrent
        // ftruncate() in a sandboxed guest cannot trigger SIGBUS in the host.
        var snapshotBytes = [UInt8](repeating: 0, count: shmSize)
        var captured = false
        let maxAttempts = 5

        for _ in 0..<maxAttempts {
            guard let seq1 = preadUInt64LE(fd: fd, offset: 16) else {
                return nil
            }
            if (seq1 & 1) != 0 || seq1 == 0 {
                continue
            }

            let readFull = snapshotBytes.withUnsafeMutableBytes { outBuf -> Bool in
                guard let baseAddress = outBuf.baseAddress else { return false }
                return preadExact(fd: fd, buffer: baseAddress, count: shmSize, offset: 0)
            }
            guard readFull else {
                return nil
            }

            guard let seq2 = preadUInt64LE(fd: fd, offset: 16) else {
                return nil
            }

            let headerValid = snapshotBytes.withUnsafeBytes { raw -> Bool in
                guard let base = raw.baseAddress else { return false }
                let bufSeq = loadLE(base, offset: 16, as: UInt64.self)
                guard seq1 == seq2, bufSeq == seq1 else {
                    return false
                }
                let magic = loadLE(base, offset: 0, as: UInt32.self)
                let version = loadLE(base, offset: 4, as: UInt32.self)
                return magic == expectedMagic && version == expectedVersion
            }

            if headerValid {
                captured = true
                break
            }
        }

        guard captured else { return nil }
        return decode(snapshotBytes, expectedPID: expectedPID, continuousNowNs: continuousNowNs)
    }

    private static func preadExact(
        fd: Int32,
        buffer: UnsafeMutableRawPointer,
        count: Int,
        offset: off_t
    ) -> Bool {
        var totalRead = 0
        while totalRead < count {
            let n = Darwin.pread(
                fd,
                buffer.advanced(by: totalRead),
                count - totalRead,
                offset + off_t(totalRead)
            )
            if n > 0 {
                totalRead += n
            } else if n == 0 {
                return false
            } else if errno == EINTR {
                continue
            } else {
                return false
            }
        }
        return true
    }

    private static func preadUInt64LE(fd: Int32, offset: off_t) -> UInt64? {
        var raw = UInt64(0)
        let ok = withUnsafeMutableBytes(of: &raw) { buf -> Bool in
            guard let base = buf.baseAddress else { return false }
            return preadExact(fd: fd, buffer: base, count: MemoryLayout<UInt64>.size, offset: offset)
        }
        return ok ? UInt64(littleEndian: raw) : nil
    }

    public static func decode(
        _ bytes: [UInt8],
        expectedPID: Int32? = nil,
        continuousNowNs: UInt64? = nil
    ) -> Tier1ShmSnapshot? {
        guard bytes.count >= shmSize else { return nil }
        return bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return nil }
            let magic = loadLE(base, offset: 0, as: UInt32.self)
            let version = loadLE(base, offset: 4, as: UInt32.self)
            guard magic == expectedMagic, version == expectedVersion else {
                return nil
            }

            let pid = loadLE(base, offset: 8, as: Int32.self)
            if let expectedPID, pid != expectedPID {
                return nil
            }

            let flags = Tier1ShmSnapshot.Flags(rawValue: loadLE(base, offset: 12, as: UInt32.self))
            let sequence = loadLE(base, offset: 16, as: UInt64.self)
            let lastUpdateNs = loadLE(base, offset: 24, as: UInt64.self)
            let startNs = loadLE(base, offset: 32, as: UInt64.self)
            let spoofedRamBytes = loadLE(base, offset: 40, as: UInt64.self)
            let targetFps = loadLE(base, offset: 48, as: UInt32.self)
            let svcPatchedSites = loadLE(base, offset: 52, as: UInt32.self)

            let coercedMachine = readCString(base, offset: 56, maxLength: 32)
            let coercedIOS = readCString(base, offset: 88, maxLength: 16)

            let presentedFpsBits = loadLE(base, offset: 104, as: UInt32.self)
            let presentedFps = Double(Float(bitPattern: presentedFpsBits))
            let frameP95 = loadLE(base, offset: 108, as: UInt32.self)
            let frameP99 = loadLE(base, offset: 112, as: UInt32.self)
            let hitchesTotal = loadLE(base, offset: 116, as: UInt32.self)
            let gpuFrameUs = loadLE(base, offset: 120, as: UInt32.self)
            let kernelWaitUs = loadLE(base, offset: 124, as: UInt32.self)
            let shaderCount = loadLE(base, offset: 128, as: UInt32.self)
            let maxCompileUs = loadLE(base, offset: 132, as: UInt32.self)
            let shaderTotalUs = loadLE(base, offset: 136, as: UInt64.self)

            let drawableWidth = loadLE(base, offset: 144, as: UInt32.self)
            let drawableHeight = loadLE(base, offset: 148, as: UInt32.self)
            let drawableScale = Float(bitPattern: loadLE(base, offset: 152, as: UInt32.self))
            let logicalWidth = loadLE(base, offset: 156, as: UInt32.self)
            let logicalHeight = loadLE(base, offset: 160, as: UInt32.self)

            let inputLatencyP95 = loadLE(base, offset: 164, as: UInt32.self)
            let inputEventsPerSec = loadLE(base, offset: 168, as: UInt32.self)
            let svcTrapsPerSec = loadLE(base, offset: 172, as: UInt32.self)
            let svcTrapsTotal = loadLE(base, offset: 176, as: UInt64.self)
            let svcBlockedCount = loadLE(base, offset: 184, as: UInt64.self)
            let inprocURLBlocked = loadLE(base, offset: 192, as: UInt64.self)
            let inprocDNSBlocked = loadLE(base, offset: 200, as: UInt64.self)
            let inprocMock200 = loadLE(base, offset: 208, as: UInt64.self)
            let bridgeConnected = loadLE(base, offset: 216, as: UInt32.self) != 0
            let bridgeRpcCount = loadLE(base, offset: 220, as: UInt32.self)

            var probes = [UInt64]()
            probes.reserveCapacity(64)
            for idx in 0..<64 {
                probes.append(loadLE(base, offset: 256 + idx * 8, as: UInt64.self))
            }

            let topSvc = readHotEntries(base, offset: 768, count: 8) { ShieldProbeCatalog.syscallName(for: $0) }
            let topSysctl = readHotEntries(base, offset: 896, count: 8) { id in
                let idx = Int(id)
                if idx >= 0 && idx < ShieldProbeCatalog.sysctlNames.count {
                    return ShieldProbeCatalog.sysctlNames[idx]
                }
                return "sysctl#\(id)"
            }

            let eventHead = loadLE(base, offset: 1024, as: UInt32.self)
            let eventTail = loadLE(base, offset: 1028, as: UInt32.self)
            let droppedEvents = loadLE(base, offset: 1032, as: UInt64.self)
            let recentEvents = readEvents(base, head: eventHead, tail: eventTail)

            let netFlowHead = loadLE(base, offset: 2112, as: UInt32.self)
            let netFlowCount = loadLE(base, offset: 2116, as: UInt32.self)
            let droppedNetFlows = loadLE(base, offset: 2128, as: UInt64.self)
            let recentNetFlows = readNetFlows(base, head: netFlowHead, count: netFlowCount)

            let nowNs = continuousNowNs ?? currentContinuousNs()
            let isStale = lastUpdateNs == 0 || (nowNs > lastUpdateNs && (nowNs - lastUpdateNs) > staleThresholdNs)

            return Tier1ShmSnapshot(
                pid: pid,
                flags: flags,
                sequence: sequence,
                lastUpdateContinuousNs: lastUpdateNs,
                startContinuousNs: startNs,
                spoofedRamBytes: spoofedRamBytes,
                targetFps: targetFps,
                svcPatchedSitesCount: svcPatchedSites,
                coercedMachine: coercedMachine,
                coercedIOSVersion: coercedIOS,
                presentedFps: presentedFps,
                frameTimeP95Us: frameP95,
                frameTimeP99Us: frameP99,
                hitchesTotal: hitchesTotal,
                gpuFrameUs: gpuFrameUs,
                kernelWaitUs: kernelWaitUs,
                shaderCompileCount: shaderCount,
                maxSingleCompileUs: maxCompileUs,
                shaderCompileTotalUs: shaderTotalUs,
                drawableWidth: drawableWidth,
                drawableHeight: drawableHeight,
                drawableScale: drawableScale,
                logicalWidth: logicalWidth,
                logicalHeight: logicalHeight,
                inputLatencyP95Us: inputLatencyP95,
                inputEventsPerSec: inputEventsPerSec,
                svcTrapsPerSec: svcTrapsPerSec,
                svcTrapsTotal: svcTrapsTotal,
                svcBlockedSyscallCount: svcBlockedCount,
                inprocUrlBlocked: inprocURLBlocked,
                inprocDnsBlocked: inprocDNSBlocked,
                inprocMock200: inprocMock200,
                bridgeConnected: bridgeConnected,
                bridgeRpcCount: bridgeRpcCount,
                shieldProbes: probes,
                topSvc: topSvc,
                topSysctl: topSysctl,
                recentEvents: recentEvents,
                droppedEvents: droppedEvents,
                recentNetFlows: recentNetFlows,
                droppedNetFlows: droppedNetFlows,
                isStale: isStale
            )
        }
    }

    private static func readHotEntries(
        _ base: UnsafeRawPointer,
        offset: Int,
        count: Int,
        nameResolver: (UInt32) -> String
    ) -> [TelemetryHotEntry] {
        var entries: [TelemetryHotEntry] = []
        entries.reserveCapacity(count)
        for idx in 0..<count {
            let entryOffset = offset + idx * 16
            let keyID = loadLE(base, offset: entryOffset, as: UInt32.self)
            let hits = loadLE(base, offset: entryOffset + 8, as: UInt64.self)
            guard hits > 0 else { continue }
            entries.append(TelemetryHotEntry(keyID: keyID, name: nameResolver(keyID), hits: hits))
        }
        return entries.sorted { $0.hits > $1.hits }
    }

    private static func readEvents(
        _ base: UnsafeRawPointer,
        head: UInt32,
        tail: UInt32
    ) -> [TelemetryRingEvent] {
        guard head != tail else { return [] }
        let startIndex: Int
        let available: Int
        if Int(head) < ringCapacity && Int(tail) < ringCapacity {
            available = head >= tail
                ? Int(head - tail)
                : (ringCapacity - Int(tail) + Int(head))
            startIndex = Int(tail)
        } else if head > tail {
            let rawCount = head - tail
            available = Int(min(UInt32(ringCapacity), rawCount))
            startIndex = Int((head - UInt32(available)) % UInt32(ringCapacity))
        } else {
            return []
        }
        guard available > 0 else { return [] }
        var events: [TelemetryRingEvent] = []
        events.reserveCapacity(available)
        for offset in 0..<available {
            let slot = (startIndex + offset) % ringCapacity
            let evOffset = 1088 + slot * 32
            let ts = loadLE(base, offset: evOffset, as: UInt64.self)
            let kind = loadLE(base, offset: evOffset + 8, as: UInt32.self)
            let probeOrID = loadLE(base, offset: evOffset + 12, as: UInt32.self)
            let durationUs = loadLE(base, offset: evOffset + 16, as: UInt32.self)
            let detailU64 = loadLE(base, offset: evOffset + 24, as: UInt64.self)
            events.append(TelemetryRingEvent(
                timestampNs: ts,
                kind: kind,
                probeOrID: probeOrID,
                durationUs: durationUs,
                detailU64: detailU64
            ))
        }
        return events
    }

    private static func readNetFlows(
        _ base: UnsafeRawPointer,
        head: UInt32,
        count: UInt32
    ) -> [TelemetryNetFlowRecord] {
        let available = min(Int(count), netFlowRingCapacity)
        guard available > 0 else { return [] }
        let normalizedHead = Int(head) % netFlowRingCapacity
        let oldest = (normalizedHead + netFlowRingCapacity - available) % netFlowRingCapacity
        var flows: [TelemetryNetFlowRecord] = []
        flows.reserveCapacity(available)
        for offset in 0..<available {
            let slot = (oldest + offset) % netFlowRingCapacity
            let entryOffset = 2144 + slot * netFlowEntrySize
            let flowSeq = loadLE(base, offset: entryOffset, as: UInt64.self)
            let host = readCString(base, offset: entryOffset + 24, maxLength: 96)
            guard flowSeq > 0, !host.isEmpty else { continue }
            let timestampMs = loadLE(base, offset: entryOffset + 8, as: UInt64.self)
            let port = loadLE(base, offset: entryOffset + 16, as: UInt16.self)
            let proto = loadLE(base, offset: entryOffset + 18, as: UInt8.self)
            let disposition = loadLE(base, offset: entryOffset + 19, as: UInt8.self)
            let methodID = loadLE(base, offset: entryOffset + 20, as: UInt8.self)
            let sourceLayer = loadLE(base, offset: entryOffset + 21, as: UInt8.self)
            let path = readCString(base, offset: entryOffset + 120, maxLength: 96)
            let matchedRule = readCString(base, offset: entryOffset + 216, maxLength: 32)
            flows.append(TelemetryNetFlowRecord(
                flowSeq: flowSeq,
                timestampMs: timestampMs,
                port: port,
                proto: proto,
                disposition: disposition,
                methodID: methodID,
                sourceLayer: sourceLayer,
                host: host,
                path: path,
                matchedRule: matchedRule
            ))
        }
        return flows.sorted { $0.flowSeq < $1.flowSeq }
    }

    private static func loadLE<T>(_ base: UnsafeRawPointer, offset: Int, as type: T.Type) -> T {
        base.loadUnaligned(fromByteOffset: offset, as: type)
    }

    private static func readCString(_ base: UnsafeRawPointer, offset: Int, maxLength: Int) -> String {
        let ptr = base.advanced(by: offset).assumingMemoryBound(to: UInt8.self)
        var length = 0
        while length < maxLength && ptr[length] != 0 {
            length += 1
        }
        let buffer = UnsafeBufferPointer(start: ptr, count: length)
        return String(bytes: buffer, encoding: .utf8) ?? ""
    }

    private static func currentContinuousNs() -> UInt64 {
        let ticks = mach_continuous_time()
        if machTimebase.numer == machTimebase.denom {
            return ticks
        }
        return (ticks / UInt64(machTimebase.denom)) * UInt64(machTimebase.numer)
            + ((ticks % UInt64(machTimebase.denom)) * UInt64(machTimebase.numer)) / UInt64(machTimebase.denom)
    }
}
