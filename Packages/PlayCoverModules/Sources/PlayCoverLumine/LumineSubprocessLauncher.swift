import Darwin
import Foundation
import PlayCoverCore
import Synchronization

public enum LumineLaunchError: Error, LocalizedError, Equatable, Sendable {
    case spawnFailed(Int32)
    case cdhashVerificationFailed(expected: String, actual: String?)
    case handshakeTimeout
    case invalidHandshake(String)
    case socketPathTooLong(String)
    case processExitedEarly(Int32)

    public var errorDescription: String? {
        switch self {
        case .spawnFailed(let err):
            return "posix_spawn failed for Lumine server: errno=\(err)."
        case .cdhashVerificationFailed(let expected, let actual):
            return "Suspended child cdhash mismatch: expected \(expected), got \(actual ?? "nil")."
        case .handshakeTimeout:
            return "Timed out waiting for Lumine server ready handshake on stdout."
        case .invalidHandshake(let raw):
            return "Malformed Lumine server ready handshake: \(raw)"
        case .socketPathTooLong(let path):
            return "Unix socket path exceeds sun_path limit: \(path)"
        case .processExitedEarly(let code):
            return "Lumine subprocess exited unexpectedly before ready with code \(code)."
        }
    }
}

private final class OfflineProcessBox: Sendable {
    struct State {
        var reaped = false
        var cancelRequested = false
        var sigtermSent = false
    }

    let state = Mutex(State())
}

private final class CancelFlagBox: Sendable {
    let cancelled = Mutex(false)
}

public final class LumineManagedProcess: @unchecked Sendable {
    public let pid: pid_t
    public let endpoint: LumineEndpoint
    public let bearerToken: String
    public let handshake: LumineHandshakeReady
    private var stdinWriteFD: Int32
    private let cancelBox = CancelFlagBox()
    private let stderrReadFD: Int32
    private let lock = NSLock()
    private var terminated = false
    private var exitCodeValue: Int32?

    private static let stderrIOQueue = DispatchQueue(
        label: "app.makedie.MacOver.LumineManagedStderr",
        qos: .utility,
        attributes: .concurrent
    )

    public var stderrEventsHandler: (@Sendable (LumineStderrEvent) -> Void)?

    fileprivate init(
        pid: pid_t,
        endpoint: LumineEndpoint,
        bearerToken: String,
        handshake: LumineHandshakeReady,
        stdinWriteFD: Int32,
        stderrReadFD: Int32,
        onStderrEvent: (@Sendable (LumineStderrEvent) -> Void)?
    ) {
        self.pid = pid
        self.endpoint = endpoint
        self.bearerToken = bearerToken
        self.handshake = handshake
        self.stdinWriteFD = stdinWriteFD
        self.stderrReadFD = stderrReadFD
        self.stderrEventsHandler = onStderrEvent
        let cancelBox = self.cancelBox
        Self.stderrIOQueue.async {
            Self.drainStderr(fd: stderrReadFD, cancelBox: cancelBox, handler: onStderrEvent)
        }
    }

    deinit {
        stopGracefully(waitSeconds: 0.5)
    }

    private func closeStdinLocked() {
        if stdinWriteFD >= 0 {
            _ = Darwin.close(stdinWriteFD)
            stdinWriteFD = -1
        }
    }

    public var isRunning: Bool {
        lock.withLock {
            if terminated { return false }
            var status: Int32 = 0
            let wpid = waitpid(pid, &status, WNOHANG)
            if wpid == pid {
                terminated = true
                closeStdinLocked()
                exitCodeValue = Self.decodeExitStatus(status, signalFallback: 1)
                return false
            }
            return kill(pid, 0) == 0
        }
    }

    @discardableResult
    public func stopGracefully(waitSeconds: TimeInterval = 2.0) -> Int32 {
        var finalCode: Int32 = 0
        lock.withLock {
            if terminated {
                closeStdinLocked()
                finalCode = exitCodeValue ?? 0
                return
            }
            terminated = true
            // Close stdin write end first so child detects EOF cleanly per ML-ADR-0003.
            closeStdinLocked()
            _ = Darwin.kill(pid, SIGTERM)

            let deadline = Date().addingTimeInterval(max(0.1, waitSeconds))
            var status: Int32 = 0
            var reaped = false
            while Date() < deadline {
                let w = waitpid(pid, &status, WNOHANG)
                if w == pid {
                    reaped = true
                    break
                }
                if w < 0 && errno == ECHILD {
                    reaped = true
                    break
                }
                usleep(20_000)
            }
            if !reaped {
                _ = Darwin.kill(pid, SIGKILL)
                _ = waitpid(pid, &status, 0)
            }
            finalCode = Self.decodeExitStatus(status, signalFallback: 1)
            exitCodeValue = finalCode
        }
        cancelBox.cancelled.withLock { $0 = true }
        return finalCode
    }

    fileprivate static func decodeExitStatus(_ status: Int32, signalFallback: Int32? = nil) -> Int32 {
        // WIFEXITED: (status & 0x7f) == 0
        if (status & 0x7f) == 0 {
            return (status >> 8) & 0xff
        }
        return signalFallback ?? (128 + (status & 0x7f))
    }

    private static func drainStderr(
        fd: Int32,
        cancelBox: CancelFlagBox,
        handler: (@Sendable (LumineStderrEvent) -> Void)?
    ) {
        defer { _ = Darwin.close(fd) }
        let decoder = JSONDecoder()
        var pending = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        let cap = buffer.count
        let maxLineBytes = 64 * 1024
        while !cancelBox.cancelled.withLock({ $0 }) {
            let n = buffer.withUnsafeMutableBytes { raw -> ssize_t in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.read(fd, base, cap)
            }
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            if n == 0 {
                break
            }
            pending.append(buffer, count: Int(n))
            while let nlIdx = pending.firstIndex(of: 0x0A) {
                let lineData = Data(pending[..<nlIdx])
                pending.removeSubrange(...nlIdx)
                if !lineData.isEmpty,
                   lineData.count <= maxLineBytes,
                   let event = try? decoder.decode(LumineStderrEvent.self, from: lineData) {
                    handler?(event)
                }
            }
            if pending.count > maxLineBytes {
                pending.removeAll(keepingCapacity: false)
            }
        }
    }
}

public enum LumineSubprocessLauncher {
    public struct ConvertWeightsOptions: Sendable {
        public let runtimeInfo: LumineRuntimeInstallInfo
        public let sourceDirectoryURL: URL
        public let destinationDirectoryURL: URL
        public let quantProfile: LumineQuantProfile
        public let verifiedSourceManifestURL: URL
        public let modelID: String
        public let deleteSourceShards: Bool
        public let verifyLiveProcessCDHash: Bool

        public init(
            runtimeInfo: LumineRuntimeInstallInfo,
            sourceDirectoryURL: URL,
            destinationDirectoryURL: URL,
            quantProfile: LumineQuantProfile = .auto,
            verifiedSourceManifestURL: URL,
            modelID: String,
            deleteSourceShards: Bool = true,
            verifyLiveProcessCDHash: Bool = true
        ) {
            self.runtimeInfo = runtimeInfo
            self.sourceDirectoryURL = sourceDirectoryURL
            self.destinationDirectoryURL = destinationDirectoryURL
            self.quantProfile = quantProfile
            self.verifiedSourceManifestURL = verifiedSourceManifestURL
            self.modelID = modelID
            self.deleteSourceShards = deleteSourceShards
            self.verifyLiveProcessCDHash = verifyLiveProcessCDHash
        }
    }

    public struct LaunchOptions: Sendable {
        public var runtimeInfo: LumineRuntimeInstallInfo
        public var runtimeRootURL: URL
        public var additionalArguments: [String]
        public var preferUnixSocket: Bool
        public var handshakeTimeoutSeconds: TimeInterval
        public var verifyLiveProcessCDHash: Bool

        public init(
            runtimeInfo: LumineRuntimeInstallInfo,
            runtimeRootURL: URL,
            additionalArguments: [String] = [],
            preferUnixSocket: Bool = true,
            handshakeTimeoutSeconds: TimeInterval = 10.0,
            verifyLiveProcessCDHash: Bool = true
        ) {
            self.runtimeInfo = runtimeInfo
            self.runtimeRootURL = runtimeRootURL
            self.additionalArguments = additionalArguments
            self.preferUnixSocket = preferUnixSocket
            self.handshakeTimeoutSeconds = max(1.0, handshakeTimeoutSeconds)
            self.verifyLiveProcessCDHash = verifyLiveProcessCDHash
        }
    }

    public static func launch(
        options: LaunchOptions,
        onStderrEvent: (@Sendable (LumineStderrEvent) -> Void)? = nil
    ) throws -> LumineManagedProcess {
        let executableURL = options.runtimeInfo.executableURL
        let exePath = executableURL.path
        let bearerToken = POSIXFileIO.randomHexToken(byteCount: 32)
        let hostPID = getpid()

        var socketPath: String?
        if options.preferUnixSocket {
            let runDir = options.runtimeRootURL.appendingPathComponent("run", isDirectory: true)
            try FileManager.default.createDirectory(
                at: runDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let candidate = runDir.appendingPathComponent("l-\(UUID().uuidString.prefix(6)).sock").path
            if candidate.utf8.count <= 103 {
                var st = stat()
                if lstat(candidate, &st) == 0 {
                    guard (st.st_mode & S_IFMT) == S_IFSOCK else {
                        throw LumineLaunchError.invalidHandshake("Existing non-socket at Unix socket path")
                    }
                    _ = Darwin.unlink(candidate)
                }
                socketPath = candidate
            }
        }

        var args: [String] = [
            exePath,
            "--parent-pid", String(hostPID),
            "--idle-reset-secs", "3600"
        ]
        if let socketPath {
            args.append(contentsOf: ["--unix-socket", socketPath])
        } else {
            args.append(contentsOf: ["--port", "0"])
        }
        args.append(contentsOf: options.additionalArguments)

        var stdinPipe: [Int32] = [-1, -1]
        var stdoutPipe: [Int32] = [-1, -1]
        var stderrPipe: [Int32] = [-1, -1]
        guard pipe(&stdinPipe) == 0, pipe(&stdoutPipe) == 0, pipe(&stderrPipe) == 0 else {
            closeIfOpen(stdinPipe)
            closeIfOpen(stdoutPipe)
            closeIfOpen(stderrPipe)
            throw LumineLaunchError.spawnFailed(errno)
        }
        setCloseOnExec(stdinPipe + stdoutPipe + stderrPipe)
        _ = Darwin.fcntl(stdinPipe[1], F_SETNOSIGPIPE, 1)

        let spawnSpec = SuspendedSpawnSpec(
            executablePath: exePath,
            arguments: args,
            environment: buildMinimalEnvironment(includeHuggingFace: true),
            stdinReadFD: stdinPipe[0],
            stdinWriteFDToClose: stdinPipe[1],
            stdoutWriteFD: stdoutPipe[1],
            stdoutReadFDToClose: stdoutPipe[0],
            stderrWriteFD: stderrPipe[1],
            stderrReadFDToClose: stderrPipe[0],
            expectedCDHashHex: options.verifyLiveProcessCDHash ? options.runtimeInfo.cdhashHex : nil
        )
        let childPID: pid_t
        do {
            childPID = try spawnSuspendedAndVerifyCDHash(spawnSpec)
        } catch {
            closeIfOpen(stdinPipe)
            closeIfOpen(stdoutPipe)
            closeIfOpen(stderrPipe)
            throw error
        }

        // Parent closes child-side pipe ends immediately.
        _ = Darwin.close(stdinPipe[0])
        _ = Darwin.close(stdoutPipe[1])
        _ = Darwin.close(stderrPipe[1])

        // Inject Bearer token on stdin line 1 ONLY (kept open for lifetime of child).
        let tokenLineData = Data((bearerToken + "\n").utf8)
        let writeOK = (try? POSIXFileIO.writeAll(fd: stdinPipe[1], data: tokenLineData)) != nil
        guard writeOK else {
            terminateAndReap(pid: childPID)
            _ = Darwin.close(stdinPipe[1])
            _ = Darwin.close(stdoutPipe[0])
            _ = Darwin.close(stderrPipe[0])
            throw LumineLaunchError.processExitedEarly(1)
        }

        // Read single-line JSON ready handshake from stdout.
        let handshake: LumineHandshakeReady
        do {
            let lineData = try readSingleLineWithTimeout(
                fd: stdoutPipe[0],
                timeoutSeconds: options.handshakeTimeoutSeconds
            )
            let decoded = try JSONDecoder().decode(LumineHandshakeReady.self, from: lineData)
            guard decoded.isValid else {
                let raw = String(data: lineData, encoding: .utf8) ?? "<binary>"
                throw LumineLaunchError.invalidHandshake(raw)
            }
            handshake = decoded
        } catch {
            terminateAndReap(pid: childPID)
            _ = Darwin.close(stdinPipe[1])
            _ = Darwin.close(stdoutPipe[0])
            _ = Darwin.close(stderrPipe[0])
            throw error
        }

        _ = Darwin.close(stdoutPipe[0])

        let endpoint: LumineEndpoint
        if let unixSock = handshake.unixSocket {
            if let expectedSocket = socketPath, unixSock != expectedSocket {
                terminateAndReap(pid: childPID)
                _ = Darwin.close(stdinPipe[1])
                _ = Darwin.close(stderrPipe[0])
                throw LumineLaunchError.invalidHandshake("Handshake socket path mismatch")
            }
            endpoint = LumineEndpoint(
                id: "local-\(options.runtimeInfo.version)",
                displayName: "Local Lumine (\(options.runtimeInfo.version))",
                kind: .local,
                transport: .unixSocket(unixSock),
                allowInsecureLANHTTP: false
            )
        } else if let port = handshake.port,
                  let url = URL(string: "http://127.0.0.1:\(port)") {
            endpoint = LumineEndpoint(
                id: "local-\(options.runtimeInfo.version)",
                displayName: "Local Lumine (\(options.runtimeInfo.version))",
                kind: .local,
                transport: .http(url),
                allowInsecureLANHTTP: false
            )
        } else {
            terminateAndReap(pid: childPID)
            _ = Darwin.close(stdinPipe[1])
            _ = Darwin.close(stderrPipe[0])
            throw LumineLaunchError.invalidHandshake("Neither unixSocket nor port present")
        }

        return LumineManagedProcess(
            pid: childPID,
            endpoint: endpoint,
            bearerToken: bearerToken,
            handshake: handshake,
            stdinWriteFD: stdinPipe[1],
            stderrReadFD: stderrPipe[0],
            onStderrEvent: onStderrEvent
        )
    }

    public static func recommendQuant(
        runtimeInfo: LumineRuntimeInstallInfo,
        verifyLiveProcessCDHash: Bool = true,
        timeoutSeconds: TimeInterval = 15.0
    ) async throws -> LumineQuantRecommendation {
        let exePath = runtimeInfo.executableURL.path
        let result = try await runOfflineCLI(
            executablePath: exePath,
            arguments: [exePath, "--recommend-quant"],
            expectedCDHash: verifyLiveProcessCDHash ? runtimeInfo.cdhashHex : nil,
            timeoutSeconds: timeoutSeconds,
            onStderrEvent: nil
        )
        guard result.exitCode == 0 else {
            let detail = result.lastErrorDetail.isEmpty ? result.stderrText : result.lastErrorDetail
            throw LumineWeightManagerError.subprocessFailed(
                command: "--recommend-quant",
                exitCode: result.exitCode,
                detail: detail
            )
        }
        guard let line = lastNonEmptyLine(in: result.stdoutData),
              let recommendation = try? JSONDecoder().decode(LumineQuantRecommendation.self, from: line),
              recommendation.zeroDerivativeDistribution,
              !recommendation.supportedQuants.isEmpty else {
            let raw = String(data: result.stdoutData, encoding: .utf8) ?? "<binary>"
            throw LumineWeightManagerError.invalidSubprocessOutput(
                command: "--recommend-quant",
                detail: raw.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
        return recommendation
    }

    public static func convertWeights(
        options: ConvertWeightsOptions,
        onProgressEvent: (@Sendable (LumineStderrEvent) -> Void)? = nil
    ) async throws -> LumineWeightConversionSummary {
        try validateNonOverlappingDirectories(
            source: options.sourceDirectoryURL,
            destination: options.destinationDirectoryURL
        )

        let exePath = options.runtimeInfo.executableURL.path
        var args = [
            exePath,
            "--convert-weights",
            "--src", options.sourceDirectoryURL.path,
            "--dst", options.destinationDirectoryURL.path,
            "--quant", options.quantProfile.rawValue,
            "--verify-source-manifest", options.verifiedSourceManifestURL.path,
            "--model-id", options.modelID
        ]
        if options.deleteSourceShards {
            args.append("--delete-source-shards")
        }

        let result = try await runOfflineCLI(
            executablePath: exePath,
            arguments: args,
            expectedCDHash: options.verifyLiveProcessCDHash ? options.runtimeInfo.cdhashHex : nil,
            timeoutSeconds: nil,
            onStderrEvent: onProgressEvent
        )
        guard result.exitCode == 0 else {
            let detail = result.lastErrorDetail.isEmpty ? result.stderrText : result.lastErrorDetail
            throw LumineWeightManagerError.subprocessFailed(
                command: "--convert-weights",
                exitCode: result.exitCode,
                detail: detail
            )
        }
        guard let line = lastNonEmptyLine(in: result.stdoutData),
              let summary = try? JSONDecoder().decode(LumineWeightConversionSummary.self, from: line),
              summary.verifiedFileCount >= 1,
              FileManager.default.fileExists(atPath: summary.weightsSha256Path) else {
            let raw = String(data: result.stdoutData, encoding: .utf8) ?? "<binary>"
            throw LumineWeightManagerError.invalidSubprocessOutput(
                command: "--convert-weights",
                detail: raw.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
        return summary
    }

    private struct SuspendedSpawnSpec {
        let executablePath: String
        let arguments: [String]
        let environment: [String]
        let stdinReadFD: Int32
        let stdinWriteFDToClose: Int32
        let stdoutWriteFD: Int32
        let stdoutReadFDToClose: Int32
        let stderrWriteFD: Int32
        let stderrReadFDToClose: Int32
        let expectedCDHashHex: String?
    }

    private struct OfflineCLIResult {
        let exitCode: Int32
        let stdoutData: Data
        let stderrText: String
        let lastErrorDetail: String
    }

    private static func spawnSuspendedAndVerifyCDHash(_ spec: SuspendedSpawnSpec) throws -> pid_t {
        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }

        if spec.stdinReadFD >= 0 {
            posix_spawn_file_actions_adddup2(&fileActions, spec.stdinReadFD, STDIN_FILENO)
            if spec.stdinWriteFDToClose >= 0 {
                posix_spawn_file_actions_addclose(&fileActions, spec.stdinWriteFDToClose)
            }
        } else {
            posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        }
        posix_spawn_file_actions_adddup2(&fileActions, spec.stdoutWriteFD, STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, spec.stderrWriteFD, STDERR_FILENO)
        if spec.stdoutReadFDToClose >= 0 {
            posix_spawn_file_actions_addclose(&fileActions, spec.stdoutReadFDToClose)
        }
        if spec.stderrReadFDToClose >= 0 {
            posix_spawn_file_actions_addclose(&fileActions, spec.stderrReadFDToClose)
        }

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(
            &attr,
            Int16(POSIX_SPAWN_START_SUSPENDED | POSIX_SPAWN_CLOEXEC_DEFAULT)
        )

        let cArgs = spec.arguments.map { strdup($0) }
        defer { cArgs.forEach { if let p = $0 { free(p) } } }
        var argv = cArgs
        argv.append(nil)

        let cEnv = spec.environment.map { strdup($0) }
        defer { cEnv.forEach { if let p = $0 { free(p) } } }
        var envp = cEnv
        envp.append(nil)

        var childPID: pid_t = 0
        let spawnRC = spec.executablePath.withCString { cPath in
            argv.withUnsafeMutableBufferPointer { argvBuf in
                envp.withUnsafeMutableBufferPointer { envBuf in
                    posix_spawn(
                        &childPID,
                        cPath,
                        &fileActions,
                        &attr,
                        argvBuf.baseAddress,
                        envBuf.baseAddress
                    )
                }
            }
        }

        guard spawnRC == 0, childPID > 0 else {
            throw LumineLaunchError.spawnFailed(spawnRC)
        }

        if let expectedCDHash = spec.expectedCDHashHex {
            let liveCDHash = LumineRuntimeVerifier.inspectRunningProcessCDHash(pid: childPID)
            if liveCDHash != expectedCDHash {
                terminateAndReap(pid: childPID)
                throw LumineLaunchError.cdhashVerificationFailed(
                    expected: expectedCDHash,
                    actual: liveCDHash
                )
            }
        }

        // CDHash verified while suspended -> resume child with SIGCONT.
        _ = Darwin.kill(childPID, SIGCONT)
        return childPID
    }

    private static let offlineIOQueue = DispatchQueue(
        label: "app.makedie.MacOver.LumineOfflineCLI",
        qos: .utility,
        attributes: .concurrent
    )
    private static let maxOfflineStdoutBytes = 4 * 1024 * 1024
    private static let maxOfflineStderrLineBytes = 64 * 1024

    private static func runOfflineCLI(
        executablePath: String,
        arguments: [String],
        expectedCDHash: String?,
        timeoutSeconds: TimeInterval?,
        onStderrEvent: (@Sendable (LumineStderrEvent) -> Void)?
    ) async throws -> OfflineCLIResult {
        var stdoutPipe: [Int32] = [-1, -1]
        var stderrPipe: [Int32] = [-1, -1]
        guard pipe(&stdoutPipe) == 0, pipe(&stderrPipe) == 0 else {
            closeIfOpen(stdoutPipe)
            closeIfOpen(stderrPipe)
            throw LumineLaunchError.spawnFailed(errno)
        }
        setCloseOnExec(stdoutPipe + stderrPipe)

        let spec = SuspendedSpawnSpec(
            executablePath: executablePath,
            arguments: arguments,
            environment: buildMinimalEnvironment(includeHuggingFace: false),
            stdinReadFD: -1,
            stdinWriteFDToClose: -1,
            stdoutWriteFD: stdoutPipe[1],
            stdoutReadFDToClose: stdoutPipe[0],
            stderrWriteFD: stderrPipe[1],
            stderrReadFDToClose: stderrPipe[0],
            expectedCDHashHex: expectedCDHash
        )
        let childPID: pid_t
        do {
            childPID = try spawnSuspendedAndVerifyCDHash(spec)
        } catch {
            closeIfOpen(stdoutPipe)
            closeIfOpen(stderrPipe)
            throw error
        }

        _ = Darwin.close(stdoutPipe[1])
        _ = Darwin.close(stderrPipe[1])

        let stdoutFD = stdoutPipe[0]
        let stderrFD = stderrPipe[0]
        let procBox = OfflineProcessBox()

        async let stdoutData: Data = withCheckedContinuation { continuation in
            offlineIOQueue.async {
                defer { _ = Darwin.close(stdoutFD) }
                continuation.resume(returning: readAllBytes(fd: stdoutFD, maxBytes: maxOfflineStdoutBytes))
            }
        }
        async let stderrSummary: (String, String) = withCheckedContinuation { continuation in
            offlineIOQueue.async {
                defer { _ = Darwin.close(stderrFD) }
                continuation.resume(returning: streamJSONLines(fd: stderrFD, onEvent: onStderrEvent))
            }
        }

        let terminateOnExit: @Sendable () -> Void = {
            procBox.state.withLock { state in
                state.cancelRequested = true
                if !state.reaped && !state.sigtermSent {
                    state.sigtermSent = true
                    _ = Darwin.kill(childPID, SIGTERM)
                }
            }
        }

        do {
            let exitCode = try await withTaskCancellationHandler {
                try await waitForChildExit(pid: childPID, timeoutSeconds: timeoutSeconds, procBox: procBox)
            } onCancel: {
                terminateOnExit()
            }

            let outData = await stdoutData
            let (stderrText, lastErrorDetail) = await stderrSummary
            if Task.isCancelled {
                throw CancellationError()
            }
            return OfflineCLIResult(
                exitCode: exitCode,
                stdoutData: outData,
                stderrText: stderrText,
                lastErrorDetail: lastErrorDetail
            )
        } catch {
            terminateOnExit()
            _ = await (stdoutData, stderrSummary)
            throw error
        }
    }

    private static func waitForChildExit(
        pid: pid_t,
        timeoutSeconds: TimeInterval?,
        procBox: OfflineProcessBox
    ) async throws -> Int32 {
        try await withCheckedThrowingContinuation { continuation in
            offlineIOQueue.async {
                let deadline = timeoutSeconds.map { Date().addingTimeInterval(max(0.5, $0)) }
                var killDeadline: Date?

                while true {
                    let now = Date()
                    let poll = procBox.state.withLock { state -> (
                        reaped: Bool, status: Int32, echild: Bool, cancelled: Bool, timedOut: Bool
                    ) in
                        var status: Int32 = 0
                        let rc = waitpid(pid, &status, WNOHANG)
                        if rc == pid || (rc < 0 && errno == ECHILD) {
                            state.reaped = true
                            return (true, status, rc < 0, state.cancelRequested, false)
                        }
                        let isCancelled = state.cancelRequested
                        let pastDeadline = deadline.map { now >= $0 } ?? false
                        let isTimedOut = !isCancelled && pastDeadline
                        if (isCancelled || isTimedOut) && !state.sigtermSent {
                            state.sigtermSent = true
                            _ = Darwin.kill(pid, SIGTERM)
                        }
                        return (false, 0, false, isCancelled, isTimedOut)
                    }

                    if poll.reaped {
                        if poll.cancelled {
                            continuation.resume(throwing: CancellationError())
                        } else {
                            let code = poll.echild ? 0 : LumineManagedProcess.decodeExitStatus(poll.status)
                            continuation.resume(returning: code)
                        }
                        return
                    }
                    if poll.cancelled || poll.timedOut {
                        if killDeadline == nil {
                            killDeadline = Date().addingTimeInterval(poll.cancelled ? 1.5 : 0.5)
                        } else if let kd = killDeadline, Date() >= kd {
                            procBox.state.withLock { state in
                                if !state.reaped {
                                    _ = Darwin.kill(pid, SIGKILL)
                                    var st: Int32 = 0
                                    _ = waitpid(pid, &st, 0)
                                    state.reaped = true
                                }
                            }
                            continuation.resume(
                                throwing: poll.cancelled ? CancellationError() : LumineLaunchError.handshakeTimeout
                            )
                            return
                        }
                    }
                    usleep(25_000)
                }
            }
        }
    }

    private static func streamJSONLines(
        fd: Int32,
        onEvent: (@Sendable (LumineStderrEvent) -> Void)?
    ) -> (rawText: String, lastErrorDetail: String) {
        let decoder = JSONDecoder()
        var pending = Data()
        var rawLines: [String] = []
        var lastError = ""
        var buffer = [UInt8](repeating: 0, count: 4096)
        let cap = buffer.count

        func processLine(_ lineData: Data) {
            guard !lineData.isEmpty, lineData.count <= maxOfflineStderrLineBytes else { return }
            if let text = String(data: lineData, encoding: .utf8) {
                rawLines.append(text)
            }
            if let event = try? decoder.decode(LumineStderrEvent.self, from: lineData) {
                if event.level == "error" || event.event == "error" {
                    let msg = event.message ?? ""
                    let detail = event.detail ?? ""
                    if !msg.isEmpty {
                        lastError = msg
                    } else if !detail.isEmpty {
                        lastError = detail
                    }
                }
                onEvent?(event)
            }
        }

        while true {
            let n = buffer.withUnsafeMutableBytes { raw -> ssize_t in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.read(fd, base, cap)
            }
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            if n == 0 { break }
            pending.append(buffer, count: Int(n))
            while let nlIdx = pending.firstIndex(of: 0x0A) {
                let lineData = Data(pending[..<nlIdx])
                pending.removeSubrange(...nlIdx)
                processLine(lineData)
            }
            if pending.count > maxOfflineStderrLineBytes {
                pending.removeAll(keepingCapacity: false)
            }
        }
        processLine(pending)
        let joined = rawLines.suffix(16).joined(separator: "\n")
        return (joined, lastError)
    }

    private static func readAllBytes(fd: Int32, maxBytes: Int) -> Data {
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        let cap = buffer.count
        while true {
            let n = buffer.withUnsafeMutableBytes { raw -> ssize_t in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.read(fd, base, cap)
            }
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            if n == 0 { break }
            let remaining = maxBytes - result.count
            if remaining > 0 {
                result.append(buffer, count: min(Int(n), remaining))
            }
        }
        return result
    }

    private static func lastNonEmptyLine(in data: Data) -> Data? {
        let lines = data.split(separator: 0x0A, omittingEmptySubsequences: true)
        for sub in lines.reversed() {
            let trimmed = String(data: Data(sub), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let trimmed, !trimmed.isEmpty {
                return Data(trimmed.utf8)
            }
        }
        return nil
    }

    private static func terminateAndReap(pid: pid_t) {
        _ = Darwin.kill(pid, SIGKILL)
        var status: Int32 = 0
        _ = waitpid(pid, &status, 0)
    }

    private static func validateNonOverlappingDirectories(source: URL, destination: URL) throws {
        let srcPath = source.standardizedFileURL.path
        let dstPath = destination.standardizedFileURL.path
        if srcPath == dstPath {
            throw LumineWeightManagerError.subprocessFailed(
                command: "--convert-weights",
                exitCode: 2,
                detail: "Source and destination directories must differ"
            )
        }
        let srcPrefix = srcPath.hasSuffix("/") ? srcPath : srcPath + "/"
        let dstPrefix = dstPath.hasSuffix("/") ? dstPath : dstPath + "/"
        if dstPath.hasPrefix(srcPrefix) || srcPath.hasPrefix(dstPrefix) {
            throw LumineWeightManagerError.subprocessFailed(
                command: "--convert-weights",
                exitCode: 2,
                detail: "Source and destination directories must not overlap"
            )
        }
    }

    private static func buildMinimalEnvironment(includeHuggingFace: Bool) -> [String] {
        var allowKeys = ["HOME", "TMPDIR", "PATH"]
        if includeHuggingFace {
            allowKeys.append(contentsOf: ["HF_HOME", "HF_ENDPOINT"])
        }
        let current = ProcessInfo.processInfo.environment
        return allowKeys.compactMap { key in
            current[key].map { "\(key)=\($0)" }
        }
    }

    private static func readSingleLineWithTimeout(fd: Int32, timeoutSeconds: TimeInterval) throws -> Data {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        var lineData = Data()
        var byte: UInt8 = 0

        while Date() < deadline {
            let remainingMs = max(50, Int32(deadline.timeIntervalSinceNow * 1000))
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let pollRC = Darwin.poll(&pfd, 1, remainingMs)
            if pollRC == 0 {
                throw LumineLaunchError.handshakeTimeout
            }
            if pollRC < 0 {
                if errno == EINTR { continue }
                throw LumineLaunchError.processExitedEarly(1)
            }

            let n = Darwin.read(fd, &byte, 1)
            if n < 0 {
                if errno == EINTR { continue }
                throw LumineLaunchError.processExitedEarly(1)
            }
            if n == 0 {
                throw LumineLaunchError.processExitedEarly(1)
            }
            if byte == 0x0A {
                return lineData
            }
            if byte != 0x0D {
                lineData.append(byte)
            }
            if lineData.count > 16_384 {
                throw LumineLaunchError.invalidHandshake("Handshake line exceeded 16 KB")
            }
        }
        throw LumineLaunchError.handshakeTimeout
    }

    private static func setCloseOnExec(_ fds: [Int32]) {
        for fd in fds where fd >= 0 {
            _ = Darwin.fcntl(fd, F_SETFD, FD_CLOEXEC)
        }
    }

    private static func closeIfOpen(_ pipeFDs: [Int32]) {
        for fd in pipeFDs where fd >= 0 {
            _ = Darwin.close(fd)
        }
    }
}
