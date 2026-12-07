//
//  MCCoverfileBuilder.swift
//  MacOverVPhone
//

import CryptoKit
import Foundation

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
        for step in coverfile.steps {
            cumulativeDigest = try computeStepDigest(
                previousDigest: cumulativeDigest,
                step: step.instruction,
                contextDirectory: contextDirectory
            )
            stepDigests.append(cumulativeDigest)
        }

        let finalDigest = cumulativeDigest
        if !noCache, let cachedFinal = try store.cachedImage(forLayerDigest: finalDigest) {
            for (idx, step) in coverfile.steps.enumerated() {
                onProgress?(MCBuildProgressEvent(
                    stepIndex: idx + 1,
                    totalSteps: coverfile.steps.count,
                    instruction: step.instruction.canonicalText,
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
                            instruction: coverfile.steps[cachedIdx].instruction.canonicalText,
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
        let tempTokenID = "build-\(UUID().uuidString.lowercased())"

        func cleanupTempBuildVM() async {
            store.removeRuntimeToken(forContainerID: tempTokenID)
            if !buildVMStopped {
                try? await driver.stopVM(vmName: tempVMName)
                buildVMStopped = true
            }
            try? await driver.deleteVM(vmName: tempVMName)
        }

        do {
            if requiresGuestExecution {
                let port = try allocatePort()
                let token = try generateToken()
                try store.writeRuntimeToken(token, forContainerID: tempTokenID)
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
                        instruction: step.instruction.canonicalText,
                        cached: false
                    ))

                    switch step.instruction {
                    case .from, .device, .resources, .label, .entrypointApp:
                        break
                    case let .caTrust(relPath):
                        let pemURL = try MCCoverfileParser.resolveContextURL(
                            relativePath: relPath,
                            in: contextDirectory
                        )
                        let pemData = try Data(contentsOf: pemURL)
                        try await daemon.installCA(pemData: pemData, admin: false)
                    case let .ipa(relPath):
                        let ipaURL = try MCCoverfileParser.resolveContextURL(
                            relativePath: relPath,
                            in: contextDirectory
                        )
                        let prepared = try MCIPASliceNormalizer.prepareInstallableIPA(from: ipaURL)
                        defer { prepared.cleanup() }
                        _ = try await daemon.appInstall(localIPAURL: prepared.url)
                    case let .copy(srcRel, guestDst):
                        let srcURL = try MCCoverfileParser.resolveContextURL(relativePath: srcRel, in: contextDirectory)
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
                        instruction: step.instruction.canonicalText,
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
            store.removeRuntimeToken(forContainerID: tempTokenID)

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

    private func computeStepDigest(
        previousDigest: String,
        step: MCCoverfileInstruction,
        contextDirectory: URL
    ) throws -> String {
        var hasher = SHA256()
        hasher.update(data: Data(previousDigest.utf8))
        hasher.update(data: Data([0]))
        hasher.update(data: Data(step.canonicalText.utf8))
        hasher.update(data: Data([0]))

        for relPath in step.referencedContextPaths {
            let fileURL = try MCCoverfileParser.resolveContextURL(relativePath: relPath, in: contextDirectory)
            let fileData = try Data(contentsOf: fileURL, options: .mappedIfSafe)
            let fileHash = SHA256.hash(data: fileData)
            hasher.update(data: Data(fileHash))
            hasher.update(data: Data([0]))
        }

        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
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
}
