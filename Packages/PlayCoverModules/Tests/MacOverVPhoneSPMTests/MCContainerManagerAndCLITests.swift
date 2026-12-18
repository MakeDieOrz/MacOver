//
//  MCContainerManagerAndCLITests.swift
//  MacOverVPhoneSPMTests
//

import Foundation
@testable import MacOverVPhone
import Synchronization
import Testing

@Suite
struct MCContainerManagerAndCLITests {
    @Test
    func containerLifecycleSecurityTokenHandlingAndCLIRunner() async throws {
        let workspace = try MCTempWorkspace()
        let store = MCContainerStore(runtimeRootURL: workspace.runtimeRootURL)
        let driver = FakeContainerBackendDriver(vphoneRootURL: workspace.vphoneRootURL)
        let preflight = MCHostPreflightService(
            toolchain: workspace.makeToolchain(),
            executor: FakeVPhoneCLIExecutor(),
            probe: MCHostSystemProbe(
                readCSRConfig: {
                    MCHostPreflightService.csrAllowResearchGuestsMask
                        | MCHostPreflightService.csrAllowTaskForPIDMask
                },
                readCSRUtilOutput: { "" },
                readBootArgs: { "" },
                isArm64Host: { true },
                isNestedVM: { false }
            )
        )
        let portSeq = Mutex<UInt16>(19_100)
        let manager = MCContainerManager(
            toolchain: workspace.makeToolchain(),
            store: store,
            driver: driver,
            preflightService: preflight,
            allocatePort: {
                portSeq.withLock { current in
                    current += 1
                    return current
                }
            },
            generateToken: { String(repeating: "f", count: 64) }
        )

        func runCLI(_ args: [String]) async -> (code: Int32, stdout: String, stderr: String) {
            let outBox = Mutex("")
            let errBox = Mutex("")
            let streams = MCCLIStreams(
                writeStdout: { chunk in outBox.withLock { $0 += chunk } },
                writeStderr: { chunk in errBox.withLock { $0 += chunk } }
            )
            let code = await MacOverCLIRunner.run(arguments: args, manager: manager, streams: streams)
            return (code, outBox.withLock { $0 }, errBox.withLock { $0 })
        }

        let preflightCLI = await runCLI(["--format", "json", "host", "preflight"])
        #expect(preflightCLI.code == 0)
        #expect(preflightCLI.stdout.contains("\"isReady\" : true"))

        let pullRes = await runCLI(["image", "pull", "ios:26.2-jb"])
        #expect(pullRes.code == 0)

        let runRes = await runCLI(["run", "--name", "qa-box", "--cpu", "4", "--memory", "4096", "ios:26.2-jb"])
        #expect(runRes.code == 0)
        #expect(runRes.stdout.contains("qa-box"))

        // Token must never be persisted inside containers.json
        let containersURL = store.storeDirectoryURL.appendingPathComponent("containers.json")
        let containersJSON = try String(contentsOf: containersURL, encoding: .utf8)
        #expect(!containersJSON.contains(String(repeating: "f", count: 64)))

        // Live runtime token exists in 0600 ephemeral token file while running
        let ctr = try manager.inspectContainer(reference: "qa-box")
        #expect(store.readRuntimeToken(forContainerID: ctr.id) == String(repeating: "f", count: 64))

        // Running container cannot be committed
        let badCommit = await runCLI(["commit", "qa-box", "qa-snap:v1"])
        #expect(badCommit.code == 1)

        // Exec routes /bin/echo to vphone.sock shell, ps to processes.spawn, and uicache to apps.refresh
        let execRes = await runCLI(["exec", "qa-box", "--", "/bin/echo", "hi"])
        #expect(execRes.code == 0)
        #expect(execRes.stdout.contains("/bin/echo hi"))
        #expect(driver.fakeSocket.snapshot().shellCommands.contains("/bin/echo hi"))
        #expect(driver.fakeSocket.snapshot().shellPrograms.contains("sh"))

        let psExec = await runCLI(["exec", "qa-box", "--", "ps", "aux"])
        #expect(psExec.code == 0)
        #expect(driver.daemon.snapshot().spawnedCommands.contains {
            $0.executable == "ps" && $0.arguments == ["aux"]
        })

        // Snapshots while running are rejected safely so guests do not panic
        #expect(await runCLI(["checkpoint", "create", "qa-box", "clean"]).code == 1)

        #expect(await runCLI(["pause", "qa-box"]).code == 0)
        #expect(try manager.inspectContainer(reference: "qa-box").state == .paused)

        #expect(await runCLI(["unpause", "qa-box"]).code == 0)
        #expect(try manager.inspectContainer(reference: "qa-box").state == .running)

        // Reconcile marks unreachable running containers as stopped and removes runtime tokens
        driver.fakeSocket.mutate { $0.pingResult = false }
        driver.daemon.mutate { $0.healthy = false }
        let reconciled = try await manager.reconcileContainers()
        #expect(reconciled.first { $0.name == "qa-box" }?.state == .stopped)
        #expect(store.readRuntimeToken(forContainerID: ctr.id) == nil)
        driver.fakeSocket.mutate { $0.pingResult = true }
        driver.daemon.mutate { $0.healthy = true }

        #expect(await runCLI(["checkpoint", "create", "qa-box", "clean"]).code == 0)
        let cpList = await runCLI(["checkpoint", "ls", "qa-box"])
        #expect(cpList.code == 0)
        #expect(cpList.stdout.contains("clean"))
        #expect(await runCLI(["checkpoint", "restore", "qa-box", "clean"]).code == 0)

        let goodCommit = await runCLI(["commit", "qa-box", "qa-snap:v1"])
        #expect(goodCommit.code == 0)
        #expect(goodCommit.stdout.contains("qa-snap:v1"))

        // Start back up so we also verify stop path
        #expect(await runCLI(["start", "qa-box"]).code == 0)
        #expect(await runCLI(["stop", "qa-box"]).code == 0)
        #expect(try manager.inspectContainer(reference: "qa-box").state == .stopped)

        // Auto-remove (--rm) container is deleted when stopped
        #expect(await runCLI(["run", "--rm", "--name", "ephemeral", "ios:26.2-jb"]).code == 0)
        #expect(await runCLI(["stop", "ephemeral"]).code == 0)
        #expect(throws: MCRuntimeError.containerNotFound("ephemeral")) {
            _ = try manager.inspectContainer(reference: "ephemeral")
        }

        // --isolated-keys passes noTemplate=true to backend
        #expect(await runCLI(["create", "--isolated-keys", "--name", "sec-box", "ios:26.2-jb"]).code == 0)
        #expect(driver.snapshot().preparedVMs.contains { $0.noTemplate && $0.vmName.hasPrefix("ctr-") })

        // CLI returns exit code 2 on usage errors
        let badArgs = await runCLI(["nonexistent-command"])
        #expect(badArgs.code == 2)
    }

    @Test
    func vphoneBackendDriverEmitsAlignedCLIFlagsAndMachinesLibraryRoot() async throws {
        let workspace = try MCTempWorkspace()
        let executor = FakeVPhoneCLIExecutor()
        executor.handler = { invocation in
            if invocation.arguments.prefix(3) == ["vm", "snapshot", "list"] {
                return MCCommandOutput(exitCode: 0, stdout: "[{\"name\":\"s1\",\"note\":\"clean\"}]", stderr: "")
            }
            if invocation.arguments.prefix(2) == ["vm", "list"] {
                return MCCommandOutput(exitCode: 0, stdout: "[{\"name\":\"vm1\",\"running\":true}]", stderr: "")
            }
            return MCCommandOutput(exitCode: 0, stdout: "ok", stderr: "")
        }
        let driver = MCVPhoneBackendDriver(
            toolchain: workspace.makeToolchain(),
            executor: executor,
            autoDetectLaunchpad: false
        )

        try await driver.prepareBaseVM(MCPrepareBaseVMRequest(
            vmName: "img-ver",
            spec: "ios:26.6-jb",
            deviceModel: "iPhone17,3",
            cpu: 4,
            memoryMB: 4096,
            diskGB: 64
        ))
        try await driver.prepareBaseVM(MCPrepareBaseVMRequest(
            vmName: "img-tpl",
            spec: "template:iPhone17,3-26",
            cpu: 4,
            memoryMB: 4096,
            diskGB: 64
        ))
        try await driver.launchVM(MCVMLaunchRequest(
            vmName: "vm1",
            mode: .headless,
            cpu: 4,
            memoryMB: 4096,
            apiPort: 19_001,
            apiToken: "tok"
        ))
        try await driver.stopVM(vmName: "vm1")
        try await driver.deleteVM(vmName: "vm1")
        try await driver.importVM(archiveURL: URL(fileURLWithPath: "/tmp/in.tzst"), targetVMName: "vm2")
        let snaps = try await driver.snapshotList(vmName: "vm2")
        try await driver.snapshotRevert(vmName: "vm2", snapshotName: "s1")
        try await driver.snapshotDelete(vmName: "vm2", snapshotName: "s1")
        let vms = try await driver.listVMs()

        let expectedMachines = workspace.vphoneRootURL.appendingPathComponent("machines").path
        #expect(executor.invocations.allSatisfy { $0.environment["VPHONE_LIBRARY_ROOT"] == expectedMachines })
        #expect(executor.invocations.contains {
            $0.arguments.contains("--iphone-version")
            && $0.arguments.contains("26.6")
            && !$0.arguments.contains("--template")
        })
        #expect(executor.invocations.contains {
            $0.arguments.contains("--template") && $0.arguments.contains("iPhone17,3-26")
        })
        #expect(executor.invocations.contains {
            $0.arguments.prefix(3) == ["vm", "launch", "vm1"]
            && $0.arguments.contains("--timeout")
            && $0.arguments.contains("300")
            && $0.arguments.contains("--headless")
        })
        #expect(executor.invocations.contains { $0.arguments == ["vm", "stop", "vm1", "--timeout", "20"] })
        #expect(executor.invocations.contains { $0.arguments == ["vm", "delete", "vm1", "--force"] })
        #expect(executor.invocations.contains {
            $0.arguments == ["vm", "import", "/tmp/in.tzst", "--name", "vm2"]
        })
        #expect(executor.invocations.contains {
            $0.arguments == ["vm", "snapshot", "list", "vm2", "--json"]
        })
        #expect(executor.invocations.contains {
            $0.arguments == ["vm", "snapshot", "revert", "vm2", "s1", "--force"]
        })
        #expect(executor.invocations.contains {
            $0.arguments == ["vm", "snapshot", "delete", "vm2", "s1", "--force"]
        })
        #expect(snaps.first?.name == "s1")
        #expect(vms.first?.name == "vm1")
        #expect(vms.first?.running == true)
    }

    @Test
    func vphoneBackendDriverRoutesDefaultBaseImageThroughLaunchpadCLIAndStopsVM() async throws {
        let workspace = try MCTempWorkspace()
        let executor = FakeVPhoneCLIExecutor()
        let launchpadURL = workspace.rootURL.appendingPathComponent("vphone-launchpad-cli")
        try Data("#!/bin/sh\necho ok\n".utf8).write(to: launchpadURL)
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: 0o755)],
            ofItemAtPath: launchpadURL.path
        )

        let driver = MCVPhoneBackendDriver(
            toolchain: workspace.makeToolchain(),
            executor: executor,
            launchpadCLIURL: launchpadURL
        )
        try await driver.prepareBaseVM(MCPrepareBaseVMRequest(
            vmName: "img-default",
            spec: "default",
            deviceModel: "iPhone17,3",
            cpu: 6,
            memoryMB: 6144,
            diskGB: 64
        ))

        let machinesPath = workspace.vphoneRootURL.appendingPathComponent("machines").path
        #expect(executor.invocations.count == 2)
        #expect(executor.invocations[0].executablePath == launchpadURL.path)
        #expect(executor.invocations[0].arguments == [
            "vm", "create", "img-default",
            "--root", machinesPath,
            "--cpu", "6",
            "--memory", "6144",
            "--disk-size", "64",
            "--device", "iPhone17,3"
        ])
        #expect(executor.invocations[1].executablePath == launchpadURL.path)
        #expect(executor.invocations[1].arguments == [
            "vm", "stop", "img-default", "--root", machinesPath
        ])
    }

    @Test
    func vphoneBackendDriverRecoversAMFIAllowlistViaLaunchpadAndRetriesLaunch() async throws {
        let workspace = try MCTempWorkspace()
        let executor = FakeVPhoneCLIExecutor()
        let launchpadURL = workspace.rootURL.appendingPathComponent("vphone-launchpad-cli")
        try Data("#!/bin/sh\necho ok\n".utf8).write(to: launchpadURL)
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: 0o755)],
            ofItemAtPath: launchpadURL.path
        )

        let seenFailure = Mutex(false)
        executor.handler = { invocation in
            if invocation.arguments.prefix(2) == ["vm", "launch"] {
                let isFirst = seenFailure.withLock { flag -> Bool in
                    if flag { return false }
                    flag = true
                    return true
                }
                if isFirst {
                    return MCCommandOutput(
                        exitCode: 1,
                        stdout: "",
                        stderr: "error: AMFI blocked vphone-vm, so the VM could not start."
                    )
                }
            }
            return MCCommandOutput(exitCode: 0, stdout: "ok", stderr: "")
        }

        let driver = MCVPhoneBackendDriver(
            toolchain: workspace.makeToolchain(),
            executor: executor,
            launchpadCLIURL: launchpadURL
        )
        try await driver.launchVM(MCVMLaunchRequest(
            vmName: "ctr-retry",
            mode: .headless,
            cpu: 4,
            memoryMB: 4096,
            apiPort: 19_050,
            apiToken: "tok"
        ))

        let calls = executor.invocations
        #expect(calls.contains { $0.arguments == ["bundle", "verify", "2.19.0"] })
        #expect(calls.filter { $0.arguments.prefix(3) == ["vm", "launch", "ctr-retry"] }.count == 2)
    }

    @Test
    func ipaInspectorStoreSyncAndLibraryContainerInstallLaunchUninstall() async throws {
        let workspace = try MCTempWorkspace(name: "ContainerLibraryTests")
        let ipaStage = workspace.rootURL.appendingPathComponent("Payload/DemoApp.app", isDirectory: true)
        try FileManager.default.createDirectory(at: ipaStage, withIntermediateDirectories: true)
        let infoPlist: [String: Any] = [
            "CFBundleIdentifier": "com.example.containerapp",
            "CFBundleDisplayName": "Container Demo",
            "CFBundleShortVersionString": "2.4.1",
            "CFBundleIcons": [
                "CFBundlePrimaryIcon": [
                    "CFBundleIconFiles": ["AppIcon60x60"]
                ]
            ]
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: infoPlist, format: .xml, options: 0)
        try plistData.write(to: ipaStage.appendingPathComponent("Info.plist"))
        let pngHeader = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x01])
        try pngHeader.write(to: ipaStage.appendingPathComponent("AppIcon60x60@2x.png"))

        let ipaURL = workspace.rootURL.appendingPathComponent("DemoApp.ipa")
        let zipProc = Process()
        zipProc.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zipProc.currentDirectoryURL = workspace.rootURL
        zipProc.arguments = ["-rq", ipaURL.path, "Payload"]
        try zipProc.run()
        zipProc.waitUntilExit()
        #expect(zipProc.terminationStatus == 0)

        let inspected = MCIPAInspector.inspect(ipaURL: ipaURL)
        #expect(inspected?.bundleIdentifier == "com.example.containerapp")
        #expect(inspected?.displayName == "Container Demo")
        #expect(inspected?.version == "2.4.1")
        #expect(inspected?.iconPNGData == pngHeader)

        let store = MCContainerStore(runtimeRootURL: workspace.runtimeRootURL)
        let driver = FakeContainerBackendDriver(vphoneRootURL: workspace.vphoneRootURL)
        let nextPort = Mutex<UInt16>(19_500)
        let manager = MCContainerManager(
            toolchain: workspace.makeToolchain(),
            store: store,
            driver: driver,
            preflightService: MCHostPreflightService(toolchain: workspace.makeToolchain()),
            allocatePort: { nextPort.withLock { p in p += 1; return p } },
            generateToken: { String(repeating: "a", count: 64) }
        )

        _ = try await manager.pullImage(spec: "default", tag: "ios:base", deviceModel: "iPhone17,3")
        driver.daemon.mutate { state in
            state.apps.append(
                MCGuestAppInfo(
                    bundleIdentifier: "com.example.containerapp",
                    name: "Container Demo",
                    version: "2.4.1",
                    appType: "User"
                )
            )
        }

        // First shared install auto-creates primary container, installs silently, and stops it cleanly
        let sharedRecord = try await manager.installAppIntoContainer(
            ipaURL: ipaURL,
            targetContainerRef: nil,
            isolatedContainer: false,
            baseImageRef: "ios:base"
        )
        #expect(sharedRecord.bundleIdentifier == "com.example.containerapp")
        #expect(!sharedRecord.isDedicatedContainer)
        #expect(sharedRecord.iconFileName != nil)
        #expect(manager.appIconURL(for: sharedRecord) != nil)
        #expect(try manager.inspectContainer(reference: sharedRecord.containerID).state == .stopped)

        // Launch auto-boots container in GUI mode and calls appLaunch
        let launchedContainer = try await manager.launchContainerApp(
            containerID: sharedRecord.containerID,
            bundleID: sharedRecord.bundleIdentifier,
            preferredMode: .gui
        )
        #expect(launchedContainer.state == .running)
        #expect(launchedContainer.mode == .gui)
        #expect(driver.daemon.snapshot().launchedBundles.contains("com.example.containerapp"))

        // Second shared install reuses running primary container and leaves it running
        let reusedRecord = try await manager.installAppIntoContainer(
            ipaURL: ipaURL,
            targetContainerRef: nil,
            isolatedContainer: false,
            baseImageRef: nil
        )
        #expect(reusedRecord.containerID == sharedRecord.containerID)
        #expect(try manager.inspectContainer(reference: reusedRecord.containerID).state == .running)

        // Reloading store from disk preserves container-apps.json
        let reloadedStore = MCContainerStore(runtimeRootURL: workspace.runtimeRootURL)
        #expect(try reloadedStore.listContainerApps().count == 1)

        // Dedicated isolated install creates a separate dedicated container
        let dedicatedRecord = try await manager.installAppIntoContainer(
            ipaURL: ipaURL,
            targetContainerRef: nil,
            isolatedContainer: true,
            baseImageRef: "ios:base"
        )
        #expect(dedicatedRecord.isDedicatedContainer)
        #expect(dedicatedRecord.containerID != sharedRecord.containerID)

        // Uninstall with removeDedicatedContainer deletes both app record and dedicated container
        try await manager.uninstallContainerApp(
            containerID: dedicatedRecord.containerID,
            bundleID: dedicatedRecord.bundleIdentifier,
            removeDedicatedContainer: true
        )
        #expect(try manager.listInstalledContainerApps().count == 1)
        #expect(throws: MCRuntimeError.containerNotFound(dedicatedRecord.containerID)) {
            _ = try manager.inspectContainer(reference: dedicatedRecord.containerID)
        }

        // Removing shared container removes remaining tracked apps
        try await manager.removeContainer(reference: sharedRecord.containerID, force: true)
        #expect(try manager.listInstalledContainerApps().isEmpty)
    }

    @Test
    func coldStartStaleRecoveryModeSwitchValidationAndStopAll() async throws {
        let workspace = try MCTempWorkspace(name: "EdgeCases")
        let store = MCContainerStore(runtimeRootURL: workspace.runtimeRootURL)
        let driver = FakeContainerBackendDriver(vphoneRootURL: workspace.vphoneRootURL)
        let nextPort = Mutex<UInt16>(19_700)
        let manager = MCContainerManager(
            toolchain: workspace.makeToolchain(),
            store: store,
            driver: driver,
            preflightService: MCHostPreflightService(toolchain: workspace.makeToolchain()),
            allocatePort: { nextPort.withLock { p in p += 1; return p } },
            generateToken: { String(repeating: "b", count: 64) }
        )
        _ = try await manager.pullImage(spec: "default", tag: "ios:base", deviceModel: "iPhone17,3")

        // Missing or empty IPA fails upfront without creating a container
        let missingIPA = workspace.rootURL.appendingPathComponent("Missing.ipa")
        await #expect(throws: MCRuntimeError.self) {
            _ = try await manager.installAppIntoContainer(ipaURL: missingIPA, baseImageRef: "ios:base")
        }
        #expect(try manager.listContainers(all: true).isEmpty)

        // Failed dedicated install rolls back and deletes newly created dedicated container
        let emptyIPA = workspace.rootURL.appendingPathComponent("Empty.ipa")
        try Data().write(to: emptyIPA)
        await #expect(throws: MCRuntimeError.self) {
            _ = try await manager.installAppIntoContainer(
                ipaURL: emptyIPA,
                isolatedContainer: true,
                baseImageRef: "ios:base"
            )
        }
        #expect(try manager.listContainers(all: true).isEmpty)

        // Valid IPA succeeds
        let validIPA = workspace.rootURL.appendingPathComponent("Valid.ipa")
        try Data("PK-fake-ipa-bytes".utf8).write(to: validIPA)
        driver.daemon.mutate { state in
            state.apps.append(MCGuestAppInfo(
                bundleIdentifier: "com.example.edge",
                name: "Edge App",
                version: "1.0",
                appType: "User"
            ))
        }
        let installed = try await manager.installAppIntoContainer(ipaURL: validIPA, baseImageRef: "ios:base")
        let ctrID = installed.containerID

        // Simulate stale .running record left over after crash/external close
        var stale = try manager.inspectContainer(reference: ctrID)
        stale.state = .running
        stale.mode = .headless
        stale.apiPort = 19_699
        try store.saveContainer(stale)
        try store.writeRuntimeToken("stale-token", forContainerID: ctrID)
        driver.fakeSocket.mutate { $0.pingResult = false }
        driver.daemon.mutate { $0.healthy = false }
        driver.setOnLaunch { [weak driver] in
            driver?.fakeSocket.mutate { $0.pingResult = true }
            driver?.daemon.mutate { $0.healthy = true }
        }

        // installAppIntoContainer heals stale state, starts fresh, installs, and stops cleanly
        _ = try await manager.installAppIntoContainer(ipaURL: validIPA)
        #expect(try manager.inspectContainer(reference: ctrID).state == .stopped)

        // Launching app on an already-running headless container switches cleanly to GUI mode
        _ = try await manager.startContainer(reference: ctrID, mode: .headless)
        #expect(try manager.inspectContainer(reference: ctrID).mode == .headless)
        let switched = try await manager.launchContainerApp(
            containerID: ctrID,
            bundleID: installed.bundleIdentifier,
            preferredMode: .gui
        )
        #expect(switched.state == .running)
        #expect(switched.mode == .gui)

        // Launch another dedicated container, then stopAllRunningContainers stops all active ones
        let secondCtr = try await manager.createContainer(
            options: MCContainerCreateOptions(imageReference: "ios:base", name: "extra-active")
        )
        _ = try await manager.startContainer(reference: secondCtr.id, mode: .headless)
        let stoppedIDs = await manager.stopAllRunningContainers()
        #expect(Set(stoppedIDs) == Set([ctrID, secondCtr.id]))
        #expect(try manager.listContainers(all: false).isEmpty)
    }

    @Test
    func ipaSliceNormalizerThinsMultiArchFatStrips32BitWatchAndRejectsSimulatorOnly() async throws {
        let workspace = try MCTempWorkspace(name: "SliceNormalizerTests")

        func makeThinMachO(cpuType: UInt32, magic: UInt32, payloadByte: UInt8, size: Int = 256) -> Data {
            var data = Data(repeating: payloadByte, count: size)
            var m = magic.littleEndian
            var c = cpuType.littleEndian
            data.replaceSubrange(0..<4, with: Data(bytes: &m, count: 4))
            data.replaceSubrange(4..<8, with: Data(bytes: &c, count: 4))
            return data
        }

        func makeFatBinary(_ slices: [(cpuType: UInt32, cpuSubtype: UInt32, data: Data)]) -> Data {
            let alignOffset = 16_384
            var totalSize = alignOffset
            var offsets: [Int] = []
            for item in slices {
                offsets.append(totalSize)
                totalSize += item.data.count
                let rem = totalSize % 4096
                if rem != 0 { totalSize += (4096 - rem) }
            }
            var out = Data(repeating: 0, count: totalSize)
            var magic = UInt32(0xCAFE_BABE).bigEndian
            var nfat = UInt32(slices.count).bigEndian
            out.replaceSubrange(0..<4, with: Data(bytes: &magic, count: 4))
            out.replaceSubrange(4..<8, with: Data(bytes: &nfat, count: 4))
            for (idx, item) in slices.enumerated() {
                let base = 8 + idx * 20
                var cpu = item.cpuType.bigEndian
                var sub = item.cpuSubtype.bigEndian
                var off = UInt32(offsets[idx]).bigEndian
                var sz = UInt32(item.data.count).bigEndian
                var align = UInt32(14).bigEndian
                out.replaceSubrange(base..<(base + 4), with: Data(bytes: &cpu, count: 4))
                out.replaceSubrange((base + 4)..<(base + 8), with: Data(bytes: &sub, count: 4))
                out.replaceSubrange((base + 8)..<(base + 12), with: Data(bytes: &off, count: 4))
                out.replaceSubrange((base + 12)..<(base + 16), with: Data(bytes: &sz, count: 4))
                out.replaceSubrange((base + 16)..<(base + 20), with: Data(bytes: &align, count: 4))
                out.replaceSubrange(offsets[idx]..<(offsets[idx] + item.data.count), with: item.data)
            }
            return out
        }

        func buildIPA(named name: String, configure: (URL) throws -> Void) throws -> URL {
            let stage = workspace.rootURL.appendingPathComponent("stage-\(name)", isDirectory: true)
            try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
            try configure(stage)
            let ipaURL = workspace.rootURL.appendingPathComponent("\(name).ipa")
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
            proc.currentDirectoryURL = stage
            proc.arguments = ["-rq", ipaURL.path, "Payload"]
            try proc.run()
            proc.waitUntilExit()
            #expect(proc.terminationStatus == 0)
            return ipaURL
        }

        let thinARM64 = makeThinMachO(cpuType: 0x0100_000C, magic: 0xFEED_FACF, payloadByte: 0xA1, size: 1024)
        let i386Slice = makeThinMachO(cpuType: 0x0000_0007, magic: 0xFEED_FACE, payloadByte: 0x31, size: 1024)
        let x86Slice = makeThinMachO(cpuType: 0x0100_0007, magic: 0xFEED_FACF, payloadByte: 0x64, size: 1024)
        let armv7Slice = makeThinMachO(cpuType: 0x0000_000C, magic: 0xFEED_FACE, payloadByte: 0x32, size: 1024)

        let fourArchFat = makeFatBinary([
            (0x0000_0007, 0x03, i386Slice),
            (0x0100_0007, 0x03, x86Slice),
            (0x0000_000C, 0x09, armv7Slice),
            (0x0100_000C, 0x00, thinARM64)
        ])
        let singleARM64Fat = makeFatBinary([(0x0100_000C, 0x00, thinARM64)])
        let simOnlyFat = makeFatBinary([
            (0x0000_0007, 0x03, i386Slice),
            (0x0100_0007, 0x03, x86Slice)
        ])
        let watch32Bit = makeThinMachO(cpuType: 0x0200_000C, magic: 0xFEED_FACE, payloadByte: 0x55, size: 512)

        // 1. Multi-arch Fat + 32-bit Watch bundle is thinned surgically & Watch stripped
        let fatIPA = try buildIPA(named: "MultiArch") { stage in
            let appDir = stage.appendingPathComponent("Payload/Demo.app", isDirectory: true)
            let fwDir = appDir.appendingPathComponent("Frameworks", isDirectory: true)
            let webrtc = fwDir.appendingPathComponent("WebRTC.framework", isDirectory: true)
            let flutter = fwDir.appendingPathComponent("Flutter.framework", isDirectory: true)
            let watchDir = appDir.appendingPathComponent("Watch/DemoWatch.app", isDirectory: true)
            try FileManager.default.createDirectory(at: webrtc, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: flutter, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: watchDir, withIntermediateDirectories: true)

            let plist = try PropertyListSerialization.data(
                fromPropertyList: ["CFBundleIdentifier": "com.example.multi", "CFBundleDisplayName": "Multi"],
                format: .xml,
                options: 0
            )
            try plist.write(to: appDir.appendingPathComponent("Info.plist"))
            let execURL = appDir.appendingPathComponent("Demo")
            try thinARM64.write(to: execURL)
            let webrtcURL = webrtc.appendingPathComponent("WebRTC")
            try fourArchFat.write(to: webrtcURL)
            let flutterURL = flutter.appendingPathComponent("Flutter")
            try singleARM64Fat.write(to: flutterURL)
            try watch32Bit.write(to: watchDir.appendingPathComponent("DemoWatch"))
            try FileManager.default.setAttributes(
                [.posixPermissions: NSNumber(value: 0o755)],
                ofItemAtPath: webrtcURL.path
            )
        }

        let prepared = try MCIPASliceNormalizer.prepareInstallableIPA(from: fatIPA)
        defer { prepared.cleanup() }
        #expect(prepared.temporaryDirectoryURL != nil)
        #expect(prepared.thinnedBinaries == ["Payload/Demo.app/Frameworks/WebRTC.framework/WebRTC"])
        #expect(prepared.removedWatchEntries.contains("Payload/Demo.app/Watch/DemoWatch.app/DemoWatch"))

        // Verify resulting IPA passes unzip -t and WebRTC inside it is now thin arm64
        let verifyZip = Process()
        verifyZip.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        verifyZip.arguments = ["-tq", prepared.url.path]
        try verifyZip.run()
        verifyZip.waitUntilExit()
        #expect(verifyZip.terminationStatus == 0)

        let extractedWebRTC = Process()
        extractedWebRTC.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        extractedWebRTC.arguments = ["-p", prepared.url.path, "Payload/Demo.app/Frameworks/WebRTC.framework/WebRTC"]
        let pipe = Pipe()
        extractedWebRTC.standardOutput = pipe
        try extractedWebRTC.run()
        let outBytes = pipe.fileHandleForReading.readDataToEndOfFile()
        extractedWebRTC.waitUntilExit()
        #expect(outBytes == thinARM64)

        let tempPath = prepared.temporaryDirectoryURL?.path ?? ""
        prepared.cleanup()
        #expect(!FileManager.default.fileExists(atPath: tempPath))

        // 2. Pure arm64 IPA (thin arm64 + 1-slice arm64 Fat) passes through untouched
        let pureIPA = try buildIPA(named: "PureARM64") { stage in
            let appDir = stage.appendingPathComponent("Payload/Pure.app", isDirectory: true)
            let flutter = appDir.appendingPathComponent("Frameworks/Flutter.framework", isDirectory: true)
            try FileManager.default.createDirectory(at: flutter, withIntermediateDirectories: true)
            try thinARM64.write(to: appDir.appendingPathComponent("Pure"))
            try singleARM64Fat.write(to: flutter.appendingPathComponent("Flutter"))
        }
        let purePrepared = try MCIPASliceNormalizer.prepareInstallableIPA(from: pureIPA)
        #expect(purePrepared.temporaryDirectoryURL == nil)
        #expect(purePrepared.url == pureIPA)
        #expect(purePrepared.thinnedBinaries.isEmpty)

        // 3. Simulator-only binary is rejected BEFORE creating any VM
        let simIPA = try buildIPA(named: "SimOnly") { stage in
            let appDir = stage.appendingPathComponent("Payload/Sim.app", isDirectory: true)
            try FileManager.default.createDirectory(at: appDir, withIntermediateDirectories: true)
            try simOnlyFat.write(to: appDir.appendingPathComponent("Sim"))
        }
        let store = MCContainerStore(runtimeRootURL: workspace.runtimeRootURL)
        let driver = FakeContainerBackendDriver(vphoneRootURL: workspace.vphoneRootURL)
        let manager = MCContainerManager(
            toolchain: workspace.makeToolchain(),
            store: store,
            driver: driver,
            preflightService: MCHostPreflightService(toolchain: workspace.makeToolchain()),
            allocatePort: { 19_850 },
            generateToken: { String(repeating: "e", count: 64) }
        )
        _ = try await manager.pullImage(spec: "default", tag: "ios:base", deviceModel: "iPhone17,3")
        await #expect(throws: MCRuntimeError.self) {
            _ = try await manager.installAppIntoContainer(ipaURL: simIPA, baseImageRef: "ios:base")
        }
        #expect(try manager.listContainers(all: true).isEmpty)

        // 4. installAppIntoContainer delivers thinned IPA to daemon and cleans up temp workspace
        driver.daemon.mutate { state in
            state.apps.append(MCGuestAppInfo(
                bundleIdentifier: "com.example.multi",
                name: "Multi",
                version: "1.0",
                appType: "User"
            ))
        }
        _ = try await manager.installAppIntoContainer(ipaURL: fatIPA, baseImageRef: "ios:base")
        let sentSize = driver.daemon.snapshot().installedIPABytes.last ?? 0
        let rawSize = ((try? FileManager.default.attributesOfItem(atPath: fatIPA.path))?[.size] as? NSNumber)?.intValue
            ?? 0
        #expect(sentSize > 0)
        #expect(sentSize < rawSize)
    }

    @Test
    func interactiveContainerAppLaunchConfiguresUnlockSkipsSetupAndVerifiesForeground() async throws {
        let workspace = try MCTempWorkspace()
        let executor = FakeVPhoneCLIExecutor()
        let socketClient = FakeSocketClient()
        let cliDriver = MCVPhoneBackendDriver(
            toolchain: workspace.makeToolchain(),
            executor: executor,
            socketClient: socketClient,
            autoDetectLaunchpad: false
        )
        try await cliDriver.launchVM(MCVMLaunchRequest(
            vmName: "vm-gui",
            mode: .gui,
            cpu: 4,
            memoryMB: 4096,
            apiPort: 19_002,
            apiToken: "tok"
        ))
        try await cliDriver.launchVM(MCVMLaunchRequest(
            vmName: "vm-headless",
            mode: .headless,
            cpu: 4,
            memoryMB: 4096,
            apiPort: 19_003,
            apiToken: "tok"
        ))
        #expect(executor.invocations.contains {
            $0.arguments == ["vm", "config", "vm-gui", "--cpu", "4", "--memory", "4096", "--unlock-at-startup", "on"]
        })
        #expect(executor.invocations.contains {
            $0.arguments == ["vm", "config", "vm-headless", "--cpu", "4", "--memory", "4096"]
        })

        let store = MCContainerStore(runtimeRootURL: workspace.runtimeRootURL)
        let driver = FakeContainerBackendDriver(vphoneRootURL: workspace.vphoneRootURL)
        driver.daemon.mutate { state in
            state.rpcResponses["setup.status"] = .object([
                "pending": .bool(true),
                "running": .bool(false),
                "setup_done": .bool(false)
            ])
            state.rpcResponses["screen.unlock"] = .object([
                "locked": .bool(true),
                "screen_off": .bool(false)
            ])
            state.foregroundReplies = [
                .object(["bundle_id": .string("com.apple.springboard"), "verified": .bool(false)]),
                .object(["bundle_id": .string("com.example.target"), "verified": .bool(true)])
            ]
        }
        let manager = MCContainerManager(
            toolchain: workspace.makeToolchain(),
            store: store,
            driver: driver,
            preflightService: MCHostPreflightService(toolchain: workspace.makeToolchain()),
            allocatePort: { 19_860 },
            generateToken: { String(repeating: "f", count: 64) }
        )
        _ = try await manager.pullImage(spec: "default", tag: "ios:base", deviceModel: "iPhone17,3")
        let container = try await manager.createContainer(options: MCContainerCreateOptions(
            imageReference: "ios:base",
            name: "interactive-ctr",
            mode: .gui
        ))

        _ = try await manager.launchContainerApp(
            containerID: container.id,
            bundleID: "com.example.target",
            preferredMode: .gui
        )

        let daemonSnapshot = driver.daemon.snapshot()
        let methods = daemonSnapshot.rpcCalls.map(\.method)
        #expect(methods.contains("setup.status"))
        #expect(methods.contains("setup.skip"))
        #expect(methods.contains("screen.unlock"))
        #expect(methods.contains("display.auto_lock.set"))
        #expect(daemonSnapshot.launchedBundles.filter { $0 == "com.example.target" }.count == 2)
        let setupSkipCall = daemonSnapshot.rpcCalls.first { $0.method == "setup.skip" }
        #expect(setupSkipCall?.params?["force"] == .bool(true))
        let autoLockCall = daemonSnapshot.rpcCalls.first { $0.method == "display.auto_lock.set" }
        #expect(autoLockCall?.params?["seconds"] == .integer(0))

        let socketRequests = driver.fakeSocket.snapshot().requests
        #expect(socketRequests.contains {
            $0.payload["t"] == .string("key") && $0.payload["name"] == .string("home")
        })

        // Wave 2 hardening regressions:
        // 1. MCIPASliceNormalizer rejects zip-slip paths
        let stageDir = workspace.rootURL.appendingPathComponent("stage", isDirectory: true)
        #expect(throws: MCRuntimeError.self) {
            _ = try MCIPASliceNormalizer.validatedStageURL(forEntryPath: "../evil", in: stageDir)
        }
        #expect(throws: MCRuntimeError.self) {
            _ = try MCIPASliceNormalizer.validatedStageURL(forEntryPath: "/etc/passwd", in: stageDir)
        }

        // 2. extractFormatFlag stops at `--` and propagates exec exit codes
        let failExecDriver = FakeContainerBackendDriver(vphoneRootURL: workspace.vphoneRootURL)
        let cliStore = MCContainerStore(runtimeRootURL: workspace.rootURL.appendingPathComponent("cli-rt"))
        let cliMgr = MCContainerManager(
            toolchain: workspace.makeToolchain(),
            store: cliStore,
            driver: failExecDriver,
            preflightService: MCHostPreflightService(toolchain: workspace.makeToolchain()),
            allocatePort: { 19_861 },
            generateToken: { String(repeating: "e", count: 64) }
        )
        let rec = MCContainerRecord(
            id: "ctr-cli-wave2",
            name: "w2-box",
            imageID: "img-w2",
            imageReference: "ios:latest",
            vmName: "ctr-cli-wave2",
            state: .running,
            mode: .headless,
            cpu: 2,
            memoryMB: 2048,
            diskGB: 16,
            apiPort: 19_861,
            socketPath: failExecDriver.socketPath(forVMNamed: "ctr-cli-wave2"),
            labels: [:],
            createdAt: Date()
        )
        try cliStore.saveContainer(rec)
        try cliStore.writeRuntimeToken(String(repeating: "e", count: 64), forContainerID: rec.id)

        // Pass `--format=bogus` AFTER `--`: must reach guest shell without triggering CLI flag parse error
        let stdoutBuf = Mutex("")
        let stderrBuf = Mutex("")
        let streams = MCCLIStreams(
            writeStdout: { s in stdoutBuf.withLock { $0 += s } },
            writeStderr: { s in stderrBuf.withLock { $0 += s } }
        )
        failExecDriver.fakeSocket.mutate {
            $0.shellExitCode = 7
        }
        let execCode = await MacOverCLIRunner.run(
            arguments: ["exec", "w2-box", "--", "tool", "--format=bogus"],
            manager: cliMgr,
            streams: streams
        )
        #expect(execCode == 1)
        #expect(failExecDriver.fakeSocket.snapshot().shellCommands.last?.contains("--format=bogus") == true)

        // Re-verify store reloads across separate MCContainerStore instances (flock + disk reload)
        let secondStoreInstance = MCContainerStore(runtimeRootURL: workspace.rootURL.appendingPathComponent("cli-rt"))
        #expect(try secondStoreInstance.resolveContainer("w2-box").id == rec.id)

        // Wave 1: mutating containers must NOT rewrite untouched images.json / build-cache.json
        let rtURL = workspace.rootURL.appendingPathComponent("cli-rt")
        let imagesJSON = rtURL.appendingPathComponent("store/images.json")
        let buildCacheJSON = rtURL.appendingPathComponent("store/build-cache.json")
        var imgStatBefore = stat()
        var cacheStatBefore = stat()
        #expect(stat(imagesJSON.path, &imgStatBefore) == 0)
        #expect(stat(buildCacheJSON.path, &cacheStatBefore) == 0)

        var updatedRec = rec
        updatedRec.state = .stopped
        try secondStoreInstance.saveContainer(updatedRec)

        var imgStatAfter = stat()
        var cacheStatAfter = stat()
        #expect(stat(imagesJSON.path, &imgStatAfter) == 0)
        #expect(stat(buildCacheJSON.path, &cacheStatAfter) == 0)
        #expect(imgStatAfter.st_ino == imgStatBefore.st_ino)
        #expect(cacheStatAfter.st_ino == cacheStatBefore.st_ino)
    }

    @Test
    func validateCLIIdentifierRejectsUnsafeTokens() throws {
        #expect(try MCVPhoneBackendDriver.validateCLIIdentifier("iphone-26", field: "vmName") == "iphone-26")
        #expect(try MCVPhoneBackendDriver.validateCLIIdentifier("26.1.0_beta-1", field: "ver") == "26.1.0_beta-1")
        for bad in ["", "-flag", "--option", "../escape", "has space", "bad\nline"] {
            #expect(throws: (any Error).self) {
                _ = try MCVPhoneBackendDriver.validateCLIIdentifier(bad, field: "vmName")
            }
        }
    }
}
