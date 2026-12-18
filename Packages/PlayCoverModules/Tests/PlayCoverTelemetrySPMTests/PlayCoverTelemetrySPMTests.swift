import Foundation
import Testing
import PlayCoverNetwork
@testable import PlayCoverTelemetry

@Suite("PlayCoverTelemetry")
struct PlayCoverTelemetrySPMTests {
    @Test("Tier 1 Seqlock decodes valid 16KB page and rejects odd seq, bad magic, and wrong PID")
    func testShmSeqlockDecode() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TelemetryShmTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let shmURL = tmpDir.appendingPathComponent("com.example.test.shm")
        var bytes = [UInt8](repeating: 0, count: PTTelemetryShmReader.shmSize)

        writeLE(&bytes, offset: 0, value: PTTelemetryShmReader.expectedMagic)
        writeLE(&bytes, offset: 4, value: PTTelemetryShmReader.expectedVersion)
        writeLE(&bytes, offset: 8, value: Int32(4321))
        writeLE(&bytes, offset: 12, value: Tier1ShmSnapshot.Flags([.shmActive, .bypassEnabled, .svcActive]).rawValue)
        writeLE(&bytes, offset: 16, value: UInt64(12))
        writeLE(&bytes, offset: 24, value: UInt64(10_000_000_000))
        writeLE(&bytes, offset: 32, value: UInt64(1_000_000_000))
        writeLE(&bytes, offset: 40, value: UInt64(6_000_000_000))
        writeLE(&bytes, offset: 48, value: UInt32(120))
        writeLE(&bytes, offset: 52, value: UInt32(18))
        writeCString(&bytes, offset: 56, maxLen: 32, string: "iPad14,3")
        writeCString(&bytes, offset: 88, maxLen: 16, string: "17.4.1")
        writeLE(&bytes, offset: 104, value: Float(119.5).bitPattern)
        writeLE(&bytes, offset: 108, value: UInt32(8500))
        writeLE(&bytes, offset: 120, value: UInt32(4200))
        writeLE(&bytes, offset: 128, value: UInt32(9))
        writeLE(&bytes, offset: 144, value: UInt32(2560))
        writeLE(&bytes, offset: 148, value: UInt32(1600))
        writeLE(&bytes, offset: 152, value: Float(2.0).bitPattern)
        writeLE(&bytes, offset: 172, value: UInt32(45))
        writeLE(&bytes, offset: 176, value: UInt64(900))
        writeLE(&bytes, offset: 192, value: UInt64(3))
        writeLE(&bytes, offset: 200, value: UInt64(4))
        writeLE(&bytes, offset: 208, value: UInt64(5))
        writeLE(&bytes, offset: 216, value: UInt32(1))
        writeLE(&bytes, offset: 220, value: UInt32(7))

        // Probe 0 = 42, Probe 2 = 10, Probe 18 = 18
        writeLE(&bytes, offset: 256 + 0 * 8, value: UInt64(42))
        writeLE(&bytes, offset: 256 + 2 * 8, value: UInt64(10))
        writeLE(&bytes, offset: 256 + 18 * 8, value: UInt64(18))

        // top_svc[0]: sysctl (#202) -> 77 hits
        writeLE(&bytes, offset: 768, value: UInt32(202))
        writeLE(&bytes, offset: 768 + 8, value: UInt64(77))

        // top_sysctl[0]: hw.targettype (#0) -> 55 hits
        writeLE(&bytes, offset: 896, value: UInt32(0))
        writeLE(&bytes, offset: 896 + 8, value: UInt64(55))

        // Ring event 0
        writeLE(&bytes, offset: 1024, value: UInt32(1)) // head
        writeLE(&bytes, offset: 1028, value: UInt32(0)) // tail
        writeLE(&bytes, offset: 1032, value: UInt64(2)) // dropped
        writeLE(&bytes, offset: 1088, value: UInt64(9_500_000_000))
        writeLE(&bytes, offset: 1088 + 8, value: UInt32(3))
        writeLE(&bytes, offset: 1088 + 12, value: UInt32(19))
        writeLE(&bytes, offset: 1088 + 16, value: UInt32(320))
        writeLE(&bytes, offset: 1088 + 24, value: UInt64(0xCAFE))

        try Data(bytes).write(to: shmURL)

        let snap = PTTelemetryShmReader.read(
            atPath: shmURL.path,
            expectedPID: 4321,
            continuousNowNs: 11_000_000_000
        )
        #expect(snap != nil)
        #expect(snap?.pid == 4321)
        #expect(snap?.coercedMachine == "iPad14,3")
        #expect(snap?.coercedIOSVersion == "17.4.1")
        #expect(snap?.presentedFps == 119.5)
        #expect(snap?.svcPatchedSitesCount == 18)
        #expect(snap?.bridgeConnected == true)
        #expect(snap?.bridgeRpcCount == 7)
        #expect(snap?.inprocUrlBlocked == 3)
        #expect(snap?.inprocDnsBlocked == 4)
        #expect(snap?.inprocMock200 == 5)
        #expect(snap?.topSvc.first?.name == "sysctl")
        #expect(snap?.topSysctl.first?.name == "hw.targettype")
        #expect(snap?.recentEvents.count == 1)
        #expect(snap?.recentEvents.first?.detailU64 == 0xCAFE)
        #expect(snap?.droppedEvents == 2)
        #expect(snap?.isStale == false)

        // Stale check (> 5s elapsed)
        let staleSnap = PTTelemetryShmReader.read(
            atPath: shmURL.path,
            expectedPID: 4321,
            continuousNowNs: 20_000_000_000
        )
        #expect(staleSnap?.isStale == true)

        // Wrong PID rejected
        #expect(PTTelemetryShmReader.read(atPath: shmURL.path, expectedPID: 9999) == nil)

        // Odd seq rejected
        writeLE(&bytes, offset: 16, value: UInt64(13))
        try Data(bytes).write(to: shmURL)
        #expect(PTTelemetryShmReader.read(atPath: shmURL.path, expectedPID: 4321) == nil)

        // Bad magic rejected
        writeLE(&bytes, offset: 16, value: UInt64(14))
        writeLE(&bytes, offset: 0, value: UInt32(0xDEADBEEF))
        try Data(bytes).write(to: shmURL)
        #expect(PTTelemetryShmReader.read(atPath: shmURL.path, expectedPID: 4321) == nil)
    }

    @Test("ProcessRusageSampler and IOAcceleratorGPUSampler sample current host process")
    func testSamplersOnCurrentProcess() {
        let sampled = ProcessRusageSampler.sample(
            pid: getpid(),
            previous: nil,
            spoofedRamBytes: 8 * 1024 * 1024 * 1024
        )
        #expect(sampled != nil)
        #expect((sampled?.metrics.physFootprintBytes ?? 0) > 0)
        #expect((sampled?.metrics.threadCount ?? 0) >= 1)
        #expect((sampled?.metrics.jetsamUsageRatio ?? 0) > 0)

        let gpu = IOAcceleratorGPUSampler.sample()
        #expect(!gpu.acceleratorName.isEmpty)
        #expect(["nominal", "fair", "serious", "critical"].contains(gpu.hostThermalState))
    }

    @Test("IPSCrashReportParser classifies PlayTools, Jetsam, CodeSigning, and Guest crashes")
    func testIPSCrashParser() {
        let playToolsHeader = "{\"app_name\":\"SampleGame\",\"timestamp\":\"2026-11-28 10:00:00.0000 +0800\","
            + "\"bundleID\":\"com.example.game\"}\n"
        let playToolsBody = "{\"procName\":\"SampleGame\","
            + "\"exception\":{\"type\":\"EXC_BAD_ACCESS\",\"signal\":\"SIGSEGV\"},"
            + "\"termination\":{\"namespace\":\"SIGNAL\",\"indicator\":\"Segmentation fault: 11\"},"
            + "\"faultingThread\":0,\"threads\":[{\"frames\":[{\"imageIndex\":0,"
            + "\"imageOffset\":4096,\"symbol\":\"pt_hook\"}]}],"
            + "\"usedImages\":[{\"name\":\"PlayTools\","
            + "\"path\":\"/Applications/MacOver.app/Contents/Frameworks/PlayTools.framework/PlayTools\"}]}"
        let parsedHook = IPSCrashReportParser.parseReport(
            text: playToolsHeader + playToolsBody,
            filePath: "/tmp/hook.ips"
        )
        #expect(parsedHook?.bundleID == "com.example.game")
        #expect(parsedHook?.category == .playToolsHook)
        #expect(parsedHook?.blamedBinary == "PlayTools")
        #expect(parsedHook?.topFrames.count == 1)

        let jetsamIPS = "{\"app_name\":\"SampleGame\",\"bundleID\":\"com.example.game\"}\n"
            + "{\"procName\":\"SampleGame\",\"exception\":{\"type\":\"EXC_RESOURCE\"},"
            + "\"termination\":{\"namespace\":\"JETSAM\",\"indicator\":\"memory limit\"},"
            + "\"faultingThread\":0,\"threads\":[{\"frames\":[]}],\"usedImages\":[]}"
        let parsedJetsam = IPSCrashReportParser.parseReport(text: jetsamIPS, filePath: "/tmp/jetsam.ips")
        #expect(parsedJetsam?.category == .jetsamMemory)

        let csIPS = "{\"app_name\":\"SampleGame\",\"bundleID\":\"com.example.game\"}\n"
            + "{\"procName\":\"SampleGame\",\"exception\":{\"type\":\"EXC_CRASH\",\"signal\":\"SIGKILL\"},"
            + "\"termination\":{\"namespace\":\"CODESIGNING\",\"indicator\":\"Code Signature Invalid\"},"
            + "\"faultingThread\":0,\"threads\":[{\"frames\":[]}],\"usedImages\":[]}"
        let parsedCS = IPSCrashReportParser.parseReport(text: csIPS, filePath: "/tmp/cs.ips")
        #expect(parsedCS?.category == .codesigning)

        let guestIPS = "{\"app_name\":\"SampleGame\",\"bundleID\":\"com.example.game\"}\n"
            + "{\"procName\":\"SampleGame\",\"exception\":{\"type\":\"EXC_BREAKPOINT\",\"signal\":\"SIGTRAP\"},"
            + "\"termination\":{\"namespace\":\"SIGNAL\",\"indicator\":\"Trace/BPT trap\"},"
            + "\"faultingThread\":0,\"threads\":[{\"frames\":[{\"imageIndex\":0,\"imageOffset\":128}]}],"
            + "\"usedImages\":[{\"name\":\"SampleGame\",\"path\":\"/Users/test/SampleGame.app/SampleGame\"}]}"
        let parsedGuest = IPSCrashReportParser.parseReport(text: guestIPS, filePath: "/tmp/guest.ips")
        #expect(parsedGuest?.category == .guestApp)
    }

    @Test("AppStorageAnalyzer computes 5 buckets and honors TTL cache and invalidation")
    func testAppStorageAnalyzer() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("StorageAnalyzerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let appDir = root.appendingPathComponent("Game.app", isDirectory: true)
        let containerDir = root.appendingPathComponent("Container", isDirectory: true)
        let metalDir = containerDir.appendingPathComponent("Data/Library/Caches/com.apple.metal", isDirectory: true)
        let docsDir = containerDir.appendingPathComponent("Data/Documents", isDirectory: true)
        let backupDir = root.appendingPathComponent("Backups", isDirectory: true)
        let metaDir = root.appendingPathComponent("Metadata", isDirectory: true)

        for dir in [appDir, metalDir, docsDir, backupDir, metaDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        try Data(repeating: 0xAA, count: 8192).write(to: appDir.appendingPathComponent("Binary"))
        try Data(repeating: 0xBB, count: 4096).write(to: docsDir.appendingPathComponent("save.dat"))
        try Data(repeating: 0xCC, count: 16_384).write(to: metalDir.appendingPathComponent("shader.metallib"))
        try Data(repeating: 0xDD, count: 2048).write(to: backupDir.appendingPathComponent("bkp.tar"))
        try Data(repeating: 0xEE, count: 1024).write(to: metaDir.appendingPathComponent("plist"))

        let analyzer = AppStorageAnalyzer(ttlSeconds: 300)
        let targets = AppStorageAnalyzer.Targets(
            appBundleURL: appDir,
            containerURL: containerDir,
            backupsURL: backupDir,
            metadataURL: metaDir
        )
        let t0 = Date(timeIntervalSince1970: 1000)
        let first = await analyzer.analyze(bundleID: "com.example.stor", targets: targets, now: t0)
        #expect(first.appBundleBytes > 0)
        #expect(first.guestDataBytes > 0)
        #expect(first.guestCachesBytes >= first.metalShaderCacheBytes)
        #expect(first.metalShaderCacheBytes > 0)
        #expect(first.backupsBytes > 0)
        #expect(first.metadataBytes > 0)
        let expectedSum = first.appBundleBytes + first.guestDataBytes
            + first.guestCachesBytes + first.backupsBytes + first.metadataBytes
        #expect(first.totalBytes == expectedSum)

        // Mutate file while cached -> TTL hit returns stale `first.sampledAt`
        try Data(repeating: 0xFF, count: 32_768).write(to: appDir.appendingPathComponent("Extra"))
        let tCached = t0.addingTimeInterval(60)
        let cached = await analyzer.analyze(bundleID: "com.example.stor", targets: targets, now: tCached)
        #expect(cached.sampledAt == first.sampledAt)

        await analyzer.invalidate(bundleID: "com.example.stor")
        let tRefreshed = t0.addingTimeInterval(61)
        let refreshed = await analyzer.analyze(bundleID: "com.example.stor", targets: targets, now: tRefreshed)
        #expect(refreshed.appBundleBytes >= first.appBundleBytes)
    }

    @Test("TelemetryRingBuffer and ShieldProbeCatalog maintain domain/sysctl counts and intensity")
    func testRingBufferAndCatalog() {
        var ring = TelemetryRingBuffer<Int>(capacity: 3)
        for v in 1...5 {
            ring.append(v)
        }
        #expect(ring.orderedElements() == [3, 4, 5])

        #expect(ShieldProbeCatalog.domains.count == 11)
        #expect(ShieldProbeCatalog.probes.count == 36)
        #expect(ShieldProbeCatalog.sysctlNames.count == 95)

        var prev = [UInt64](repeating: 0, count: 64)
        var curr = [UInt64](repeating: 0, count: 64)
        curr[18] = 18 // gauge only
        curr[2] = 50  // security probe
        let res = ShieldProbeCatalog.summarizeDomains(probes: curr, previousProbes: prev, elapsedSeconds: 1.0)
        #expect(res.domains.count == 11)
        #expect(res.securityPerSec == 50.0)
        #expect(res.intensity == .activeAntiCheat)

        prev = curr
        curr[2] = 52
        let low = ShieldProbeCatalog.summarizeDomains(probes: curr, previousProbes: prev, elapsedSeconds: 1.0)
        #expect(low.intensity == .standardSDK)
    }

    @Test("TelemetryEngineActor pollOnce populates TelemetryStore from active process and capture store")
    func testEnginePollOncePopulatesStore() async {
        let store = await MainActor.run { TelemetryStore() }
        let captureStore = TrafficCaptureStore(bundleID: "com.example.live")
        captureStore.recordRxBytes(4096)
        captureStore.recordTxBytes(1024)
        captureStore.incrementActiveConnections()

        let engine = TelemetryEngineActor(store: store)
        await engine.updateTrackedProcesses([
            TelemetryEngineActor.TrackedProcess(
                bundleID: "com.example.live",
                pid: getpid(),
                defaultSpoofedRamBytes: 4 * 1024 * 1024 * 1024,
                captureStore: captureStore
            )
        ])
        await engine.recordLaunchMetric(bundleID: "com.example.live", durationMs: 312.5, usedFastPath: true)
        _ = await engine.pollOnce()

        let snap = await MainActor.run { store.snapshot(for: "com.example.live") }
        let agg = await MainActor.run { store.aggregateSummary() }
        #expect(snap?.pid == getpid())
        #expect((snap?.tier0?.physFootprintBytes ?? 0) > 0)
        #expect(snap?.network?.counters.rxBytesTotal == 4096)
        #expect(snap?.network?.counters.txBytesTotal == 1024)
        #expect(snap?.network?.counters.activeConnections == 1)
        #expect(snap?.lastLaunchDurationMs == 312.5)
        #expect(snap?.usedFastPathLaunch == true)
        #expect(agg.runningCount == 1)
    }

    @Test("Tier 1 Seqlock decodes wrapped net_flows ring at offset 2144 in flowSeq order")
    func testShmNetFlowRingWrapAndDecode() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TelemetryNetFlowTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let shmURL = tmpDir.appendingPathComponent("com.example.netflow.shm")
        var bytes = [UInt8](repeating: 0, count: PTTelemetryShmReader.shmSize)

        writeLE(&bytes, offset: 0, value: PTTelemetryShmReader.expectedMagic)
        writeLE(&bytes, offset: 4, value: PTTelemetryShmReader.expectedVersion)
        writeLE(&bytes, offset: 8, value: Int32(7777))
        writeLE(&bytes, offset: 12, value: Tier1ShmSnapshot.Flags([.shmActive]).rawValue)
        writeLE(&bytes, offset: 16, value: UInt64(4))
        writeLE(&bytes, offset: 24, value: UInt64(20_000_000_000))

        // Wrap around 48-slot ring: head = 1, count = 3 -> slots 46 (oldest), 47, 0 (newest)
        writeLE(&bytes, offset: 2112, value: UInt32(1))
        writeLE(&bytes, offset: 2116, value: UInt32(3))
        writeLE(&bytes, offset: 2120, value: UInt64(100))
        writeLE(&bytes, offset: 2128, value: UInt64(5))

        func writeFlow(slot: Int, record: TelemetryNetFlowRecord) {
            let base = 2144 + slot * 248
            writeLE(&bytes, offset: base, value: record.flowSeq)
            writeLE(&bytes, offset: base + 8, value: record.timestampMs)
            writeLE(&bytes, offset: base + 16, value: record.port)
            bytes[base + 18] = record.proto
            bytes[base + 19] = record.disposition
            bytes[base + 20] = record.methodID
            bytes[base + 21] = record.sourceLayer
            writeCString(&bytes, offset: base + 24, maxLen: 96, string: record.host)
            writeCString(&bytes, offset: base + 120, maxLen: 96, string: record.path)
            writeCString(&bytes, offset: base + 216, maxLen: 32, string: record.matchedRule)
        }

        writeFlow(
            slot: 46,
            record: TelemetryNetFlowRecord(
                flowSeq: 98,
                timestampMs: 1_700_000_001_000,
                port: 443,
                proto: 2,
                disposition: 0,
                methodID: 1,
                sourceLayer: 1,
                host: "api.example.test",
                path: "/v1/ping",
                matchedRule: ""
            )
        )
        writeFlow(
            slot: 47,
            record: TelemetryNetFlowRecord(
                flowSeq: 99,
                timestampMs: 1_700_000_002_000,
                port: 443,
                proto: 7,
                disposition: 1,
                methodID: 8,
                sourceLayer: 2,
                host: "ads.example.test",
                path: "",
                matchedRule: "||ads.example.test^"
            )
        )
        writeFlow(
            slot: 0,
            record: TelemetryNetFlowRecord(
                flowSeq: 100,
                timestampMs: 1_700_000_003_000,
                port: 5222,
                proto: 5,
                disposition: 0,
                methodID: 0,
                sourceLayer: 3,
                host: "chat.example.test",
                path: "",
                matchedRule: ""
            )
        )

        try Data(bytes).write(to: shmURL)

        let snap = try #require(PTTelemetryShmReader.read(
            atPath: shmURL.path,
            expectedPID: 7777,
            continuousNowNs: 20_500_000_000
        ))
        #expect(snap.droppedNetFlows == 5)
        #expect(snap.recentNetFlows.map(\.flowSeq) == [98, 99, 100])
        #expect(snap.recentNetFlows[0].host == "api.example.test")
        #expect(snap.recentNetFlows[0].path == "/v1/ping")
        #expect(snap.recentNetFlows[1].matchedRule == "||ads.example.test^")
        #expect(snap.recentNetFlows[2].port == 5222)
        #expect(snap.recentNetFlows[2].sourceLayer == 3)
    }

    @Test("TelemetryEngineActor ingests SHM net flows into TrafficCaptureStore with cursor dedup and MITM filtering")
    func testEnginePollOnceIngestsNetFlows() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TelemetryIngestTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let shmURL = tmpDir.appendingPathComponent("com.example.ingest.shm")
        var bytes = [UInt8](repeating: 0, count: PTTelemetryShmReader.shmSize)
        writeLE(&bytes, offset: 0, value: PTTelemetryShmReader.expectedMagic)
        writeLE(&bytes, offset: 4, value: PTTelemetryShmReader.expectedVersion)
        writeLE(&bytes, offset: 8, value: getpid())
        writeLE(&bytes, offset: 12, value: Tier1ShmSnapshot.Flags([.shmActive]).rawValue)
        writeLE(&bytes, offset: 16, value: UInt64(2))
        writeLE(&bytes, offset: 24, value: UInt64(10_000_000_000))
        writeLE(&bytes, offset: 2112, value: UInt32(2))
        writeLE(&bytes, offset: 2116, value: UInt32(2))

        // Slot 0: URLSession HTTPS GET
        writeLE(&bytes, offset: 2144, value: UInt64(1))
        writeLE(&bytes, offset: 2144 + 8, value: UInt64(1_700_000_000_000))
        writeLE(&bytes, offset: 2144 + 16, value: UInt16(443))
        bytes[2144 + 18] = 2
        bytes[2144 + 19] = 0
        bytes[2144 + 20] = 1
        bytes[2144 + 21] = 1
        writeCString(&bytes, offset: 2144 + 24, maxLen: 96, string: "direct.example.test")
        writeCString(&bytes, offset: 2144 + 120, maxLen: 96, string: "/api/status")

        // Slot 1: Socket TCP CONNECT
        let slot1 = 2144 + 248
        writeLE(&bytes, offset: slot1, value: UInt64(2))
        writeLE(&bytes, offset: slot1 + 8, value: UInt64(1_700_000_001_000))
        writeLE(&bytes, offset: slot1 + 16, value: UInt16(8080))
        bytes[slot1 + 18] = 5
        bytes[slot1 + 19] = 0
        bytes[slot1 + 20] = 0
        bytes[slot1 + 21] = 3
        writeCString(&bytes, offset: slot1 + 24, maxLen: 96, string: "raw.example.test")
        try Data(bytes).write(to: shmURL)

        let telemetryStore = await MainActor.run { TelemetryStore() }
        let captureStore = TrafficCaptureStore(bundleID: "com.example.ingest")
        let engine = TelemetryEngineActor(store: telemetryStore)
        await engine.updateTrackedProcesses([
            TelemetryEngineActor.TrackedProcess(
                bundleID: "com.example.ingest",
                pid: getpid(),
                shmPathOverride: shmURL.path,
                captureStore: captureStore,
                isMITMActive: false
            )
        ])

        _ = await engine.pollOnce()
        #expect(captureStore.entries().count == 2)
        #expect(captureStore.entries()[0].isMetadataOnly == true)
        #expect(captureStore.entries()[0].disposition == .direct)
        #expect(captureStore.entries()[0].transportLayer == "URLSession")
        #expect(captureStore.entries()[0].urlString == "https://direct.example.test/api/status")
        #expect(captureStore.entries()[1].transportLayer == "Socket")
        #expect(captureStore.entries()[1].urlString == "tcp://raw.example.test:8080")

        // Second poll with unchanged flowSeq must not duplicate
        _ = await engine.pollOnce()
        #expect(captureStore.entries().count == 2)

        // When MITM is active, direct URLSession flowSeq 3 is skipped while Socket UDP flowSeq 4 is kept
        await engine.updateTrackedProcesses([
            TelemetryEngineActor.TrackedProcess(
                bundleID: "com.example.ingest",
                pid: getpid(),
                shmPathOverride: shmURL.path,
                captureStore: captureStore,
                isMITMActive: true
            )
        ])
        writeLE(&bytes, offset: 16, value: UInt64(4))
        writeLE(&bytes, offset: 2112, value: UInt32(4))
        writeLE(&bytes, offset: 2116, value: UInt32(4))
        let slot2 = 2144 + 2 * 248
        writeLE(&bytes, offset: slot2, value: UInt64(3))
        writeLE(&bytes, offset: slot2 + 16, value: UInt16(443))
        bytes[slot2 + 18] = 2
        bytes[slot2 + 19] = 0
        bytes[slot2 + 20] = 1
        bytes[slot2 + 21] = 1
        writeCString(&bytes, offset: slot2 + 24, maxLen: 96, string: "mitm-covered.example.test")

        let slot3 = 2144 + 3 * 248
        writeLE(&bytes, offset: slot3, value: UInt64(4))
        writeLE(&bytes, offset: slot3 + 16, value: UInt16(9000))
        bytes[slot3 + 18] = 6
        bytes[slot3 + 19] = 0
        bytes[slot3 + 20] = 8
        bytes[slot3 + 21] = 3
        writeCString(&bytes, offset: slot3 + 24, maxLen: 96, string: "game-udp.example.test")
        try Data(bytes).write(to: shmURL)

        _ = await engine.pollOnce()
        #expect(captureStore.entries().count == 3)
        #expect(captureStore.entries().last?.urlString == "udp://game-udp.example.test:9000")
    }

    @Test
    func shmReaderDecodesWrappedEventRingAndEmptyStates() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PTShmWrapTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let shmURL = tmpDir.appendingPathComponent("com.example.wrap.shm")
        var bytes = [UInt8](repeating: 0, count: PTTelemetryShmReader.shmSize)
        writeLE(&bytes, offset: 0, value: PTTelemetryShmReader.expectedMagic)
        writeLE(&bytes, offset: 4, value: PTTelemetryShmReader.expectedVersion)
        writeLE(&bytes, offset: 8, value: getpid())
        writeLE(&bytes, offset: 12, value: Tier1ShmSnapshot.Flags([.shmActive]).rawValue)
        writeLE(&bytes, offset: 16, value: UInt64(2))
        writeLE(&bytes, offset: 24, value: UInt64(10_000_000_000))

        // Wrap-around case: tail = 28, head = 3 -> 7 events at slots 28, 29, 30, 31, 0, 1, 2
        writeLE(&bytes, offset: 1024, value: UInt32(3))
        writeLE(&bytes, offset: 1028, value: UInt32(28))
        let expectedSlots = [28, 29, 30, 31, 0, 1, 2]
        for (idx, slot) in expectedSlots.enumerated() {
            let evOffset = 1088 + slot * 32
            writeLE(&bytes, offset: evOffset, value: UInt64(1000 + idx))
            writeLE(&bytes, offset: evOffset + 8, value: UInt32(1))
            writeLE(&bytes, offset: evOffset + 12, value: UInt32(slot))
            writeLE(&bytes, offset: evOffset + 16, value: UInt32(50 + idx))
            writeLE(&bytes, offset: evOffset + 24, value: UInt64(slot + 100))
        }
        try Data(bytes).write(to: shmURL)

        let wrapped = PTTelemetryShmReader.decode(bytes, continuousNowNs: 10_000_000_000)
        #expect(wrapped != nil)
        #expect(wrapped?.recentEvents.count == 7)
        #expect(wrapped?.recentEvents.map(\.probeOrID) == expectedSlots.map(UInt32.init))
        #expect(wrapped?.recentEvents.map(\.timestampNs) == (0..<7).map { UInt64(1000 + $0) })

        // Empty ring: head == tail -> 0 events
        writeLE(&bytes, offset: 1024, value: UInt32(5))
        writeLE(&bytes, offset: 1028, value: UInt32(5))

        let empty = PTTelemetryShmReader.decode(bytes, continuousNowNs: 10_000_000_000)
        #expect(empty != nil)
        #expect(empty?.recentEvents.isEmpty == true)
    }

    @Test
    func ioAcceleratorGPUSamplerRepeatedSamplingDoesNotLeakOrCrash() {
        for _ in 0..<8 {
            let sample = IOAcceleratorGPUSampler.sample()
            #expect(!sample.acceleratorName.isEmpty)
        }
    }

    @Test
    func shmReaderHandlesTruncationAndSanitizesDotTraversal() throws {
        #expect(PTTelemetryShmReader.sanitizeBundleIDForFilename(".") != ".")
        #expect(PTTelemetryShmReader.sanitizeBundleIDForFilename("..") != "..")
        #expect(!PTTelemetryShmReader.sanitizeBundleIDForFilename("..").contains(".."))
        #expect(!PTTelemetryShmReader.sanitizeBundleIDForFilename(".hidden").hasPrefix("."))

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PTShmTruncate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let shmURL = tmpDir.appendingPathComponent("com.example.trunc.shm")
        var bytes = [UInt8](repeating: 0, count: PTTelemetryShmReader.shmSize)
        writeLE(&bytes, offset: 0, value: PTTelemetryShmReader.expectedMagic)
        writeLE(&bytes, offset: 4, value: PTTelemetryShmReader.expectedVersion)
        writeLE(&bytes, offset: 8, value: getpid())
        writeLE(&bytes, offset: 16, value: UInt64(2))
        try Data(bytes).write(to: shmURL)

        // Truncated shm file must safely return nil via pread without SIGBUS
        try Data(bytes.prefix(512)).write(to: shmURL)
        #expect(PTTelemetryShmReader.read(atPath: shmURL.path) == nil)
    }

    @Test
    func appStorageAnalyzerInvalidatePreventsStaleCacheWrite() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("StorageAnalyzerRace-\(UUID().uuidString)", isDirectory: true)
        let dataDir = tmpDir.appendingPathComponent("Data/Documents", isDirectory: true)
        try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        for idx in 0..<400 {
            try Data(repeating: 0xAA, count: 64).write(to: dataDir.appendingPathComponent("f\(idx).bin"))
        }
        let analyzer = AppStorageAnalyzer(ttlSeconds: 300)
        let targets = AppStorageAnalyzer.Targets(containerURL: tmpDir)

        let firstTask = Task {
            await analyzer.analyze(bundleID: "com.example.race", targets: targets)
        }
        // Yield so firstTask enters analyze() and suspends on the detached scan before invalidating
        await Task.yield()
        try await Task.sleep(for: .milliseconds(1))
        await analyzer.invalidate(bundleID: "com.example.race")
        _ = await firstTask.value

        #expect(await analyzer.cachedBreakdown(for: "com.example.race") == nil)
    }

    @Test
    func ipsCrashScannerFiltersHeaderBundleIDBeforeParsingLargeBody() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("IPSScanFilter-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        // Report with matching bundleID in header and another with non-matching bundleID
        let headerOther = "{\"bundleID\":\"com.other.app\",\"timestamp\":\"2026-12-01 10:00:00 +0000\"}\n"
        let invalidBody = "{not-json"
        try Data((headerOther + invalidBody).utf8)
            .write(to: tmpDir.appendingPathComponent("other.ips"))

        let headerTarget = "{\"bundleID\":\"com.target.app\",\"timestamp\":\"2026-12-01 11:00:00 +0000\"}\n"
        let bodyTarget = "{\"procName\":\"Target\",\"exception\":{\"type\":\"EXC_CRASH\"},"
            + "\"faultingThread\":0,\"threads\":[{\"frames\":[]}],"
            + "\"usedImages\":[{\"name\":\"Target\",\"path\":\"/Applications/Target.app/Target\"}]}"
        try Data((headerTarget + bodyTarget).utf8)
            .write(to: tmpDir.appendingPathComponent("target.ips"))

        let results = IPSCrashReportParser.scanRecentReports(for: "com.target.app", in: tmpDir, limit: 10)
        #expect(results.count == 1)
        #expect(results.first?.bundleID == "com.target.app")
    }

    private func writeLE<T>(_ bytes: inout [UInt8], offset: Int, value: T) {
        var copy = value
        withUnsafeBytes(of: &copy) { raw in
            for idx in 0..<raw.count {
                bytes[offset + idx] = raw[idx]
            }
        }
    }

    private func writeCString(_ bytes: inout [UInt8], offset: Int, maxLen: Int, string: String) {
        let utf8 = Array(string.utf8)
        let copyCount = min(maxLen - 1, utf8.count)
        for idx in 0..<copyCount {
            bytes[offset + idx] = utf8[idx]
        }
        bytes[offset + copyCount] = 0
    }

    @Test
    func wave1AppStorageAnalyzerGetattrlistbulkBucketsAndSymlinkExclusion() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(
            "StorageBulkTest-\(UUID().uuidString)",
            isDirectory: true
        )
        defer { try? fm.removeItem(at: root) }

        let appDir = root.appendingPathComponent("Demo.app", isDirectory: true)
        let containerDir = root.appendingPathComponent("Container", isDirectory: true)
        let docsDir = containerDir.appendingPathComponent("Data/Documents", isDirectory: true)
        let cachesDir = containerDir.appendingPathComponent("Data/Library/Caches", isDirectory: true)
        let tmpSub = containerDir.appendingPathComponent("tmp", isDirectory: true)
        let metalDir = containerDir.appendingPathComponent("Library/Caches/com.apple.metal", isDirectory: true)
        let shaderSub = docsDir.appendingPathComponent("shader_cache", isDirectory: true)

        for d in [appDir, docsDir, cachesDir, tmpSub, metalDir, shaderSub] {
            try fm.createDirectory(at: d, withIntermediateDirectories: true)
        }

        let appFile = appDir.appendingPathComponent("Demo")
        let docFile = docsDir.appendingPathComponent("save.dat")
        let cacheFile = cachesDir.appendingPathComponent("net.bin")
        let tmpFile = tmpSub.appendingPathComponent("temp.bin")
        let metalFile = metalDir.appendingPathComponent("pipeline.bin")
        let shaderFile = shaderSub.appendingPathComponent("shader_main.bin")
        let metallibFile = docsDir.appendingPathComponent("default.metallib")

        for f in [appFile, docFile, cacheFile, tmpFile, metalFile, shaderFile, metallibFile] {
            try Data(repeating: 0x11, count: 4096).write(to: f)
        }
        try fm.createSymbolicLink(at: docsDir.appendingPathComponent("link_to_app"), withDestinationURL: appFile)

        let analyzer = AppStorageAnalyzer(ttlSeconds: 300)
        let breakdown = await analyzer.analyze(
            bundleID: "com.example.bulk",
            targets: AppStorageAnalyzer.Targets(appBundleURL: appDir, containerURL: containerDir)
        )

        #expect(breakdown.appBundleBytes > 0)
        #expect(breakdown.guestDataBytes > 0)
        #expect(breakdown.metalShaderCacheBytes >= 3 * breakdown.guestDataBytes)
        #expect(breakdown.guestCachesBytes >= breakdown.metalShaderCacheBytes)
    }

    @Test("IPSCrashReportParser caches unchanged files by stat identity and invalidates on write")
    func testIPSCrashReportParserCacheAndDataSplit() throws {
        IPSCrashReportParser.clearCache()
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("IPSCache-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpDir) }

        let ipsURL = tmpDir.appendingPathComponent("CrashSample.ips")
        let makeReport: (String) -> String = { signalName in
            let header = "{\"bundleID\":\"com.example.cache\",\"timestamp\":\"2026-12-09 10:00:00 +0800\"}"
            let body = """
            {"procName":"CrashSample","exception":{"type":"EXC_CRASH","signal":"\(signalName)"},\
            "faultingThread":0,"threads":[{"frames":[{"imageIndex":0,"imageOffset":16}]}],\
            "usedImages":[{"name":"CrashSample","path":"/Applications/CrashSample.app/CrashSample"}]}
            """
            return header + "\n" + body
        }

        try Data(makeReport("SIGABRT").utf8).write(to: ipsURL)
        let first = IPSCrashReportParser.scanRecentReports(for: "com.example.cache", in: tmpDir)
        let second = IPSCrashReportParser.scanRecentReports(for: "com.example.cache", in: tmpDir)
        #expect(first.count == 1)
        #expect(second.count == 1)
        #expect(first.first?.signal == "SIGABRT")
        #expect(second.first?.signal == "SIGABRT")

        // Updating the file content changes size/mtime, forcing cache invalidation.
        try Data(makeReport("SIGKILL_EXTRA").utf8).write(to: ipsURL)
        let third = IPSCrashReportParser.scanRecentReports(for: "com.example.cache", in: tmpDir)
        #expect(third.count == 1)
        #expect(third.first?.signal == "SIGKILL_EXTRA")
    }

    @Test("TelemetryStore ignores sampledAt-only churn on snapshots, GPU metrics, and BundleChannel")
    @MainActor
    func testTelemetryStoreSemanticEquality() {
        let store = TelemetryStore()
        let channel = store.channel(for: "com.example.sem")
        let t1 = Date(timeIntervalSince1970: 1000)
        let t2 = Date(timeIntervalSince1970: 2000)

        let tier0A = ProcessTier0Metrics(pid: 123, sampledAt: t1, cpuPercent: 12.5, physFootprintBytes: 4096)
        let tier0B = ProcessTier0Metrics(pid: 123, sampledAt: t2, cpuPercent: 12.5, physFootprintBytes: 4096)
        let snapA = AppTelemetrySnapshot(bundleID: "com.example.sem", pid: 123, sampledAt: t1, tier0: tier0A)
        let snapB = AppTelemetrySnapshot(bundleID: "com.example.sem", pid: 123, sampledAt: t2, tier0: tier0B)
        let gpuA = HostGPUMetrics(sampledAt: t1, deviceUtilizationPercent: 35)
        let gpuB = HostGPUMetrics(sampledAt: t2, deviceUtilizationPercent: 35)

        store.applyUpdate(snapshots: ["com.example.sem": snapA], histories: [:], hostGPU: gpuA, alerts: [])
        #expect(channel.snapshot?.sampledAt == t1)
        #expect(store.hostGPU.sampledAt == t1)

        // Semantically identical metrics with newer sampledAt should not replace existing state.
        store.applyUpdate(snapshots: ["com.example.sem": snapB], histories: [:], hostGPU: gpuB, alerts: [])
        #expect(channel.snapshot?.sampledAt == t1)
        #expect(store.snapshots["com.example.sem"]?.sampledAt == t1)
        #expect(store.hostGPU.sampledAt == t1)

        // Real metric change updates state cleanly.
        let gpuChanged = HostGPUMetrics(sampledAt: t2, deviceUtilizationPercent: 60)
        let snapChanged = AppTelemetrySnapshot(
            bundleID: "com.example.sem",
            pid: 123,
            sampledAt: t2,
            tier0: ProcessTier0Metrics(pid: 123, sampledAt: t2, cpuPercent: 45.0, physFootprintBytes: 8192)
        )
        store.applyUpdate(snapshots: ["com.example.sem": snapChanged], histories: [:], hostGPU: gpuChanged, alerts: [])
        #expect(channel.snapshot?.sampledAt == t2)
        #expect(store.hostGPU.deviceUtilizationPercent == 60)
    }

    @Test
    func shieldProbeCatalogSaturatesAtUInt64MaxWithoutOverflow() {
        var probes = [UInt64](repeating: 0, count: 64)
        let firstNonGauge = ShieldProbeCatalog.probes.first { $0.id != 18 && !$0.isSecurityProbe }
        let secProbes = ShieldProbeCatalog.probes.filter { $0.isSecurityProbe && $0.id < 64 }
        if secProbes.count >= 2 {
            probes[secProbes[0].id] = UInt64.max
            probes[secProbes[1].id] = 42
        } else if let idx = firstNonGauge?.id {
            probes[idx] = UInt64.max
        }
        let summary = ShieldProbeCatalog.summarizeDomains(
            probes: probes,
            previousProbes: nil,
            elapsedSeconds: 1.0
        )
        #expect(summary.totalHits == UInt64.max)
    }
}
