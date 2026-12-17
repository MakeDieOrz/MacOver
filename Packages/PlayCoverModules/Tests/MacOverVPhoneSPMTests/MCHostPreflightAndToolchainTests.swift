//
//  MCHostPreflightAndToolchainTests.swift
//  MacOverVPhoneSPMTests
//

import Foundation
import MacOverVPhone
import Synchronization
import Testing

@Suite
struct MCHostPreflightAndToolchainTests {
    @Test
    func csrStatusParsingDetectsOptionAResearchGuestsAndFullDisable() {
        let lockedOutput = """
        System Integrity Protection status: enabled.
        """
        let locked = MCHostPreflightService.parseCSRStatus(lockedOutput)
        #expect(!locked.researchGuestsAllowed)
        #expect(!locked.debuggingRestrictionsDisabled)
        #expect(!locked.sipFullyDisabled)

        let optionAOutput = """
        System Integrity Protection status: enabled (Custom Configuration).

        Configuration:
            Apple Internal: disabled
            Kext Signing: enabled
            Filesystem Protections: enabled
            Debugging Restrictions: disabled
            DTrace Restrictions: enabled
            NVRAM Protections: enabled
            Research Guests: enabled
        """
        let optionA = MCHostPreflightService.parseCSRStatus(optionAOutput)
        #expect(optionA.researchGuestsAllowed)
        #expect(optionA.debuggingRestrictionsDisabled)
        #expect(!optionA.sipFullyDisabled)

        let disabled = MCHostPreflightService.parseCSRStatus("System Integrity Protection status: disabled.")
        #expect(disabled.sipFullyDisabled)
        #expect(disabled.debuggingRestrictionsDisabled)
        #expect(disabled.nvramProtectionsDisabled)
    }

    @Test
    func preflightEvaluatorHandlesBitmasksNestedVMAndBundlePresence() async throws {
        let workspace = try MCTempWorkspace()
        let executor = FakeVPhoneCLIExecutor()
        let mask = MCHostPreflightService.csrAllowResearchGuestsMask | MCHostPreflightService.csrAllowTaskForPIDMask
        let probe = MCHostSystemProbe(
            readCSRConfig: { mask },
            readCSRUtilOutput: { "System Integrity Protection status: enabled (Custom Configuration)." },
            readBootArgs: { "" },
            isArm64Host: { true },
            isNestedVM: { false }
        )

        let service = MCHostPreflightService(
            toolchain: workspace.makeToolchain(),
            executor: executor,
            probe: probe
        )
        let report = await service.check(runCLIPreflight: true)
        #expect(report.isReady)
        #expect(report.researchGuestsAllowed)
        #expect(report.debuggingRestrictionsDisabled)
        #expect(report.amfiPolicy == .escalatorReady)
        #expect(report.bundle?.version == "2.19.0")
        #expect(report.vphoneRootSameAPFSVolume)
        #expect(executor.invocations.first?.arguments == ["host", "preflight"])

        let noBundleToolchain = MCVPhoneToolchainManager(
            config: MCVPhoneToolchainConfig(
                runtimeRootURL: workspace.runtimeRootURL,
                vphoneRootURL: workspace.vphoneRootURL,
                explicitBundleURL: nil
            ),
            environment: [:],
            homeDirectory: workspace.rootURL.appendingPathComponent("empty-home", isDirectory: true),
            systemLaunchpadBundlesDirectory: workspace.rootURL.appendingPathComponent("empty-sys", isDirectory: true)
        )
        let noBundleService = MCHostPreflightService(
            toolchain: noBundleToolchain,
            executor: executor,
            probe: probe,
            autoDetectLaunchpad: false
        )
        let noBundleReport = await noBundleService.check(runCLIPreflight: false)
        #expect(noBundleReport.bundle == nil)
        #expect(!noBundleReport.vphoneRootSameAPFSVolume)

        let nestedReport = MCHostPreflightService.evaluatePreflight(
            MCHostPreflightService.MCHostPreflightInput(
                isPhysicalAppleSilicon: true,
                isNestedVM: true,
                csrActiveConfig: mask,
                csrUtilOutput: "",
                bootArgs: "",
                bundle: report.bundle,
                vphoneRootPath: workspace.vphoneRootURL.path,
                vphoneRootSameAPFSVolume: true,
                cliPreflightPassed: true,
                cliPreflightSummary: nil
            )
        )
        #expect(!nestedReport.isReady)
        #expect(nestedReport.issues.contains { $0.contains("Nested virtualization") })
    }

    @Test
    func toolchainDiscoversManagedBundlesVerifiesSHA256AndChecksAPFSVolume() throws {
        let workspace = try MCTempWorkspace()
        let isolatedSystemBundles = workspace.rootURL.appendingPathComponent("SystemBundles", isDirectory: true)
        let toolchain = MCVPhoneToolchainManager(
            config: MCVPhoneToolchainConfig(
                runtimeRootURL: workspace.runtimeRootURL,
                vphoneRootURL: workspace.vphoneRootURL,
                explicitBundleURL: nil
            ),
            environment: [:],
            homeDirectory: workspace.rootURL,
            systemLaunchpadBundlesDirectory: isolatedSystemBundles
        )

        #expect(throws: MCRuntimeError.vphoneBundleNotFound) {
            _ = try toolchain.resolveActiveBundle()
        }

        let selected = try toolchain.useBundle(at: workspace.bundleURL.path)
        #expect(selected.source == .explicitSelection)
        #expect(selected.cliSHA256.count == 64)

        let resolved = try toolchain.resolveActiveBundle()
        #expect(resolved.cliPath == workspace.cliURL.standardizedFileURL.path)

        let verified = try toolchain.verifyBundle()
        #expect(verified.cliSHA256 == resolved.cliSHA256)

        let symlinkURL = workspace.rootURL.appendingPathComponent("linked-vphone", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: workspace.vphoneRootURL)
        #expect(MCVPhoneToolchainManager.areOnSameAPFSVolume(workspace.runtimeRootURL, workspace.vphoneRootURL))
        #expect(MCVPhoneToolchainManager.areOnSameAPFSVolume(
            symlinkURL,
            symlinkURL.appendingPathComponent("machines", isDirectory: true)
        ))

        let fakeLaunchpad = workspace.rootURL.appendingPathComponent("vphone-launchpad-cli")
        try Data("#!/bin/sh\necho ok\n".utf8).write(to: fakeLaunchpad)
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: 0o755)],
            ofItemAtPath: fakeLaunchpad.path
        )
        let launchpadToolchain = MCVPhoneToolchainManager(
            config: MCVPhoneToolchainConfig(
                runtimeRootURL: workspace.runtimeRootURL,
                vphoneRootURL: workspace.vphoneRootURL
            ),
            environment: ["MACOVER_VPHONE_LAUNCHPAD_CLI": fakeLaunchpad.path],
            homeDirectory: workspace.rootURL
        )
        #expect(launchpadToolchain.resolveLaunchpadCLIURL()?.path == fakeLaunchpad.standardizedFileURL.path)
    }

    @Test
    func preflightRecoversAMFIAllowlistViaLaunchpadBundleVerify() async throws {
        let workspace = try MCTempWorkspace()
        let executor = FakeVPhoneCLIExecutor()
        let launchpadURL = workspace.rootURL.appendingPathComponent("vphone-launchpad-cli")
        try Data("#!/bin/sh\necho ok\n".utf8).write(to: launchpadURL)
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: 0o755)],
            ofItemAtPath: launchpadURL.path
        )

        let seenBlock = Mutex(false)
        executor.handler = { invocation in
            if invocation.arguments == ["host", "preflight"] {
                let isFirst = seenBlock.withLock { flag -> Bool in
                    if flag { return false }
                    flag = true
                    return true
                }
                if isFirst {
                    return MCCommandOutput(
                        exitCode: 1,
                        stdout: "",
                        stderr: "Error: AMFI blocked vphone-vm, so the VM could not start."
                    )
                }
            }
            return MCCommandOutput(exitCode: 0, stdout: "Host preflight passed", stderr: "")
        }

        let mask = MCHostPreflightService.csrAllowResearchGuestsMask | MCHostPreflightService.csrAllowTaskForPIDMask
        let probe = MCHostSystemProbe(
            readCSRConfig: { mask },
            readCSRUtilOutput: { "System Integrity Protection status: enabled (Custom Configuration)." },
            readBootArgs: { "" },
            isArm64Host: { true },
            isNestedVM: { false }
        )

        let service = MCHostPreflightService(
            toolchain: workspace.makeToolchain(),
            executor: executor,
            probe: probe,
            launchpadCLIURL: launchpadURL
        )
        let report = await service.check(runCLIPreflight: true)
        #expect(report.isReady)
        #expect(report.cliPreflightPassed == true)
        #expect(executor.invocations.contains { $0.arguments == ["bundle", "verify", "2.19.0"] })
        #expect(executor.invocations.filter { $0.arguments == ["host", "preflight"] }.count == 2)
    }
}
