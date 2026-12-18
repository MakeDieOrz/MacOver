//
//  MCCoverfileBuilder.swift
//  MacOverVPhone
//

import CryptoKit
import Foundation
import PlayCoverCore

public struct MCBuildProgressEvent: Equatable, Sendable {
    public let stepIndex: Int
    public let totalSteps: Int
    public let instruction: String
    public let cached: Bool

    public init(stepIndex: Int, totalSteps: Int, instruction: String, cached: Bool) {
        self.stepIndex = stepIndex
        self.totalSteps = totalSteps
        self.instruction = instruction
        self.cached = cached
    }
}

public final class MCCoverfileBuilder: Sendable {
    private let store: MCContainerStore
    private let driver: any MCContainerBackendDriver
    private let allocatePort: @Sendable () throws -> UInt16
    private let generateToken: @Sendable () throws -> String

    public init(
        store: MCContainerStore,
        driver: any MCContainerBackendDriver,
        allocatePort: @escaping @Sendable () throws -> UInt16,
        generateToken: @escaping @Sendable () throws -> String
    ) {
        self.store = store
        self.driver = driver
        self.allocatePort = allocatePort
        self.generateToken = generateToken
    }

    public func build(
        coverfileURL: URL,
        contextDirectory: URL,
        tag: String,
        noCache: Bool = false,
        onProgress: (@Sendable (MCBuildProgressEvent) -> Void)? = nil
    ) async throws -> MCImageRecord {
        let content = try String(contentsOf: coverfileURL, encoding: .utf8)
        let coverfile = try MCCoverfileParser.parse(contents: content, contextDirectory: contextDirectory)
        let normalizedTag = MCContainerStore.normalizedImageReference(tag)

        let baseImage = try store.resolveImage(coverfile.baseImage)
        var currentImage = baseImage
        var cumulativeDigest = baseImage.layerDigest

        var stepDigests: [String] = []
        var contextSnapshots: [String: (url: URL, digest: [UInt8])] = [:]
        for step in coverfile.steps {
            let stepResult = try computeStepDigestAndSnapshots(
                previousDigest: cumulativeDigest,
                step: step.instruction,
                contextDirectory: contextDirectory,
                snapshots: &contextSnapshots
            )
            cumulativeDigest = stepResult
            stepDigests.append(cumulativeDigest)
        }

        let finalDigest = cumulativeDigest
        if !noCache, let cachedFinal = try store.cachedImage(forLayerDigest: finalDigest) {
            for (idx, step) in coverfile.steps.enumerated() {
                onProgress?(MCBuildProgressEvent(
                    stepIndex: idx + 1,
                    totalSteps: coverfile.steps.count,
                    instruction: Self.redactedInstructionText(for: step.instruction),
                    cached: true
                ))
            }
            return try store.tagImage(id: cachedFinal.id, addReference: normalizedTag)
        }

        // Find highest cached intermediate layer.
        var startIndex = 0
        if !noCache {
            for idx in stride(from: coverfile.steps.count - 1, through: 0, by: -1) {
                if let cached = try store.cachedImage(forLayerDigest: stepDigests[idx]) {
                    currentImage = cached
                    startIndex = idx + 1
                    for cachedIdx in 0...idx {
                        onProgress?(MCBuildProgressEvent(
                            stepIndex: cachedIdx + 1,
                            totalSteps: coverfile.steps.count,
                            instruction: Self.redactedInstructionText(for: coverfile.steps[cachedIdx].instruction),
                            cached: true
                        ))
                    }
                    break
                }
            }
        }

        let buildCPU = coverfile.cpu ?? currentImage.defaultCPU
        let buildMemory = coverfile.memoryMB ?? currentImage.defaultMemoryMB
        let buildDisk = coverfile.diskGB ?? currentImage.defaultDiskGB
        let buildDevice = coverfile.deviceModel ?? currentImage.deviceModel

        let remainingSteps = Array(coverfile.steps.dropFirst(startIndex))
        let requiresGuestExecution = remainingSteps.contains { step in
            switch step.instruction {
            case .caTrust, .ipa, .copy, .setting, .run:
                return true
            case .from, .device, .resources, .label, .entrypointApp:
                return false
            }
        }

        let tempVMName = "build-\(UUID().uuidString.prefix(12).lowercased())"
        try await driver.cloneVM(
            sourceVMName: currentImage.vmDirName,
            targetVMName: tempVMName,
            newIdentity: true
        )

        var buildVMStopped = true

        let drv = driver
        func cleanupTempBuildVM() async {
            let alreadyStopped = buildVMStopped
            await Task.detached(priority: .utility) {
                if !alreadyStopped {
                    try? await drv.stopVM(vmName: tempVMName)
                }
                try? await drv.deleteVM(vmName: tempVMName)
            }.value
            buildVMStopped = true
        }

        do {
            if requiresGuestExecution {
                let port = try allocatePort()
                let token = try generateToken()
                try await driver.launchVM(
                    MCVMLaunchRequest(
                        vmName: tempVMName,
                        mode: .headless,
                        cpu: buildCPU,
                        memoryMB: buildMemory,
                        apiPort: port,
                        apiToken: token
                    )
                )
                buildVMStopped = false

                let daemon = try driver.daemonClient(port: port, token: token)
                try await waitForDaemonHealth(daemon, timeoutSeconds: 120)

                for (offset, step) in remainingSteps.enumerated() {
                    let globalIdx = startIndex + offset
                    onProgress?(MCBuildProgressEvent(
                        stepIndex: globalIdx + 1,
                        totalSteps: coverfile.steps.count,
                        instruction: Self.redactedInstructionText(for: step.instruction),
                        cached: false
                    ))

                    switch step.instruction {
                    case .from, .device, .resources, .label, .entrypointApp:
                        break
                    case let .caTrust(relPath):
                        let snap = try Self.verifiedContextSnapshot(
                            relPath,
                            expected: contextSnapshots[relPath],
                            in: contextDirectory
                        )
                        let pemData = try POSIXFileIO.readRegularFileNoFollow(
                            at: snap,
                            maxBytes: MCHTTPVPhoneDaemonClient.maxCAPEMBytes
                        )
                        try Self.verifySnapshotDigest(
                            data: pemData,
                            expected: contextSnapshots[relPath]?.digest,
                            path: relPath
                        )
                        try await daemon.installCA(pemData: pemData, admin: false)
                    case let .ipa(relPath):
                        let ipaURL = try Self.verifiedContextSnapshot(
                            relPath,
                            expected: contextSnapshots[relPath],
                            in: contextDirectory
                        )
                        let expectedDigest = contextSnapshots[relPath]?.digest
                        let prepared: MCPreparedIPA = try await withCheckedThrowingContinuation { cont in
                            Self.buildIOQueue.async {
                                do {
                                    try Self.verifyFileDigestNoFollow(
                                        at: ipaURL,
                                        expected: expectedDigest,
                                        path: relPath
                                    )
                                    let prep = try MCIPASliceNormalizer.prepareInstallableIPA(from: ipaURL)
                                    cont.resume(returning: prep)
                                } catch {
                                    cont.resume(throwing: error)
                                }
                            }
                        }
                        defer { prepared.cleanup() }
                        _ = try await daemon.appInstall(localIPAURL: prepared.url)
                    case let .copy(srcRel, guestDst):
                        let srcURL = try Self.verifiedContextSnapshot(
                            srcRel,
                            expected: contextSnapshots[srcRel],
                            in: contextDirectory
                        )
                        try Self.verifyFileDigestNoFollow(
                            at: srcURL,
                            expected: contextSnapshots[srcRel]?.digest,
                            path: srcRel
                        )
                        try await daemon.uploadFile(localURL: srcURL, guestPath: guestDst)
                    case let .setting(domain, key, value):
                        _ = try await daemon.settingSet(
                            domain: domain,
                            key: key,
                            value: .string(value),
                            type: nil
                        )
                    case let .run(command):
                        _ = try await MCGuestCommandRouter.runShellString(
                            command,
                            socketPath: driver.socketPath(forVMNamed: tempVMName),
                            socketClient: driver.socketClient(),
                            daemon: daemon
                        )
                    }
                }

                try await driver.stopVM(vmName: tempVMName)
                buildVMStopped = true
            } else {
                for (offset, step) in remainingSteps.enumerated() {
                    onProgress?(MCBuildProgressEvent(
                        stepIndex: startIndex + offset + 1,
                        totalSteps: coverfile.steps.count,
                        instruction: Self.redactedInstructionText(for: step.instruction),
                        cached: false
                    ))
                }
            }

            let imageID = finalDigest
            let imageVMDirName = "img-\(String(imageID.prefix(12)))"
            let finalVMPath = driver.machinesDirectoryURL
                .appendingPathComponent(imageVMDirName, isDirectory: true)
            let tempVMPath = driver.machinesDirectoryURL
                .appendingPathComponent(tempVMName, isDirectory: true)

            try stripVolatileArtifacts(inVMDirectory: tempVMPath)
            let fm = FileManager.default
            if fm.fileExists(atPath: tempVMPath.path) {
                try replaceDirectoryAtomically(at: finalVMPath, with: tempVMPath, fileManager: fm)
            }

            var mergedLabels = currentImage.labels
            for (k, v) in coverfile.labels {
                mergedLabels[k] = v
            }

            let newImage = MCImageRecord(
                id: imageID,
                references: [normalizedTag],
                baseSpec: baseImage.baseSpec,
                deviceModel: buildDevice,
                vmDirName: imageVMDirName,
                parentImageID: currentImage.id,
                layerDigest: finalDigest,
                labels: mergedLabels,
                entrypointApp: coverfile.entrypointApp ?? currentImage.entrypointApp,
                defaultCPU: buildCPU,
                defaultMemoryMB: buildMemory,
                defaultDiskGB: buildDisk,
                createdAt: Date()
            )
            try store.saveImage(newImage)
            try store.recordBuildCache(layerDigest: finalDigest, imageID: imageID)
            return newImage
        } catch {
            await cleanupTempBuildVM()
            throw error
        }
    }

    private func replaceDirectoryAtomically(
        at finalURL: URL,
        with stagedURL: URL,
        fileManager: FileManager
    ) throws {
        guard fileManager.fileExists(atPath: finalURL.path) else {
            try fileManager.moveItem(at: stagedURL, to: finalURL)
            return
        }
        let backupURL = finalURL.deletingLastPathComponent()
            .appendingPathComponent(".\(finalURL.lastPathComponent).bak-\(UUID().uuidString)", isDirectory: true)
        try fileManager.moveItem(at: finalURL, to: backupURL)
        do {
            try fileManager.moveItem(at: stagedURL, to: finalURL)
            try? fileManager.removeItem(at: backupURL)
        } catch {
            if !fileManager.fileExists(atPath: finalURL.path) {
                try? fileManager.moveItem(at: backupURL, to: finalURL)
            }
            throw error
        }
    }

    private static let buildIOQueue = DispatchQueue(
        label: "app.makedie.MacOver.MCCoverfileBuilder.io",
        qos: .userInitiated,
        attributes: .concurrent
    )

    private func computeStepDigestAndSnapshots(
        previousDigest: String,
        step: MCCoverfileInstruction,
        contextDirectory: URL,
        snapshots: inout [String: (url: URL, digest: [UInt8])]
    ) throws -> String {
        var hasher = SHA256()
        hasher.update(data: Data(previousDigest.utf8))
        hasher.update(data: Data([0]))
        hasher.update(data: Data(step.canonicalText.utf8))
        hasher.update(data: Data([0]))

        for relPath in step.referencedContextPaths {
            let fileURL = try MCCoverfileParser.resolveContextURL(relativePath: relPath, in: contextDirectory)
            let fileHash = try Self.sha256FileNoFollow(at: fileURL)
            snapshots[relPath] = (fileURL, fileHash)
            hasher.update(data: Data(fileHash))
            hasher.update(data: Data([0]))
        }

        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func sha256FileNoFollow(at url: URL) throws -> [UInt8] {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { _ = Darwin.close(fd) }
        var st = Darwin.stat()
        guard Darwin.fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw MCRuntimeError.unsafeContextPath(url.path)
        }
        var hasher = SHA256()
        try withUnsafeTemporaryAllocation(byteCount: 65_536, alignment: 16) { raw in
            guard let base = raw.baseAddress else { return }
            while true {
                let n = Darwin.read(fd, base, 65_536)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                if n == 0 { break }
                hasher.update(bufferPointer: UnsafeRawBufferPointer(start: base, count: Int(n)))
            }
        }
        return Array(hasher.finalize())
    }

    private static func verifiedContextSnapshot(
        _ relPath: String,
        expected: (url: URL, digest: [UInt8])?,
        in contextDirectory: URL
    ) throws -> URL {
        let resolved = try MCCoverfileParser.resolveContextURL(relativePath: relPath, in: contextDirectory)
        if let expected, resolved != expected.url {
            throw MCRuntimeError.unsafeContextPath(relPath)
        }
        return resolved
    }

    private static func verifySnapshotDigest(data: Data, expected: [UInt8]?, path: String) throws {
        guard let expected else { return }
        let actual = Array(SHA256.hash(data: data))
        guard actual == expected else {
            throw MCRuntimeError.unsafeContextPath("Build input modified during Coverfile build: \(path)")
        }
    }

    private static func verifyFileDigestNoFollow(at url: URL, expected: [UInt8]?, path: String) throws {
        guard let expected else { return }
        let actual = try sha256FileNoFollow(at: url)
        guard actual == expected else {
            throw MCRuntimeError.unsafeContextPath("Build input modified during Coverfile build: \(path)")
        }
    }

    private func waitForDaemonHealth(
        _ daemon: any MCVPhoneDaemonControlling,
        timeoutSeconds: TimeInterval
    ) async throws {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if (try? await daemon.health()) == true,
               (try? await daemon.methodsList()) != nil {
                return
            }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        throw MCRuntimeError.daemonUnavailable("Timed out waiting for vphoned /v1/health during Coverfile build.")
    }

    private func stripVolatileArtifacts(inVMDirectory vmDir: URL) throws {
        let fm = FileManager.default
        let snapshotsDir = vmDir.appendingPathComponent("Snapshots", isDirectory: true)
        if fm.fileExists(atPath: snapshotsDir.path) {
            try fm.removeItem(at: snapshotsDir)
        }
        let sockFile = vmDir.appendingPathComponent("vphone.sock")
        if fm.fileExists(atPath: sockFile.path) {
            try fm.removeItem(at: sockFile)
        }
    }

    private static func redactedInstructionText(for instruction: MCCoverfileInstruction) -> String {
        switch instruction {
        case let .setting(domain, key, _):
            let lower = key.lowercased()
            let sensitiveMarkers = ["token", "secret", "password", "passwd", "key", "auth", "credential"]
            if sensitiveMarkers.contains(where: { lower.contains($0) }) {
                return "SETTING \(domain) \(key) [REDACTED]"
            }
            return instruction.canonicalText
        case .run:
            return redactSecretsInCommand(instruction.canonicalText)
        default:
            return instruction.canonicalText
        }
    }

    private static let compiledSecretRegexes: [(regex: NSRegularExpression, template: String)] = {
        let specs: [(String, String)] = [
            (#"(?i)\b(bearer|basic)\s+[A-Za-z0-9._~+/=-]{8,}"#, "[REDACTED]"),
            (#"(?i)\b(token|password|passwd|secret|api_key|apikey|vphone_api_token)=(?:"[^"]*"|'[^']*'|[^\s"']+)"#,
             "$1=[REDACTED]"),
            (#"\bsk-[A-Za-z0-9_-]{12,}\b"#, "[REDACTED]"),
            (#"\bghp_[A-Za-z0-9_]{12,}\b"#, "[REDACTED]"),
            (#"\bgithub_pat_[A-Za-z0-9_]{16,}\b"#, "[REDACTED]"),
            (#"\bhf_[A-Za-z0-9]{12,}\b"#, "[REDACTED]"),
            (#"\bAKIA[0-9A-Z]{16}\b"#, "[REDACTED]")
        ]
        return specs.compactMap { pattern, template in
            (try? NSRegularExpression(pattern: pattern)).map { ($0, template) }
        }
    }()

    private static func redactSecretsInCommand(_ raw: String) -> String {
        var out = raw
        for (regex, template) in compiledSecretRegexes {
            let range = NSRange(out.startIndex..<out.endIndex, in: out)
            out = regex.stringByReplacingMatches(in: out, range: range, withTemplate: template)
        }
        return out
    }
}
