import Darwin
import Foundation
import Security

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

public final class LumineRestartBackoffTracker: @unchecked Sendable {
    public let maxRestartsInWindow: Int
    public let windowSeconds: TimeInterval
    private var restartTimestamps: [Date] = []
    private let lock = NSLock()

    public init(maxRestartsInWindow: Int = 3, windowSeconds: TimeInterval = 300) {
        self.maxRestartsInWindow = max(1, maxRestartsInWindow)
        self.windowSeconds = max(1, windowSeconds)
    }

    public func nextRestartDelay(for exitCode: LumineExitCode, now: Date = Date()) -> TimeInterval? {
        guard exitCode.isRetryable else { return nil }
        return lock.withLock {
            restartTimestamps.removeAll { now.timeIntervalSince($0) > windowSeconds }
            guard restartTimestamps.count < maxRestartsInWindow else {
                return nil
            }
            let attempt = restartTimestamps.count
            restartTimestamps.append(now)
            // Exponential backoff: 0.5s, 1.5s, 4.5s
            return 0.5 * pow(3.0, Double(attempt))
        }
    }

    public func reset() {
        lock.withLock { restartTimestamps.removeAll() }
    }
}

public final class LumineManagedProcess: @unchecked Sendable {
    public let pid: pid_t
    public let endpoint: LumineEndpoint
    public let bearerToken: String
    public let handshake: LumineHandshakeReady
    private let stdinWriteFD: Int32
    private let stderrReadFD: Int32
    private let stderrTask: Task<Void, Never>
    private let lock = NSLock()
    private var terminated = false
    private var exitCodeValue: Int32?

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
        let stderrFD = stderrReadFD
        self.stderrTask = Task.detached(priority: .utility) {
            Self.drainStderr(fd: stderrFD, handler: onStderrEvent)
        }
    }

    deinit {
        stopGracefully(waitSeconds: 0.5)
    }

    public var isRunning: Bool {
        lock.withLock {
            if terminated { return false }
            var status: Int32 = 0
            let wpid = waitpid(pid, &status, WNOHANG)
            if wpid == pid {
                terminated = true
                exitCodeValue = Self.decodeExitStatus(status)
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
                finalCode = exitCodeValue ?? 0
                return
            }
            terminated = true
            // Close stdin write end first so child detects EOF cleanly per ML-ADR-0003.
            _ = Darwin.close(stdinWriteFD)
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
            finalCode = Self.decodeExitStatus(status)
            exitCodeValue = finalCode
            _ = Darwin.close(stderrReadFD)
        }
        stderrTask.cancel()
        return finalCode
    }

    private static func decodeExitStatus(_ status: Int32) -> Int32 {
        // WIFEXITED: (status & 0x7f) == 0
        if (status & 0x7f) == 0 {
            return (status >> 8) & 0xff
        }
        return 1
    }

    private static func drainStderr(fd: Int32, handler: (@Sendable (LumineStderrEvent) -> Void)?) {
        let decoder = JSONDecoder()
        var pending = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        let cap = buffer.count
        while !Task.isCancelled {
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
                   let event = try? decoder.decode(LumineStderrEvent.self, from: lineData) {
                    handler?(event)
                }
            }
        }
    }
}

public enum LumineSubprocessLauncher {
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
        let exePath = options.runtimeInfo.executableURL.path
        let bearerToken = generateRandomHexToken(byteCount: 32)
        let hostPID = getpid()

        var socketPath: String?
        if options.preferUnixSocket {
            let runDir = options.runtimeRootURL.appendingPathComponent("run", isDirectory: true)
            try FileManager.default.createDirectory(
                at: runDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let candidate = runDir.appendingPathComponent("lumine-\(UUID().uuidString.prefix(8)).sock").path
            if candidate.utf8.count <= 103 {
                _ = Darwin.unlink(candidate)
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
            args.append(contentsOf: ["--host", "127.0.0.1", "--port", "0"])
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

        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }

        posix_spawn_file_actions_adddup2(&fileActions, stdinPipe[0], STDIN_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, stdoutPipe[1], STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, stderrPipe[1], STDERR_FILENO)
        posix_spawn_file_actions_addclose(&fileActions, stdinPipe[1])
        posix_spawn_file_actions_addclose(&fileActions, stdoutPipe[0])
        posix_spawn_file_actions_addclose(&fileActions, stderrPipe[0])

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_START_SUSPENDED))

        let cArgs = args.map { strdup($0) }
        defer { cArgs.forEach { if let p = $0 { free(p) } } }
        var argv = cArgs
        argv.append(nil)

        let minimalEnv = buildMinimalEnvironment()
        let cEnv = minimalEnv.map { strdup($0) }
        defer { cEnv.forEach { if let p = $0 { free(p) } } }
        var envp = cEnv
        envp.append(nil)

        var childPID: pid_t = 0
        let spawnRC = exePath.withCString { cPath in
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

        // Parent closes child-side pipe ends immediately.
        _ = Darwin.close(stdinPipe[0])
        _ = Darwin.close(stdoutPipe[1])
        _ = Darwin.close(stderrPipe[1])

        guard spawnRC == 0, childPID > 0 else {
            _ = Darwin.close(stdinPipe[1])
            _ = Darwin.close(stdoutPipe[0])
            _ = Darwin.close(stderrPipe[0])
            throw LumineLaunchError.spawnFailed(spawnRC)
        }

        if options.verifyLiveProcessCDHash {
            let liveCDHash = LumineRuntimeVerifier.inspectRunningProcessCDHash(pid: childPID)
            if liveCDHash != options.runtimeInfo.cdhashHex {
                _ = Darwin.kill(childPID, SIGKILL)
                var status: Int32 = 0
                _ = waitpid(childPID, &status, 0)
                _ = Darwin.close(stdinPipe[1])
                _ = Darwin.close(stdoutPipe[0])
                _ = Darwin.close(stderrPipe[0])
                throw LumineLaunchError.cdhashVerificationFailed(
                    expected: options.runtimeInfo.cdhashHex,
                    actual: liveCDHash
                )
            }
        }

        // CDHash verified while suspended -> resume child with SIGCONT.
        _ = Darwin.kill(childPID, SIGCONT)

        // Inject Bearer token on stdin line 1 ONLY (kept open for lifetime of child).
        let tokenLineData = Data((bearerToken + "\n").utf8)
        let writeOK = writeTokenLine(fd: stdinPipe[1], data: tokenLineData)
        guard writeOK else {
            _ = Darwin.kill(childPID, SIGKILL)
            var status: Int32 = 0
            _ = waitpid(childPID, &status, 0)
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
            _ = Darwin.kill(childPID, SIGKILL)
            var status: Int32 = 0
            _ = waitpid(childPID, &status, 0)
            _ = Darwin.close(stdinPipe[1])
            _ = Darwin.close(stdoutPipe[0])
            _ = Darwin.close(stderrPipe[0])
            throw error
        }

        _ = Darwin.close(stdoutPipe[0])

        let endpoint: LumineEndpoint
        if let unixSock = handshake.unixSocket {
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
            _ = Darwin.kill(childPID, SIGKILL)
            var status: Int32 = 0
            _ = waitpid(childPID, &status, 0)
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

    private static func generateRandomHexToken(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        _ = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func buildMinimalEnvironment() -> [String] {
        var env: [String] = []
        let allowKeys = ["HOME", "TMPDIR", "PATH", "HF_HOME", "HF_ENDPOINT"]
        let current = ProcessInfo.processInfo.environment
        for key in allowKeys {
            if let value = current[key] {
                env.append("\(key)=\(value)")
            }
        }
        return env
    }

    private static func writeTokenLine(fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return false }
            var written = 0
            while written < data.count {
                let n = Darwin.write(fd, base.advanced(by: written), data.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                written += Int(n)
            }
            return true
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

    private static func closeIfOpen(_ pipeFDs: [Int32]) {
        for fd in pipeFDs where fd >= 0 {
            _ = Darwin.close(fd)
        }
    }
}
