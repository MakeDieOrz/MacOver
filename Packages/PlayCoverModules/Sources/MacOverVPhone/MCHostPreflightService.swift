//
//  MCHostPreflightService.swift
//  MacOverVPhone
//

import Darwin
import Foundation
import PlayCoverCore

public struct MCCSRStatusFlags: Equatable, Sendable {
    public let researchGuestsAllowed: Bool
    public let debuggingRestrictionsDisabled: Bool
    public let sipFullyDisabled: Bool
    public let nvramProtectionsDisabled: Bool

    public init(
        researchGuestsAllowed: Bool,
        debuggingRestrictionsDisabled: Bool,
        sipFullyDisabled: Bool,
        nvramProtectionsDisabled: Bool
    ) {
        self.researchGuestsAllowed = researchGuestsAllowed
        self.debuggingRestrictionsDisabled = debuggingRestrictionsDisabled
        self.sipFullyDisabled = sipFullyDisabled
        self.nvramProtectionsDisabled = nvramProtectionsDisabled
    }
}

public struct MCHostSystemProbe: Sendable {
    public let readCSRConfig: @Sendable () -> UInt32?
    public let readCSRUtilOutput: @Sendable () -> String?
    public let readBootArgs: @Sendable () -> String?
    public let isArm64Host: @Sendable () -> Bool
    public let isNestedVM: @Sendable () -> Bool

    public init(
        readCSRConfig: @escaping @Sendable () -> UInt32?,
        readCSRUtilOutput: @escaping @Sendable () -> String?,
        readBootArgs: @escaping @Sendable () -> String?,
        isArm64Host: @escaping @Sendable () -> Bool,
        isNestedVM: @escaping @Sendable () -> Bool
    ) {
        self.readCSRConfig = readCSRConfig
        self.readCSRUtilOutput = readCSRUtilOutput
        self.readBootArgs = readBootArgs
        self.isArm64Host = isArm64Host
        self.isNestedVM = isNestedVM
    }

    public static let live = MCHostSystemProbe(
        readCSRConfig: { MCHostPreflightService.liveCSRGetActiveConfig() },
        readCSRUtilOutput: { MCHostPreflightService.readProcessOutput("/usr/bin/csrutil", arguments: ["status"]) },
        readBootArgs: { MCHostPreflightService.liveSysctlString("kern.bootargs") },
        isArm64Host: { MCHostPreflightService.liveSysctlBool("hw.optional.arm64") },
        isNestedVM: { MCHostPreflightService.liveSysctlBool("kern.hv_vmm_present") }
    )
}

public final class MCHostPreflightService: Sendable {
    public static let csrAllowTaskForPIDMask: UInt32 = 1 << 2
    public static let csrAllowResearchGuestsMask: UInt32 = 1 << 12

    public static let recommendedRecoveryCommands = """
    csrutil enable --without debug
    csrutil allow-research-guests enable
    """

    private let toolchain: MCVPhoneToolchainManager
    private let executor: any MCVPhoneCommandExecuting
    private let probe: MCHostSystemProbe
    private let launchpadCLIURL: URL?

    public init(
        toolchain: MCVPhoneToolchainManager = MCVPhoneToolchainManager(),
        executor: any MCVPhoneCommandExecuting = MCProcessVPhoneCLIExecutor(),
        probe: MCHostSystemProbe = .live,
        launchpadCLIURL: URL? = nil,
        autoDetectLaunchpad: Bool = true
    ) {
        self.toolchain = toolchain
        self.executor = executor
        self.probe = probe
        self.launchpadCLIURL = launchpadCLIURL ?? (autoDetectLaunchpad ? toolchain.resolveLaunchpadCLIURL() : nil)
    }

    @concurrent
    public func check(runCLIPreflight: Bool = true) async -> MCHostPreflightReport {
        let isArm64 = probe.isArm64Host()
        let nestedVM = probe.isNestedVM()
        let csrConfig = probe.readCSRConfig()
        let csrOutput = csrConfig == nil ? (probe.readCSRUtilOutput() ?? "") : ""
        let bootArgs = probe.readBootArgs() ?? ""
        let bundle = try? toolchain.resolveActiveBundle()
        let sameAPFSVolume: Bool
        if let bundle {
            sameAPFSVolume = MCVPhoneToolchainManager.areOnSameAPFSVolume(
                toolchain.config.vphoneRootURL,
                URL(fileURLWithPath: bundle.bundlePath)
            )
        } else {
            sameAPFSVolume = false
        }

        var cliPreflightPassed: Bool?
        var cliPreflightSummary: String?
        if runCLIPreflight, let bundle {
            var checkResult = await runCLIPreflightCheck(bundle: bundle)
            if !checkResult.passed,
               let summary = checkResult.summary,
               summary.localizedCaseInsensitiveContains("AMFI blocked vphone-vm"),
               await recoverAMFIWithLaunchpad(bundleVersion: bundle.version) {
                checkResult = await runCLIPreflightCheck(bundle: bundle)
            }
            cliPreflightPassed = checkResult.passed
            cliPreflightSummary = checkResult.summary
        }

        return Self.evaluatePreflight(
            MCHostPreflightInput(
                isPhysicalAppleSilicon: isArm64,
                isNestedVM: nestedVM,
                csrActiveConfig: csrConfig,
                csrUtilOutput: csrOutput,
                bootArgs: bootArgs,
                bundle: bundle,
                vphoneRootPath: toolchain.config.vphoneRootURL.path,
                vphoneRootSameAPFSVolume: sameAPFSVolume,
                cliPreflightPassed: cliPreflightPassed,
                cliPreflightSummary: cliPreflightSummary
            )
        )
    }

    private func runCLIPreflightCheck(bundle: MCVPhoneBundleInfo) async -> (passed: Bool, summary: String?) {
        do {
            let machinesDir = toolchain.config.vphoneRootURL
                .appendingPathComponent("machines", isDirectory: true)
                .path
            let output = try await executor.run(
                executableURL: URL(fileURLWithPath: bundle.cliPath),
                arguments: ["host", "preflight"],
                environment: [
                    "VPHONE_ROOT": toolchain.config.vphoneRootURL.path,
                    "VPHONE_LIBRARY_ROOT": machinesDir
                ],
                workingDirectory: nil,
                timeoutSeconds: 15
            )
            let combined = [output.stdout, output.stderr]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            return (output.exitCode == 0, combined.isEmpty ? nil : combined)
        } catch {
            return (false, error.localizedDescription)
        }
    }

    private func recoverAMFIWithLaunchpad(bundleVersion: String?) async -> Bool {
        guard let launchpadCLIURL,
              let bundleVersion,
              let safeVersion = try? MCVPhoneBackendDriver.validateCLIIdentifier(
                  bundleVersion,
                  field: "bundleVersion"
              ) else {
            return false
        }
        let machinesDir = toolchain.config.vphoneRootURL
            .appendingPathComponent("machines", isDirectory: true)
            .path
        guard let output = try? await executor.run(
            executableURL: launchpadCLIURL,
            arguments: ["bundle", "verify", safeVersion],
            environment: [
                "VPHONE_ROOT": toolchain.config.vphoneRootURL.path,
                "VPHONE_LIBRARY_ROOT": machinesDir
            ],
            workingDirectory: nil,
            timeoutSeconds: 60
        ) else {
            return false
        }
        return output.exitCode == 0
    }

    public struct MCHostPreflightInput: Sendable {
        public let isPhysicalAppleSilicon: Bool
        public let isNestedVM: Bool
        public let csrActiveConfig: UInt32?
        public let csrUtilOutput: String
        public let bootArgs: String
        public let bundle: MCVPhoneBundleInfo?
        public let vphoneRootPath: String
        public let vphoneRootSameAPFSVolume: Bool
        public let cliPreflightPassed: Bool?
        public let cliPreflightSummary: String?

        public init(
            isPhysicalAppleSilicon: Bool,
            isNestedVM: Bool,
            csrActiveConfig: UInt32?,
            csrUtilOutput: String,
            bootArgs: String,
            bundle: MCVPhoneBundleInfo?,
            vphoneRootPath: String,
            vphoneRootSameAPFSVolume: Bool,
            cliPreflightPassed: Bool?,
            cliPreflightSummary: String?
        ) {
            self.isPhysicalAppleSilicon = isPhysicalAppleSilicon
            self.isNestedVM = isNestedVM
            self.csrActiveConfig = csrActiveConfig
            self.csrUtilOutput = csrUtilOutput
            self.bootArgs = bootArgs
            self.bundle = bundle
            self.vphoneRootPath = vphoneRootPath
            self.vphoneRootSameAPFSVolume = vphoneRootSameAPFSVolume
            self.cliPreflightPassed = cliPreflightPassed
            self.cliPreflightSummary = cliPreflightSummary
        }
    }

    public static func evaluatePreflight(_ input: MCHostPreflightInput) -> MCHostPreflightReport {
        let isPhysicalAppleSilicon = input.isPhysicalAppleSilicon
        let isNestedVM = input.isNestedVM
        let csrActiveConfig = input.csrActiveConfig
        let csrUtilOutput = input.csrUtilOutput
        let bootArgs = input.bootArgs
        let bundle = input.bundle
        let vphoneRootPath = input.vphoneRootPath
        let vphoneRootSameAPFSVolume = input.vphoneRootSameAPFSVolume
        let cliPreflightPassed = input.cliPreflightPassed
        let cliPreflightSummary = input.cliPreflightSummary
        let parsedFlags = parseCSRStatus(csrUtilOutput)
        let bitmaskResearch = csrActiveConfig.map { ($0 & csrAllowResearchGuestsMask) != 0 } ?? false
        let bitmaskDebugOff = csrActiveConfig.map { ($0 & csrAllowTaskForPIDMask) != 0 } ?? false

        let researchGuestsAllowed = parsedFlags.researchGuestsAllowed || bitmaskResearch
        let debuggingRestrictionsDisabled = parsedFlags.debuggingRestrictionsDisabled
            || parsedFlags.sipFullyDisabled
            || bitmaskDebugOff

        let amfiTokens = bootArgs.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        let hasFullAMFIBypass = amfiTokens.contains("amfi_get_out_of_my_way=1")
            || amfiTokens.contains("amfi_get_out_of_my_way=0x1")

        let amfiPolicy: MCHostAMFIPolicy
        if debuggingRestrictionsDisabled {
            amfiPolicy = hasFullAMFIBypass ? .fullBypass : .escalatorReady
        } else if hasFullAMFIBypass {
            amfiPolicy = .fullBypass
        } else if csrActiveConfig != nil || !csrUtilOutput.isEmpty {
            amfiPolicy = .blocked
        } else {
            amfiPolicy = .unknown
        }

        var issues: [String] = []
        if !isPhysicalAppleSilicon {
            issues.append("Requires an Apple Silicon Mac.")
        }
        if isNestedVM {
            issues.append("Nested virtualization cannot boot PV=3 vphone guests; run on physical Apple Silicon.")
        }
        if !researchGuestsAllowed {
            issues.append("Research guests disabled (run `csrutil allow-research-guests enable` in Recovery).")
        }
        if amfiPolicy == .blocked {
            issues.append(
                "Debugging restrictions active (run `csrutil enable --without debug` in Recovery for vphone-escalator)."
            )
        }
        if bundle == nil {
            issues.append("VPhone.bundle / vphone-cli was not found.")
        }
        if let cliPassed = cliPreflightPassed, !cliPassed {
            issues.append(cliPreflightSummary ?? "vphone-cli host preflight reported host setup incomplete.")
        }

        return MCHostPreflightReport(
            isPhysicalAppleSilicon: isPhysicalAppleSilicon,
            isNestedVM: isNestedVM,
            csrActiveConfig: csrActiveConfig,
            researchGuestsAllowed: researchGuestsAllowed,
            debuggingRestrictionsDisabled: debuggingRestrictionsDisabled,
            amfiPolicy: amfiPolicy,
            bundle: bundle,
            vphoneRootPath: vphoneRootPath,
            vphoneRootSameAPFSVolume: vphoneRootSameAPFSVolume,
            cliPreflightPassed: cliPreflightPassed,
            cliPreflightSummary: cliPreflightSummary,
            issues: issues
        )
    }

    public static func parseCSRStatus(_ output: String) -> MCCSRStatusFlags {
        let lines = output
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }

        let sipFullyDisabled = lines.contains { line in
            line == "system integrity protection status: disabled."
                || line == "system integrity protection status: disabled"
        }
        let debuggingDisabled = sipFullyDisabled || lines.contains { line in
            line == "debugging restrictions: disabled"
                || line == "debugging restrictions: disabled."
        }
        let nvramDisabled = sipFullyDisabled || lines.contains { line in
            line == "nvram protections: disabled"
                || line == "nvram protections: disabled."
        }
        let researchGuestsAllowed = lines.contains { line in
            (line.contains("research guests") || line.contains("allow-research-guests"))
                && (line.contains("enabled") || line.contains("allowed"))
        }

        return MCCSRStatusFlags(
            researchGuestsAllowed: researchGuestsAllowed,
            debuggingRestrictionsDisabled: debuggingDisabled,
            sipFullyDisabled: sipFullyDisabled,
            nvramProtectionsDisabled: nvramDisabled
        )
    }

    fileprivate static func liveCSRGetActiveConfig() -> UInt32? {
        typealias CSRGetActiveConfigFn = @convention(c) (UnsafeMutablePointer<UInt32>?) -> Int32
        guard let handle = dlopen(nil, RTLD_LAZY) else {
            return nil
        }
        defer { dlclose(handle) }
        guard let sym = dlsym(handle, "csr_get_active_config") else {
            return nil
        }
        let csrGetActiveConfig = unsafeBitCast(sym, to: CSRGetActiveConfigFn.self)
        var config: UInt32 = 0
        guard csrGetActiveConfig(&config) == 0 else { return nil }
        return config
    }

    fileprivate static func liveSysctlBool(_ name: String) -> Bool {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard Darwin.sysctlbyname(name, &value, &size, nil, 0) == 0 else {
            return false
        }
        return value != 0
    }

    fileprivate static func liveSysctlString(_ name: String) -> String? {
        var size = 0
        guard Darwin.sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else {
            return nil
        }
        var buffer = [CChar](repeating: 0, count: size + 1)
        guard Darwin.sysctlbyname(name, &buffer, &size, nil, 0) == 0 else {
            return nil
        }
        let end = buffer.firstIndex(of: 0) ?? buffer.count
        return String(bytes: buffer.prefix(end).map { UInt8(bitPattern: $0) }, encoding: .utf8)
    }

    fileprivate static func readProcessOutput(_ binary: String, arguments: [String]) -> String? {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = arguments
        process.environment = Shell.sanitizedBaseEnvironment()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = pipe
        let readHandle = pipe.fileHandleForReading
        let writeHandle = pipe.fileHandleForWriting
        let timeoutTimer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timeoutTimer.schedule(deadline: .now() + 5.0)
        timeoutTimer.setEventHandler {
            if process.isRunning {
                process.terminate()
            }
        }
        defer {
            timeoutTimer.cancel()
            try? readHandle.close()
            try? writeHandle.close()
        }
        do {
            try process.run()
            timeoutTimer.resume()
            try? writeHandle.close()
            let maxBytes = 256 * 1024
            var data = Data()
            while data.count < maxBytes {
                let chunk = (try? readHandle.read(upToCount: min(16_384, maxBytes - data.count))) ?? Data()
                if chunk.isEmpty { break }
                data.append(chunk)
            }
            process.waitUntilExit()
            return String(data: data, encoding: .utf8)
        } catch {
            return nil
        }
    }
}
