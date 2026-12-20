//
//  Shell.swift
//  PlayCover
//

import AppKit
import CoreFoundation
import CryptoKit
import Darwin
import Foundation
import MachO
import Security
import Synchronization

private func decodeLossyUTF8(_ data: Data) -> String {
    if let utf8 = String(data: data, encoding: .utf8) {
        return utf8
    }
    var decoder = UTF8()
    var iter = data.makeIterator()
    var scalars = String.UnicodeScalarView()
    scalars.reserveCapacity(data.count)
    loop: while true {
        switch decoder.decode(&iter) {
        case .scalarValue(let scalar):
            scalars.append(scalar)
        case .emptyInput:
            break loop
        case .error:
            scalars.append("\u{FFFD}")
        }
    }
    return String(scalars)
}

public class Shell {
    public init() {}

    public struct BoundedCommandResult: Sendable {
        public let exitCode: Int32
        public let stdout: String
        public let stderr: String
        public let timedOut: Bool

        public init(exitCode: Int32, stdout: String, stderr: String, timedOut: Bool = false) {
            self.exitCode = exitCode
            self.stdout = stdout
            self.stderr = stderr
            self.timedOut = timedOut
        }
    }

    private static let baselineSafeEnvKeys: Set<String> = [
        "HOME", "USER", "LOGNAME", "TMPDIR", "PATH",
        "LANG", "LC_ALL", "LC_CTYPE", "TERM", "SHELL",
        "XPC_FLAGS", "XPC_SERVICE_NAME", "__CF_USER_TEXT_ENCODING"
    ]

    private static let proxySafeEnvKeys: Set<String> = [
        "HTTP_PROXY", "http_proxy", "HTTPS_PROXY", "https_proxy",
        "ALL_PROXY", "all_proxy", "NO_PROXY", "no_proxy",
        "SSL_CERT_FILE", "SSL_CERT_DIR", "CURL_CA_BUNDLE"
    ]

    public static func sanitizedBaseEnvironment(
        from source: [String: String] = ProcessInfo.processInfo.environment,
        preserveProxy: Bool = false
    ) -> [String: String] {
        var result: [String: String] = [:]
        for (key, value) in source {
            if baselineSafeEnvKeys.contains(key)
                || (preserveProxy && proxySafeEnvKeys.contains(key)) {
                result[key] = value
            }
        }
        return result
    }

    private static func isSensitiveEnvKey(_ key: String) -> Bool {
        let upperKey = key.uppercased()
        return upperKey == "MACOVER_AUTOMATION_TOKEN"
            || upperKey.contains("TOKEN")
            || upperKey.contains("SECRET")
            || upperKey.contains("KEY")
            || upperKey.contains("PASS")
            || upperKey.contains("CREDENTIAL")
    }

    public static func runBounded(
        executableURL: URL,
        arguments: [String],
        environment: [String: String] = [:],
        workingDirectory: URL? = nil,
        timeoutSeconds: TimeInterval? = 120,
        maxStreamBytes: Int = 4 * 1024 * 1024
    ) async throws -> BoundedCommandResult {
        try Task.checkCancellation()
        let process = Process()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.executableURL = executableURL
        process.arguments = arguments
        process.currentDirectoryURL = workingDirectory
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        var merged = sanitizedBaseEnvironment()
        for (k, v) in environment { merged[k] = v }
        process.environment = merged
        struct ExecState {
            var resumed = false, launched = false, terminated = false, timedOut = false, cancelled = false
        }
        let state = Mutex(ExecState())

        @Sendable
        func terminateTree() {
            if process.isRunning {
                process.terminate()
                let pid = process.processIdentifier
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.2) {
                    if process.isRunning && pid > 0 { _ = Darwin.kill(pid, SIGKILL) }
                }
            }
        }

        @Sendable
        func readBounded(_ handle: FileHandle) -> Data {
            var collected = Data()
            while let chunk = try? handle.read(upToCount: 65_536), !chunk.isEmpty {
                let remaining = maxStreamBytes - collected.count
                if remaining > 0 { collected.append(chunk.prefix(remaining)) }
            }
            return collected
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                @Sendable
                func finishOnce(_ result: Result<BoundedCommandResult, Error>) {
                    let ok = state.withLock { s -> Bool in
                        guard !s.resumed else { return false }
                        s.resumed = true
                        return true
                    }
                    if ok { continuation.resume(with: result) }
                }

                DispatchQueue.global(qos: .userInitiated).async {
                    let aborted = state.withLock { s -> Bool in
                        if s.cancelled || Task.isCancelled { s.cancelled = true; return true }
                        return false
                    }
                    if aborted {
                        try? stdoutPipe.fileHandleForReading.close()
                        try? stdoutPipe.fileHandleForWriting.close()
                        try? stderrPipe.fileHandleForReading.close()
                        try? stderrPipe.fileHandleForWriting.close()
                        finishOnce(.failure(CancellationError()))
                        return
                    }
                    do {
                        try process.run()
                    } catch {
                        try? stdoutPipe.fileHandleForReading.close()
                        try? stdoutPipe.fileHandleForWriting.close()
                        try? stderrPipe.fileHandleForReading.close()
                        try? stderrPipe.fileHandleForWriting.close()
                        finishOnce(.failure(error))
                        return
                    }
                    let cancelledDuringLaunch = state.withLock { s -> Bool in
                        s.launched = true
                        return s.cancelled
                    }
                    try? stdoutPipe.fileHandleForWriting.close()
                    try? stderrPipe.fileHandleForWriting.close()

                    let outAcc = Mutex(Data())
                    let errAcc = Mutex(Data())
                    let grp = DispatchGroup()
                    grp.enter()
                    DispatchQueue.global(qos: .utility).async {
                        let d = readBounded(stdoutPipe.fileHandleForReading)
                        try? stdoutPipe.fileHandleForReading.close()
                        outAcc.withLock { $0 = d }
                        grp.leave()
                    }
                    grp.enter()
                    DispatchQueue.global(qos: .utility).async {
                        let d = readBounded(stderrPipe.fileHandleForReading)
                        try? stderrPipe.fileHandleForReading.close()
                        errAcc.withLock { $0 = d }
                        grp.leave()
                    }
                    var timeoutItem: DispatchWorkItem?
                    if cancelledDuringLaunch {
                        terminateTree()
                    } else if let timeoutSeconds, timeoutSeconds > 0 {
                        let item = DispatchWorkItem {
                            let shouldKill = state.withLock { s -> Bool in
                                guard !s.terminated, !s.cancelled else { return false }
                                s.timedOut = true
                                return true
                            }
                            if shouldKill { terminateTree() }
                        }
                        timeoutItem = item
                        DispatchQueue.global(qos: .utility).asyncAfter(
                            deadline: .now() + timeoutSeconds, execute: item
                        )
                    }
                    process.waitUntilExit()
                    timeoutItem?.cancel()
                    let didAbort = state.withLock { s -> Bool in
                        s.terminated = true
                        return s.timedOut || s.cancelled
                    }
                    _ = grp.wait(timeout: .now() + (didAbort ? 0.5 : 2.0))
                    let snap = state.withLock { $0 }
                    if snap.cancelled {
                        finishOnce(.failure(CancellationError()))
                        return
                    }
                    let out = decodeLossyUTF8(outAcc.withLock { $0 })
                    let err = decodeLossyUTF8(errAcc.withLock { $0 })
                    finishOnce(.success(BoundedCommandResult(
                        exitCode: process.terminationStatus,
                        stdout: out,
                        stderr: err,
                        timedOut: snap.timedOut
                    )))
                }
            }
        } onCancel: {
            let shouldKill = state.withLock { s -> Bool in
                s.cancelled = true
                return s.launched && !s.terminated
            }
            if shouldKill { terminateTree() }
        }
    }

    public static func runStreaming(
        executablePath: String,
        arguments: [String],
        environment: [String: String],
        onOutputLine: @escaping @Sendable (String) -> Void
    ) async throws -> (exitCode: Int32, output: String) {
        try Task.checkCancellation()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        let readHandle = pipe.fileHandleForReading

        enum StreamCancelAction {
            case terminateLaunched(Int32), deferToLauncher, cancelImmediately
        }
        struct StreamState {
            var lineBuffer = Data()
            var collectedLines: [String] = []
            var collectedBytes: Int = 0
            var truncatedNoticeAdded = false
            var pipeClosed = false
            var processTerminated = false
            var terminationStatus: Int32 = -1
            var wasCancelled = false
            var launching = false
            var launched = false
            var continuation: CheckedContinuation<(exitCode: Int32, output: String), Error>?
        }
        let maxCollectedBytes = 4 * 1024 * 1024
        let stateMutex = Mutex(StreamState())

        @Sendable
        func appendCollected(_ line: String, into state: inout StreamState) {
            guard !state.truncatedNoticeAdded else { return }
            let byteCount = line.utf8.count + (state.collectedLines.isEmpty ? 0 : 1)
            if state.collectedBytes + byteCount > maxCollectedBytes {
                state.truncatedNoticeAdded = true
                state.collectedLines.append("[output truncated at 4 MiB]")
                return
            }
            state.collectedLines.append(line)
            state.collectedBytes += byteCount
        }

        @Sendable
        func emitCompletedLines(from data: Data, flushRemainder: Bool) {
            let lines = stateMutex.withLock { state -> [String] in
                if !data.isEmpty {
                    let remainingCap = max(0, maxCollectedBytes - state.lineBuffer.count)
                    if remainingCap > 0 {
                        state.lineBuffer.append(data.prefix(remainingCap))
                    }
                }
                var out: [String] = []
                while let nl = state.lineBuffer.firstIndex(of: 0x0A) {
                    var slice = Data(state.lineBuffer[..<nl])
                    if slice.last == 0x0D { slice.removeLast() }
                    state.lineBuffer.removeSubrange(...nl)
                    if let decoded = String(data: slice, encoding: .utf8) {
                        out.append(decoded)
                        appendCollected(decoded, into: &state)
                    }
                }
                if flushRemainder && !state.lineBuffer.isEmpty {
                    var rem = state.lineBuffer
                    if rem.last == 0x0D { rem.removeLast() }
                    state.lineBuffer.removeAll()
                    if let decoded = String(data: rem, encoding: .utf8) {
                        out.append(decoded)
                        appendCollected(decoded, into: &state)
                    }
                }
                return out
            }
            for line in lines { onOutputLine(line) }
        }

        @Sendable
        func completeIfReady() {
            let res = stateMutex.withLock { state
                -> (CheckedContinuation<(exitCode: Int32, output: String), Error>,
                    Result<(exitCode: Int32, output: String), Error>)? in
                guard state.pipeClosed, state.processTerminated, let cont = state.continuation else { return nil }
                state.continuation = nil
                if state.wasCancelled { return (cont, .failure(CancellationError())) }
                return (cont, .success((state.terminationStatus, state.collectedLines.joined(separator: "\n"))))
            }
            if let (cont, result) = res { cont.resume(with: result) }
        }

        @Sendable
        func cancelPendingContinuation(closeReadHandle: Bool) {
            readHandle.readabilityHandler = nil
            if closeReadHandle {
                try? readHandle.close()
            }
            let cont = stateMutex.withLock { state -> CheckedContinuation<(exitCode: Int32, output: String), Error>? in
                let c = state.continuation
                state.continuation = nil
                return c
            }
            cont?.resume(throwing: CancellationError())
        }

        @Sendable
        func terminateLaunchedProcess(pid: Int32) {
            if process.isRunning { process.terminate() }
            if pid > 0 {
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.4) {
                    let check = stateMutex.withLock { state -> (needsKill: Bool, needsCancel: Bool) in
                        (!state.processTerminated, !state.processTerminated || !state.pipeClosed)
                    }
                    if check.needsKill && process.isRunning {
                        _ = Darwin.kill(pid, SIGKILL)
                    }
                    if check.needsCancel {
                        cancelPendingContinuation(closeReadHandle: false)
                    }
                }
            } else {
                cancelPendingContinuation(closeReadHandle: false)
            }
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let abortEarly = stateMutex.withLock { state -> Bool in
                    state.continuation = continuation
                    if state.wasCancelled || Task.isCancelled {
                        state.wasCancelled = true
                        return true
                    }
                    state.launching = true
                    return false
                }
                if abortEarly {
                    try? pipe.fileHandleForWriting.close()
                    cancelPendingContinuation(closeReadHandle: true)
                    return
                }
                readHandle.readabilityHandler = { handle in
                    let chunk = (try? handle.read(upToCount: 65_536)) ?? Data()
                    if chunk.isEmpty {
                        handle.readabilityHandler = nil
                        try? handle.close()
                        emitCompletedLines(from: Data(), flushRemainder: true)
                        stateMutex.withLock { $0.pipeClosed = true }
                        completeIfReady()
                    } else {
                        emitCompletedLines(from: chunk, flushRemainder: false)
                    }
                }
                process.terminationHandler = { finished in
                    stateMutex.withLock {
                        $0.processTerminated = true
                        $0.terminationStatus = finished.terminationStatus
                    }
                    completeIfReady()
                }
                let abortLaunch = stateMutex.withLock { state -> Bool in
                    if state.wasCancelled || Task.isCancelled {
                        state.wasCancelled = true
                        state.launching = false
                        return true
                    }
                    return false
                }
                if abortLaunch {
                    try? pipe.fileHandleForWriting.close()
                    cancelPendingContinuation(closeReadHandle: true)
                    return
                }
                do {
                    try process.run()
                    try? pipe.fileHandleForWriting.close()
                    let cancelPID = stateMutex.withLock { state -> Int32? in
                        state.launching = false
                        state.launched = true
                        return state.wasCancelled ? process.processIdentifier : nil
                    }
                    if let pid = cancelPID {
                        terminateLaunchedProcess(pid: pid)
                    }
                } catch {
                    readHandle.readabilityHandler = nil
                    try? readHandle.close()
                    try? pipe.fileHandleForWriting.close()
                    let cont = stateMutex.withLock { state
                        -> CheckedContinuation<(exitCode: Int32, output: String), Error>? in
                        state.launching = false
                        let c = state.continuation
                        state.continuation = nil
                        return c
                    }
                    cont?.resume(throwing: error)
                }
            }
        } onCancel: {
            let action = stateMutex.withLock { state -> StreamCancelAction in
                state.wasCancelled = true
                if state.launched { return .terminateLaunched(process.processIdentifier) }
                if state.launching { return .deferToLauncher }
                return .cancelImmediately
            }
            switch action {
            case .terminateLaunched(let pid):
                terminateLaunchedProcess(pid: pid)
            case .deferToLauncher:
                break
            case .cancelImmediately:
                cancelPendingContinuation(closeReadHandle: true)
            }
        }
    }

    @discardableResult
    public static func run(print: Bool = true, _ binary: String, _ args: String...) throws -> String {
        try runProcess(print: print, environment: [:], binary: binary, args: args)
    }

    @discardableResult
    private static func runProcess(
        print: Bool = true,
        environment: [String: String],
        binary: String,
        args: [String]
    ) throws -> String {
        let process = Process()
        let pipe = Pipe()

        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = args
        process.standardInput = FileHandle.nullDevice
        var merged = sanitizedBaseEnvironment()
        for (key, value) in environment {
            merged[key] = value
        }
        process.environment = merged
        process.standardOutput = pipe
        process.standardError = pipe

        defer {
            try? pipe.fileHandleForReading.close()
            try? pipe.fileHandleForWriting.close()
        }

        try process.run()
        try? pipe.fileHandleForWriting.close()

        let output: Data
        do {
            output = try pipe.fileHandleForReading.readToEnd() ?? Data()
        } catch {
            process.waitUntilExit()
            throw error
        }
        process.waitUntilExit()

        let text = String(data: output, encoding: .utf8) ?? "Shell error occured"
        if print {
            PlayCoverDiagnostics.log(text)
        }

        let status = process.terminationStatus
        if status != 0 {
            throw PlayCoverError.shellExecutionFailed(binary: binary, status: status, output: text)
        }
        return text
    }

    private static func stripXattrsOnPath(_ itemPath: UnsafePointer<CChar>, attrBuf: inout [CChar]) {
        var actual = Darwin.listxattr(itemPath, &attrBuf, attrBuf.count, XATTR_NOFOLLOW)
        if actual < 0 && errno == ERANGE {
            let needed = Darwin.listxattr(itemPath, nil, 0, XATTR_NOFOLLOW)
            guard needed > 0 else { return }
            attrBuf = [CChar](repeating: 0, count: needed)
            actual = Darwin.listxattr(itemPath, &attrBuf, attrBuf.count, XATTR_NOFOLLOW)
        }
        guard actual > 0 else { return }
        attrBuf.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            var offset = 0
            while offset < actual {
                let namePtr = base.advanced(by: offset)
                let nameLen = strnlen(namePtr, actual - offset)
                if nameLen == 0 {
                    break
                }
                _ = Darwin.removexattr(itemPath, namePtr, XATTR_NOFOLLOW)
                offset += nameLen + 1
            }
        }
    }

    private static func scanDirectoryForXattrs(
        dirPath: String,
        bulkBuf: inout [UInt8],
        attrBuf: inout [CChar]
    ) -> [String] {
        let dirFD = Darwin.open(dirPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dirFD >= 0 else { return [] }
        defer { _ = Darwin.close(dirFD) }

        var subdirs: [String] = []
        bulkBuf.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            POSIXDirWalker.walkEntries(
                dirFD: dirFD,
                includeExtFlags: true,
                bulkBuf: base,
                bulkBufSize: raw.count
            ) { entry in
                let name = String(cString: entry.namePtr)
                let childPath = dirPath + "/" + name
                let noXattrs = (entry.extFlags & UInt64(EF_NO_XATTRS)) != 0
                if !noXattrs {
                    childPath.withCString { cPath in
                        stripXattrsOnPath(cPath, attrBuf: &attrBuf)
                    }
                }
                if entry.objType == UInt32(VDIR.rawValue) {
                    subdirs.append(childPath)
                }
            }
        }
        return subdirs
    }

    private final class XattrWorkQueue: @unchecked Sendable {
        private let condition = NSCondition()
        private var dirs: [String]
        private var activeWorkers = 0

        init(initial: String) {
            self.dirs = [initial]
        }

        func popOrWait(wasWorking: inout Bool) -> String? {
            condition.lock()
            defer { condition.unlock() }
            if wasWorking {
                activeWorkers -= 1
                wasWorking = false
                if dirs.isEmpty && activeWorkers == 0 {
                    condition.broadcast()
                }
            }
            while true {
                if let dir = dirs.popLast() {
                    activeWorkers += 1
                    wasWorking = true
                    return dir
                }
                if activeWorkers == 0 {
                    condition.broadcast()
                    return nil
                }
                condition.wait()
            }
        }

        func push(_ newDirs: [String]) {
            guard !newDirs.isEmpty else { return }
            condition.lock()
            dirs.append(contentsOf: newDirs)
            condition.broadcast()
            condition.unlock()
        }
    }

    public static func clearExtendedAttributes(at url: URL) {
        let rootPath = url.path
        var rootStat = stat()
        guard Darwin.lstat(rootPath, &rootStat) == 0 else { return }
        var initialBuf = [CChar](repeating: 0, count: 1024)
        rootPath.withCString { stripXattrsOnPath($0, attrBuf: &initialBuf) }
        guard (rootStat.st_mode & S_IFMT) == S_IFDIR else { return }

        let queue = XattrWorkQueue(initial: rootPath)
        let workerCount = min(8, max(2, ProcessInfo.processInfo.activeProcessorCount))
        let group = DispatchGroup()

        for _ in 0..<workerCount {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { group.leave() }
                var bulkBuf = [UInt8](repeating: 0, count: 64 * 1024)
                var attrBuf = [CChar](repeating: 0, count: 1024)
                var hasWork = false
                while let dir = queue.popOrWait(wasWorking: &hasWork) {
                    let subdirs = scanDirectoryForXattrs(dirPath: dir, bulkBuf: &bulkBuf, attrBuf: &attrBuf)
                    if !subdirs.isEmpty {
                        queue.push(subdirs)
                    }
                }
            }
        }
        group.wait()
    }

    private struct NativeSignerHeaderLayout {
        let codeLimit: Int
        let csDataOffset: Int
        let linkeditCmdOffset: Int
        let linkeditFileoff: UInt64
        let execSegBase: UInt64
        let execSegLimit: UInt64
        let appendCodeSigCmdAt: Int?
        let existingCSCmdOffset: Int?
        let ncmds: UInt32
        let sizeofcmds: UInt32
    }

    private static func isStandaloneNativeDylibCandidate(_ url: URL) -> Bool {
        guard url.pathExtension.lowercased() == "dylib" else { return false }
        for comp in url.deletingLastPathComponent().pathComponents.reversed() {
            if comp.hasSuffix(".app") || comp.hasSuffix(".appex") {
                break
            }
            if comp.hasSuffix(".framework") || comp.hasSuffix(".bundle") || comp.hasSuffix(".xpc") {
                return false
            }
        }
        return true
    }

    private static func alignUp(_ value: Int, _ alignment: Int) -> Int {
        (value + alignment - 1) & ~(alignment - 1)
    }

    private static func appendUInt32BE(_ data: inout Data, _ val: UInt32) {
        var be = val.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    private static func appendUInt64BE(_ data: inout Data, _ val: UInt64) {
        var be = val.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    private static func storeUnaligned<T>(_ value: T, to base: UnsafeMutableRawPointer, offset: Int) {
        var copy = value
        withUnsafeBytes(of: &copy) { raw in
            guard let src = raw.baseAddress else { return }
            base.advanced(by: offset).copyMemory(from: src, byteCount: raw.count)
        }
    }

    private static func pwriteAll(fd: Int32, bytes: UnsafeRawPointer, count: Int, offset: off_t) -> Bool {
        var written = 0
        while written < count {
            let n = Darwin.pwrite(fd, bytes.advanced(by: written), count - written, offset + off_t(written))
            if n < 0 {
                if errno == EINTR { continue }
                return false
            }
            if n == 0 { return false }
            written += n
        }
        return true
    }

    private static func inspectStandaloneArm64Dylib(_ raw: UnsafeRawBufferPointer) -> NativeSignerHeaderLayout? {
        let dataCount = raw.count
        let mhSize = MemoryLayout<mach_header_64>.size
        guard dataCount >= mhSize, let base = raw.baseAddress else { return nil }
        let mh = base.loadUnaligned(as: mach_header_64.self)
        guard mh.magic == MH_MAGIC_64,
              mh.cputype == CPU_TYPE_ARM64,
              mh.filetype == UInt32(MH_DYLIB) else {
            return nil
        }
        let cmdsEnd = mhSize + Int(mh.sizeofcmds)
        guard cmdsEnd <= dataCount else { return nil }

        var offset = mhSize
        var textSegFound = false
        var execBase: UInt64 = 0
        var execLimit: UInt64 = 0
        var linkeditCmdOff = -1
        var linkeditFileoff: UInt64 = 0
        var linkeditFilesize: UInt64 = 0
        var existingCSOff = -1
        var existingCSSize = -1
        var existingCSCmdOff = -1
        var minSectionOff = dataCount
        var maxLinkeditUsedEnd = 0

        for _ in 0..<mh.ncmds {
            guard offset + MemoryLayout<load_command>.size <= cmdsEnd else { return nil }
            let lc = base.loadUnaligned(fromByteOffset: offset, as: load_command.self)
            guard lc.cmdsize >= UInt32(MemoryLayout<load_command>.size),
                  offset + Int(lc.cmdsize) <= cmdsEnd else {
                return nil
            }
            if lc.cmd == UInt32(LC_SEGMENT_64) {
                guard offset + MemoryLayout<segment_command_64>.size <= cmdsEnd else { return nil }
                let seg = base.loadUnaligned(fromByteOffset: offset, as: segment_command_64.self)
                let segName = withUnsafeBytes(of: seg.segname) { segBytes -> String in
                    let bytes = Array(segBytes.bindMemory(to: UInt8.self))
                    let len = bytes.firstIndex(of: 0) ?? bytes.count
                    return String(bytes: bytes.prefix(len), encoding: .utf8) ?? ""
                }
                let secCount = Int(seg.nsects)
                let secStart = offset + MemoryLayout<segment_command_64>.size
                let secSize = MemoryLayout<section_64>.size
                guard secStart + secCount * secSize <= offset + Int(lc.cmdsize) else { return nil }
                for idx in 0..<secCount {
                    let sec = base.loadUnaligned(fromByteOffset: secStart + idx * secSize, as: section_64.self)
                    let sectName = withUnsafeBytes(of: sec.sectname) { sBytes -> String in
                        let bytes = Array(sBytes.bindMemory(to: UInt8.self))
                        let len = bytes.firstIndex(of: 0) ?? bytes.count
                        return String(bytes: bytes.prefix(len), encoding: .utf8) ?? ""
                    }
                    if sectName == "__info_plist" {
                        return nil
                    }
                    if sec.offset > 0 && Int(sec.offset) < minSectionOff {
                        minSectionOff = Int(sec.offset)
                    }
                }
                if segName == "__TEXT" {
                    textSegFound = true
                    execBase = seg.fileoff
                    execLimit = seg.filesize
                } else if segName == "__LINKEDIT" {
                    linkeditCmdOff = offset
                    linkeditFileoff = seg.fileoff
                    linkeditFilesize = seg.filesize
                }
                if segName != "__TEXT", seg.fileoff > 0 {
                    let segOff = seg.fileoff <= UInt64(Int.max) ? Int(seg.fileoff) : Int.max
                    if segOff < minSectionOff {
                        minSectionOff = segOff
                    }
                }
            } else if lc.cmd == UInt32(LC_CODE_SIGNATURE) {
                guard offset + MemoryLayout<linkedit_data_command>.size <= cmdsEnd else { return nil }
                let ld = base.loadUnaligned(fromByteOffset: offset, as: linkedit_data_command.self)
                existingCSOff = Int(ld.dataoff)
                existingCSSize = Int(ld.datasize)
                existingCSCmdOff = offset
            } else if lc.cmd == UInt32(LC_FUNCTION_STARTS) || lc.cmd == UInt32(LC_DATA_IN_CODE)
                || lc.cmd == UInt32(LC_DYLD_EXPORTS_TRIE) || lc.cmd == UInt32(LC_DYLD_CHAINED_FIXUPS) {
                guard offset + MemoryLayout<linkedit_data_command>.size <= cmdsEnd else { return nil }
                let ld = base.loadUnaligned(fromByteOffset: offset, as: linkedit_data_command.self)
                maxLinkeditUsedEnd = max(maxLinkeditUsedEnd, Int(ld.dataoff) + Int(ld.datasize))
            } else if lc.cmd == UInt32(LC_SYMTAB) {
                guard offset + MemoryLayout<symtab_command>.size <= cmdsEnd else { return nil }
                let sym = base.loadUnaligned(fromByteOffset: offset, as: symtab_command.self)
                if sym.nsyms > 0 {
                    maxLinkeditUsedEnd = max(maxLinkeditUsedEnd, Int(sym.symoff) + Int(sym.nsyms) * 16)
                }
                if sym.strsize > 0 {
                    maxLinkeditUsedEnd = max(maxLinkeditUsedEnd, Int(sym.stroff) + Int(sym.strsize))
                }
            } else if lc.cmd == UInt32(LC_DYLD_INFO) || lc.cmd == UInt32(LC_DYLD_INFO_ONLY) {
                guard offset + MemoryLayout<dyld_info_command>.size <= cmdsEnd else { return nil }
                let di = base.loadUnaligned(fromByteOffset: offset, as: dyld_info_command.self)
                let pairs = [
                    (di.rebase_off, di.rebase_size), (di.bind_off, di.bind_size),
                    (di.weak_bind_off, di.weak_bind_size), (di.lazy_bind_off, di.lazy_bind_size),
                    (di.export_off, di.export_size)
                ]
                for (off, sz) in pairs where sz > 0 {
                    let (pairEnd, pairOverflow) = UInt64(off).addingReportingOverflow(UInt64(sz))
                    guard !pairOverflow, pairEnd <= UInt64(Int.max) else { return nil }
                    maxLinkeditUsedEnd = max(maxLinkeditUsedEnd, Int(pairEnd))
                }
            }
            offset += Int(lc.cmdsize)
        }

        let (linkeditEnd, linkeditOverflow) = linkeditFileoff.addingReportingOverflow(linkeditFilesize)
        guard textSegFound, linkeditCmdOff >= 0,
              !linkeditOverflow,
              linkeditEnd == UInt64(dataCount) else {
            return nil
        }
        if existingCSOff >= 0 {
            let (csEnd, csOverflow) = existingCSOff.addingReportingOverflow(existingCSSize)
            guard !csOverflow,
                  existingCSOff >= cmdsEnd,
                  existingCSOff <= dataCount,
                  csEnd <= dataCount,
                  existingCSCmdOff >= MemoryLayout<mach_header_64>.size,
                  UInt64(existingCSOff) >= linkeditFileoff,
                  (existingCSOff & 0xF) == 0,
                  alignUp(csEnd, 16) >= dataCount,
                  maxLinkeditUsedEnd <= existingCSOff else {
                return nil
            }
            return NativeSignerHeaderLayout(
                codeLimit: existingCSOff, csDataOffset: existingCSOff,
                linkeditCmdOffset: linkeditCmdOff, linkeditFileoff: linkeditFileoff,
                execSegBase: execBase, execSegLimit: execLimit,
                appendCodeSigCmdAt: nil, existingCSCmdOffset: existingCSCmdOff,
                ncmds: mh.ncmds, sizeofcmds: mh.sizeofcmds
            )
        }

        let lcSize = MemoryLayout<linkedit_data_command>.size
        guard cmdsEnd + lcSize <= minSectionOff else { return nil }
        let csOff = alignUp(dataCount, 16)
        guard maxLinkeditUsedEnd <= csOff else { return nil }
        return NativeSignerHeaderLayout(
            codeLimit: csOff, csDataOffset: csOff,
            linkeditCmdOffset: linkeditCmdOff, linkeditFileoff: linkeditFileoff,
            execSegBase: execBase, execSegLimit: execLimit,
            appendCodeSigCmdAt: cmdsEnd, existingCSCmdOffset: nil,
            ncmds: mh.ncmds, sizeofcmds: mh.sizeofcmds
        )
    }

    private static func tryNativeAdHocSignDylib(_ url: URL) -> Bool {
        guard isStandaloneNativeDylibCandidate(url) else { return false }
        let srcFD = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard srcFD >= 0 else { return false }
        var srcClosed = false
        defer {
            if !srcClosed { _ = Darwin.close(srcFD) }
        }

        var st = stat()
        guard Darwin.fstat(srcFD, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size > 0, st.st_size <= 512 * 1024 * 1024 else {
            return false
        }
        let fileSize = Int(st.st_size)
        guard let mapped = Darwin.mmap(nil, fileSize, PROT_READ, MAP_PRIVATE, srcFD, 0),
              mapped != MAP_FAILED else {
            return false
        }
        var isMapped = true
        defer {
            if isMapped { _ = Darwin.munmap(mapped, fileSize) }
        }
        let rawFile = UnsafeRawBufferPointer(start: mapped, count: fileSize)
        guard let layout = inspectStandaloneArm64Dylib(rawFile) else {
            return false
        }
        let stem = url.deletingPathExtension().lastPathComponent
        guard !stem.isEmpty, let identBytes = stem.data(using: .utf8) else { return false }

        let pageSizeShift: UInt8 = 14
        let pageSize = 1 << Int(pageSizeShift)
        let nCodeSlots = (layout.codeLimit + pageSize - 1) / pageSize
        let nSpecialSlots = 2
        let hashSize = 32
        let cdHeaderLen = 88
        let identLen = identBytes.count + 1
        let hashOffset = cdHeaderLen + identLen + nSpecialSlots * hashSize
        let cdLen = hashOffset + nCodeSlots * hashSize

        var reqBlob = Data(capacity: 12)
        appendUInt32BE(&reqBlob, 0xFADE_0C01)
        appendUInt32BE(&reqBlob, 12)
        appendUInt32BE(&reqBlob, 0)
        let reqHash = SHA256.hash(data: reqBlob)

        var cmsBlob = Data(capacity: 8)
        appendUInt32BE(&cmsBlob, 0xFADE_0B01)
        appendUInt32BE(&cmsBlob, 8)

        let slotCount = 3
        let cdOffsetInSB = 12 + slotCount * 8
        let reqOffsetInSB = cdOffsetInSB + cdLen
        let cmsOffsetInSB = reqOffsetInSB + reqBlob.count
        let totalSBLen = cmsOffsetInSB + cmsBlob.count
        let paddedSBLen = alignUp(totalSBLen, 16)

        let cmdsEnd = MemoryLayout<mach_header_64>.size + Int(layout.sizeofcmds)
        let csCmdOffset = layout.appendCodeSigCmdAt ?? (layout.existingCSCmdOffset ?? 0)
        let headerPatchEnd = max(
            layout.linkeditCmdOffset + MemoryLayout<segment_command_64>.size,
            csCmdOffset + MemoryLayout<linkedit_data_command>.size,
            cmdsEnd
        )
        let headerPagesLen = min(fileSize, min(layout.codeLimit, alignUp(headerPatchEnd, pageSize)))
        guard headerPatchEnd <= headerPagesLen else {
            return false
        }
        var headerBuf = Data(UnsafeRawBufferPointer(start: mapped, count: headerPagesLen))

        let newLinkeditFilesize = UInt64(layout.csDataOffset + paddedSBLen) - layout.linkeditFileoff
        let newLinkeditVmsize = UInt64(alignUp(Int(newLinkeditFilesize), 16384))
        var patchedHeader = true
        headerBuf.withUnsafeMutableBytes { hraw in
            guard let hbase = hraw.baseAddress else {
                patchedHeader = false
                return
            }
            if let appendAt = layout.appendCodeSigCmdAt {
                var mh = hbase.loadUnaligned(as: mach_header_64.self)
                mh.ncmds = layout.ncmds + 1
                mh.sizeofcmds = layout.sizeofcmds + UInt32(MemoryLayout<linkedit_data_command>.size)
                storeUnaligned(mh, to: hbase, offset: 0)
                let newCmd = linkedit_data_command(
                    cmd: UInt32(LC_CODE_SIGNATURE),
                    cmdsize: UInt32(MemoryLayout<linkedit_data_command>.size),
                    dataoff: UInt32(layout.csDataOffset),
                    datasize: UInt32(paddedSBLen)
                )
                storeUnaligned(newCmd, to: hbase, offset: appendAt)
            } else if let existingAt = layout.existingCSCmdOffset {
                var ld = hbase.loadUnaligned(fromByteOffset: existingAt, as: linkedit_data_command.self)
                ld.dataoff = UInt32(layout.csDataOffset)
                ld.datasize = UInt32(paddedSBLen)
                storeUnaligned(ld, to: hbase, offset: existingAt)
            } else {
                patchedHeader = false
                return
            }
            var linkedit = hbase.loadUnaligned(fromByteOffset: layout.linkeditCmdOffset, as: segment_command_64.self)
            linkedit.filesize = newLinkeditFilesize
            linkedit.vmsize = newLinkeditVmsize
            storeUnaligned(linkedit, to: hbase, offset: layout.linkeditCmdOffset)
        }
        guard patchedHeader else { return false }

        var superBlob = Data(capacity: paddedSBLen)
        appendUInt32BE(&superBlob, 0xFADE_0CC0)
        appendUInt32BE(&superBlob, UInt32(totalSBLen))
        appendUInt32BE(&superBlob, UInt32(slotCount))
        appendUInt32BE(&superBlob, 0)
        appendUInt32BE(&superBlob, UInt32(cdOffsetInSB))
        appendUInt32BE(&superBlob, 2)
        appendUInt32BE(&superBlob, UInt32(reqOffsetInSB))
        appendUInt32BE(&superBlob, 0x10000)
        appendUInt32BE(&superBlob, UInt32(cmsOffsetInSB))

        appendUInt32BE(&superBlob, 0xFADE_0C02)
        appendUInt32BE(&superBlob, UInt32(cdLen))
        appendUInt32BE(&superBlob, 0x0002_0400)
        appendUInt32BE(&superBlob, 0x0000_0002)
        appendUInt32BE(&superBlob, UInt32(hashOffset))
        appendUInt32BE(&superBlob, UInt32(cdHeaderLen))
        appendUInt32BE(&superBlob, UInt32(nSpecialSlots))
        appendUInt32BE(&superBlob, UInt32(nCodeSlots))
        appendUInt32BE(&superBlob, UInt32(layout.codeLimit))
        superBlob.append(contentsOf: [UInt8(hashSize), 2, 0, pageSizeShift])
        appendUInt32BE(&superBlob, 0)
        appendUInt32BE(&superBlob, 0)
        appendUInt32BE(&superBlob, 0)
        appendUInt32BE(&superBlob, 0)
        appendUInt64BE(&superBlob, 0)
        appendUInt64BE(&superBlob, layout.execSegBase)
        appendUInt64BE(&superBlob, layout.execSegLimit)
        appendUInt64BE(&superBlob, 0)
        superBlob.append(identBytes)
        superBlob.append(0)
        superBlob.append(contentsOf: reqHash)
        superBlob.append(Data(count: hashSize))

        headerBuf.withUnsafeBytes { hraw in
            for slot in 0..<nCodeSlots {
                let start = slot * pageSize
                let end = min(start + pageSize, layout.codeLimit)
                var hasher = SHA256()
                if end <= headerPagesLen {
                    hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: hraw[start..<end]))
                } else {
                    var cursor = start
                    if cursor < headerPagesLen {
                        hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: hraw[cursor..<headerPagesLen]))
                        cursor = headerPagesLen
                    }
                    let mappedEnd = min(end, fileSize)
                    if cursor < mappedEnd {
                        hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: rawFile[cursor..<mappedEnd]))
                        cursor = mappedEnd
                    }
                    if cursor < end {
                        let zeros = [UInt8](repeating: 0, count: end - cursor)
                        hasher.update(data: zeros)
                    }
                }
                superBlob.append(contentsOf: hasher.finalize())
            }
        }
        superBlob.append(reqBlob)
        superBlob.append(cmsBlob)
        if paddedSBLen > totalSBLen {
            superBlob.append(Data(count: paddedSBLen - totalSBLen))
        }

        _ = Darwin.munmap(mapped, fileSize)
        isMapped = false
        _ = Darwin.close(srcFD)
        srcClosed = true

        let tempPath = "\(url.path).macover-sign-\(UUID().uuidString)"
        var renamed = false
        defer {
            if !renamed {
                _ = Darwin.unlink(tempPath)
            }
        }
        guard Darwin.clonefile(url.path, tempPath, UInt32(CLONE_NOFOLLOW)) == 0 else {
            return false
        }
        let tempFD = Darwin.open(tempPath, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        guard tempFD >= 0 else { return false }
        var tempClosed = false
        defer {
            if !tempClosed {
                _ = Darwin.close(tempFD)
            }
        }

        let newFileSize = layout.csDataOffset + paddedSBLen
        guard Darwin.ftruncate(tempFD, off_t(newFileSize)) == 0 else { return false }
        let wroteHeader = headerBuf.withUnsafeBytes { hraw -> Bool in
            guard let base = hraw.baseAddress else { return false }
            return pwriteAll(fd: tempFD, bytes: base, count: headerPagesLen, offset: 0)
        }
        guard wroteHeader else { return false }
        if layout.csDataOffset > fileSize {
            let zeros = [UInt8](repeating: 0, count: layout.csDataOffset - fileSize)
            let wrotePad = zeros.withUnsafeBytes { zraw -> Bool in
                guard let zbase = zraw.baseAddress else { return false }
                return pwriteAll(fd: tempFD, bytes: zbase, count: zeros.count, offset: off_t(fileSize))
            }
            guard wrotePad else { return false }
        }
        let wroteSB = superBlob.withUnsafeBytes { sraw -> Bool in
            guard let sbase = sraw.baseAddress else { return false }
            return pwriteAll(fd: tempFD, bytes: sbase, count: superBlob.count, offset: off_t(layout.csDataOffset))
        }
        guard wroteSB else { return false }
        _ = Darwin.close(tempFD)
        tempClosed = true
        guard Darwin.rename(tempPath, url.path) == 0 else { return false }
        renamed = true
        return true
    }

    public static func signMacho(_ binary: URL) throws {
        if tryNativeAdHocSignDylib(binary) {
            return
        }
        try run("/usr/bin/codesign", "-fs-", binary.path)
    }

    static func bundleNestingDepth(for url: URL) -> Int {
        let components = url.deletingLastPathComponent().pathComponents
        var depth = 0
        for comp in components {
            if comp.hasSuffix(".appex")
                || comp.hasSuffix(".framework")
                || comp.hasSuffix(".bundle")
                || comp.hasSuffix(".xpc")
                || comp.hasSuffix(".app") {
                depth += 1
            }
        }
        return depth
    }

    private static func innermostBundleDir(for url: URL) -> String {
        var cur = url.deletingLastPathComponent()
        while cur.path.count > 1 {
            let name = cur.lastPathComponent
            if name.hasSuffix(".appex") || name.hasSuffix(".framework")
                || name.hasSuffix(".bundle") || name.hasSuffix(".xpc")
                || name.hasSuffix(".app") {
                return cur.path
            }
            let parent = cur.deletingLastPathComponent()
            if parent.path == cur.path {
                break
            }
            cur = parent
        }
        return url.deletingLastPathComponent().path
    }

    public static func signMachosBatch(_ binaries: [URL], maxConcurrent: Int? = nil) throws {
        var seenStdPaths: Set<String> = []
        let uniqueBinaries = binaries.filter {
            seenStdPaths.insert($0.standardizedFileURL.path).inserted
        }
        if uniqueBinaries.isEmpty {
            return
        }
        if uniqueBinaries.count == 1 {
            try signMacho(uniqueBinaries[0])
            return
        }

        let defaultMax = min(8, max(2, ProcessInfo.processInfo.activeProcessorCount))
        var remaining: [URL] = []
        remaining.reserveCapacity(uniqueBinaries.count)
        let nativeCandidates = uniqueBinaries.filter { isStandaloneNativeDylibCandidate($0) }
        var nativeFailed: [URL] = []
        if !nativeCandidates.isEmpty {
            let failedMutex = Mutex<[URL]>([])
            DispatchQueue.concurrentPerform(iterations: nativeCandidates.count) { idx in
                let target = nativeCandidates[idx]
                if !tryNativeAdHocSignDylib(target) {
                    failedMutex.withLock { $0.append(target) }
                }
            }
            nativeFailed = failedMutex.withLock { $0 }
        }
        let nativeSet = Set(nativeCandidates)
        let failedSet = Set(nativeFailed)
        for url in uniqueBinaries where !nativeSet.contains(url) || failedSet.contains(url) {
            remaining.append(url)
        }
        if remaining.isEmpty {
            return
        }
        if remaining.count == 1 {
            try run("/usr/bin/codesign", "-fs-", remaining[0].path)
            return
        }

        let bundleDirByURL: [URL: String] = Dictionary(
            remaining.map { ($0, innermostBundleDir(for: $0)) },
            uniquingKeysWith: { first, _ in first }
        )
        let maxArgsPerCall = 32
        var pending = remaining

        while !pending.isEmpty {
            let pendingBundleDirs = Set(pending.compactMap { bundleDirByURL[$0] })
            var wave: [URL] = []
            var deferred: [URL] = []
            for url in pending {
                let ownBundleDir = bundleDirByURL[url] ?? url.deletingLastPathComponent().path
                let ownBundleName = URL(fileURLWithPath: ownBundleDir)
                    .deletingPathExtension()
                    .lastPathComponent
                let ownDepth = url.pathComponents.count
                let urlIsMain = url.lastPathComponent == ownBundleName
                let hasDescendantPending = pending.contains { cand in
                    guard cand != url else { return false }
                    let candBundleDir = bundleDirByURL[cand] ?? cand.deletingLastPathComponent().path
                    if candBundleDir != ownBundleDir {
                        return cand.path.hasPrefix(ownBundleDir + "/")
                    }
                    guard cand.path.hasPrefix(ownBundleDir + "/") else { return false }
                    let candDepth = cand.pathComponents.count
                    if candDepth > ownDepth {
                        return true
                    }
                    return candDepth == ownDepth && urlIsMain && cand.lastPathComponent != ownBundleName
                }
                let hasNestedDirPending = pendingBundleDirs.contains { dir in
                    dir != ownBundleDir && dir.hasPrefix(ownBundleDir + "/")
                }
                if hasDescendantPending || hasNestedDirPending {
                    deferred.append(url)
                } else {
                    wave.append(url)
                }
            }
            if wave.isEmpty {
                let pickIdx = pending.indices.max { lhsIdx, rhsIdx in
                    let lhs = pending[lhsIdx]
                    let rhs = pending[rhsIdx]
                    let lhsDepth = lhs.pathComponents.count
                    let rhsDepth = rhs.pathComponents.count
                    if lhsDepth != rhsDepth {
                        return lhsDepth < rhsDepth
                    }
                    let lhsBundle = bundleDirByURL[lhs] ?? lhs.deletingLastPathComponent().path
                    let rhsBundle = bundleDirByURL[rhs] ?? rhs.deletingLastPathComponent().path
                    let lhsMain = lhs.lastPathComponent == URL(fileURLWithPath: lhsBundle)
                        .deletingPathExtension().lastPathComponent
                    let rhsMain = rhs.lastPathComponent == URL(fileURLWithPath: rhsBundle)
                        .deletingPathExtension().lastPathComponent
                    return lhsMain && !rhsMain
                } ?? pending.index(before: pending.endIndex)
                wave = [pending.remove(at: pickIdx)]
                deferred = pending
            }
            pending = deferred

            if wave.count == 1 {
                _ = try runProcess(
                    print: false,
                    environment: [:],
                    binary: "/usr/bin/codesign",
                    args: ["-fs-", wave[0].path]
                )
                continue
            }

            let sorted = wave.map { url -> (url: URL, size: Int64) in
                var st = stat()
                let size = (stat(url.path, &st) == 0) ? Int64(st.st_size) : 0
                return (url, size)
            }.sorted { $0.size > $1.size }.map(\.url)

            let workerCount = max(1, min(maxConcurrent ?? defaultMax, sorted.count))
            var buckets = [[URL]](repeating: [], count: workerCount)
            for (idx, url) in sorted.enumerated() {
                buckets[idx % workerCount].append(url)
            }

            var buildChunks: [[URL]] = []
            for bucket in buckets where !bucket.isEmpty {
                var cursor = 0
                while cursor < bucket.count {
                    let end = min(cursor + maxArgsPerCall, bucket.count)
                    buildChunks.append(Array(bucket[cursor..<end]))
                    cursor = end
                }
            }

            let chunks = buildChunks
            let firstError = Mutex<Error?>(nil)
            DispatchQueue.concurrentPerform(iterations: chunks.count) { chunkIdx in
                if firstError.withLock({ $0 != nil }) {
                    return
                }
                let chunk = chunks[chunkIdx]
                do {
                    let args = ["-fs-"] + chunk.map(\.path)
                    _ = try runProcess(print: false, environment: [:], binary: "/usr/bin/codesign", args: args)
                } catch {
                    if chunk.count == 1 {
                        firstError.withLock {
                            if $0 == nil { $0 = error }
                        }
                        return
                    }
                    for url in chunk {
                        do {
                            _ = try runProcess(
                                print: false,
                                environment: [:],
                                binary: "/usr/bin/codesign",
                                args: ["-fs-", url.path]
                            )
                        } catch let singleErr {
                            firstError.withLock {
                                if $0 == nil { $0 = singleErr }
                            }
                            return
                        }
                    }
                }
            }

            if let err = firstError.withLock({ $0 }) {
                throw err
            }
        }
    }

    private static func isMachOBinary(at fileURL: URL) -> Bool {
        let fd = Darwin.open(fileURL.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { _ = Darwin.close(fd) }
        var magic: UInt32 = 0
        let n = withUnsafeMutableBytes(of: &magic) { raw -> Int in
            guard let base = raw.baseAddress else { return -1 }
            return Darwin.read(fd, base, MemoryLayout<UInt32>.size)
        }
        guard n == MemoryLayout<UInt32>.size else { return false }
        switch magic {
        case MH_MAGIC, MH_CIGAM, MH_MAGIC_64, MH_CIGAM_64,
             FAT_MAGIC, FAT_CIGAM, FAT_MAGIC_64, FAT_CIGAM_64:
            return true
        default:
            return false
        }
    }

    private static func frameworkExecutableName(in frameworkURL: URL) -> String {
        let infoCandidates = [
            frameworkURL.appendingPathComponent("Info.plist"),
            frameworkURL.appendingPathComponent("Resources/Info.plist"),
            frameworkURL.appendingPathComponent("Versions/Current/Resources/Info.plist")
        ]
        for plistURL in infoCandidates {
            guard let data = try? Data(contentsOf: plistURL),
                  let dict = try? PropertyListSerialization.propertyList(
                      from: data, options: [], format: nil
                  ) as? [String: Any],
                  let execName = (dict["CFBundleExecutable"] as? String)?
                      .trimmingCharacters(in: .whitespacesAndNewlines),
                  !execName.isEmpty else {
                continue
            }
            return execName
        }
        return frameworkURL.deletingPathExtension().lastPathComponent
    }

    private static func resolvedFrameworkMachOExecutable(for frameworkURL: URL) -> URL? {
        let execName = frameworkExecutableName(in: frameworkURL)
        let candidates = [
            frameworkURL.appendingPathComponent(execName),
            frameworkURL.appendingPathComponent("Versions/Current").appendingPathComponent(execName)
        ]
        let fm = FileManager.default
        for candidate in candidates {
            let resolved = candidate.resolvingSymlinksInPath()
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: resolved.path, isDirectory: &isDir),
               !isDir.boolValue,
               isMachOBinary(at: resolved) {
                return candidate
            }
        }
        return nil
    }

    private static func collectNestedFrameworksAndDylibs(
        in bundleURL: URL
    ) -> (verifyTargets: [URL], signTargets: [URL]) {
        let fm = FileManager.default
        var bundleIsDir: ObjCBool = false
        guard fm.fileExists(atPath: bundleURL.path, isDirectory: &bundleIsDir), bundleIsDir.boolValue else {
            return ([], [])
        }
        // Only walk Frameworks (exclude PlugIns/*.appex, Extensions/*.appex, AppClips, XPCServices,
        // which are unexecuted standalone iOS extensions not re-signed by `codesign --deep` on flat bundles).
        let nestedRoots = ["Frameworks", "Contents/Frameworks"]
        let skippedDirs: Set<String> = ["Resources", "_CodeSignature", "Headers", "PrivateHeaders", "Modules"]
        var verifyTargets: [URL] = []
        var signTargets: [URL] = []

        for relRoot in nestedRoots {
            let rootURL = bundleURL.appendingPathComponent(relRoot, isDirectory: true)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: rootURL.path, isDirectory: &isDir), isDir.boolValue else {
                continue
            }
            guard let enumerator = fm.enumerator(
                at: rootURL,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }
            while let item = enumerator.nextObject() as? URL {
                let values = try? item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                if values?.isSymbolicLink == true {
                    if values?.isDirectory == true { enumerator.skipDescendants() }
                    continue
                }
                let name = item.lastPathComponent
                if skippedDirs.contains(name) {
                    enumerator.skipDescendants()
                    continue
                }
                let ext = item.pathExtension.lowercased()
                if ext == "framework" {
                    if values?.isDirectory == true,
                       let execURL = resolvedFrameworkMachOExecutable(for: item) {
                        verifyTargets.append(item)
                        signTargets.append(execURL)
                    } else {
                        enumerator.skipDescendants()
                    }
                } else if ext == "dylib" || ext == "so",
                          values?.isDirectory != true,
                          isMachOBinary(at: item) {
                    verifyTargets.append(item)
                    signTargets.append(item)
                }
            }
        }
        return (verifyTargets, signTargets)
    }

    public static func signAppWith(_ exec: URL, entitlements: URL, deep: Bool = false) throws {
        let bundleURL = exec.deletingLastPathComponent()
        if deep {
            let nestedTargets = collectNestedFrameworksAndDylibs(in: bundleURL).signTargets
            if !nestedTargets.isEmpty {
                try signMachosBatch(nestedTargets)
            }
            try run(
                "/usr/bin/codesign",
                "-fs-",
                bundleURL.path,
                "--deep",
                "--entitlements",
                entitlements.path
            )
        } else {
            try run(
                "/usr/bin/codesign",
                "-fs-",
                bundleURL.path,
                "--entitlements",
                entitlements.path
            )
        }
    }

    public static func signApp(_ exec: URL, deep: Bool = false) throws {
        let bundleURL = exec.deletingLastPathComponent()
        if deep {
            let nestedTargets = collectNestedFrameworksAndDylibs(in: bundleURL).signTargets
            if !nestedTargets.isEmpty {
                try signMachosBatch(nestedTargets)
            }
            try run(
                "/usr/bin/codesign",
                "-fs-",
                bundleURL.path,
                "--deep",
                "--preserve-metadata=entitlements"
            )
        } else {
            try run(
                "/usr/bin/codesign",
                "-fs-",
                bundleURL.path,
                "--preserve-metadata=entitlements"
            )
        }
    }

    private static func validateSingleStaticCode(at targetURL: URL, flags: SecCSFlags) throws {
        var staticCode: SecStaticCode?
        let createStatus = SecStaticCodeCreateWithPath(targetURL as CFURL, [], &staticCode)
        guard createStatus == errSecSuccess, let code = staticCode else {
            throw PlayCoverError.shellExecutionFailed(
                binary: "/usr/bin/codesign",
                status: createStatus,
                output: "SecStaticCodeCreateWithPath failed (\(createStatus))"
            )
        }
        var cfError: Unmanaged<CFError>?
        let status = SecStaticCodeCheckValidityWithErrors(code, flags, nil, &cfError)
        guard status == errSecSuccess else {
            let detail = (cfError?.takeRetainedValue() as Error?)?.localizedDescription
                ?? "Signature verification failed (\(status))"
            throw PlayCoverError.shellExecutionFailed(
                binary: "/usr/bin/codesign",
                status: status,
                output: detail
            )
        }
    }

    public static func verifyAppSignature(_ bundleURL: URL, validateResources: Bool = true) throws {
        var rawFlags = UInt32(kSecCSCheckNestedCode | kSecCSStrictValidate | kSecCSCheckAllArchitectures)
        if !validateResources {
            rawFlags |= UInt32(kSecCSDoNotValidateResources)
        }
        let flags = SecCSFlags(rawValue: rawFlags)
        try validateSingleStaticCode(at: bundleURL, flags: flags)

        guard !validateResources else {
            return
        }
        for target in collectNestedFrameworksAndDylibs(in: bundleURL).verifyTargets {
            try validateSingleStaticCode(at: target, flags: flags)
        }
    }

    public static func isValidBundleIdentifier(_ bundleID: String) -> Bool {
        guard bundleID.count >= 2, bundleID.count <= 128 else {
            return false
        }
        guard bundleID.contains("."),
              !bundleID.hasPrefix("."),
              !bundleID.hasPrefix("-"),
              !bundleID.hasSuffix("."),
              !bundleID.contains("..") else {
            return false
        }
        return bundleID.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return (v >= 0x30 && v <= 0x39)
                || (v >= 0x41 && v <= 0x5A)
                || (v >= 0x61 && v <= 0x7A)
                || v == 0x2E
                || v == 0x2D
                || v == 0x5F
        }
    }

    public static func setMetalHUD(_ bundleID: String, enabled: Bool) throws {
        guard isValidBundleIdentifier(bundleID) else {
            throw PlayCoverError.playToolsError(
                "Refused to update Metal HUD for invalid bundle identifier: \(bundleID)"
            )
        }
        let appID = bundleID as CFString
        CFPreferencesSetAppValue("MetalForceHudEnabled" as CFString, enabled as CFBoolean, appID)
        CFPreferencesAppSynchronize(appID)
    }

    public static func posixSingleQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func containsControlCharacters(_ value: String) -> Bool {
        value.unicodeScalars.contains { scalar in
            scalar.value < 0x20 || scalar.value == 0x7F
        }
    }

    private static func isValidEnvKey(_ key: String) -> Bool {
        guard let first = key.unicodeScalars.first else { return false }
        let isValidFirst = (first.value >= 0x41 && first.value <= 0x5A)
            || (first.value >= 0x61 && first.value <= 0x7A)
            || first.value == 0x5F
        guard isValidFirst else { return false }
        return key.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return (v >= 0x30 && v <= 0x39)
                || (v >= 0x41 && v <= 0x5A)
                || (v >= 0x61 && v <= 0x7A)
                || v == 0x5F
        }
    }

    public static func buildLLDBTerminalCommand(
        for url: URL,
        environment: [String: String] = [:]
    ) throws -> String {
        let path = url.path
        guard !path.isEmpty, !containsControlCharacters(path) else {
            throw PlayCoverError.appCorrupted
        }
        let lldbInvocation = "/usr/bin/lldb -o run \(posixSingleQuoted(path)) -o exit"
        guard !environment.isEmpty else {
            return lldbInvocation
        }
        var assignments: [String] = []
        for key in environment.keys.sorted() {
            if isSensitiveEnvKey(key) {
                continue
            }
            guard isValidEnvKey(key), let value = environment[key], !containsControlCharacters(value) else {
                continue
            }
            assignments.append("\(key)=\(posixSingleQuoted(value))")
        }
        if assignments.isEmpty {
            return lldbInvocation
        }
        return "env \(assignments.joined(separator: " ")) \(lldbInvocation)"
    }

    public static func buildLLDBAppleScript(
        for url: URL,
        environment: [String: String] = [:]
    ) throws -> String {
        let command = try buildLLDBTerminalCommand(for: url, environment: environment)
        let escapedForAppleScript = command
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return """
            tell app "Terminal"
                reopen
                activate
                do script "\(escapedForAppleScript)"
            end tell
        """
    }

    public static func sanitizedLLDBEnvironment(_ environment: [String: String]) -> [String: String] {
        environment.filter { key, value in
            isValidEnvKey(key) && !containsControlCharacters(value)
        }
    }

    public static func lldb(
        _ url: URL,
        withTerminalWindow: Bool = false,
        environment: [String: String] = [:],
        onExit: (@Sendable (Bool) -> Void)? = nil
    ) throws {
        guard !url.path.isEmpty, !containsControlCharacters(url.path) else {
            throw PlayCoverError.appCorrupted
        }
        let sanitizedEnv = sanitizedLLDBEnvironment(environment)
        let osascript = withTerminalWindow
            ? try buildLLDBAppleScript(for: url, environment: sanitizedEnv)
            : nil
        Task(priority: .utility) {
            var launchedSuccessfully = false
            do {
                if let osascript {
                    let scriptError: String? = await MainActor.run {
                        let appleScript = NSAppleScript(source: osascript)
                        var possibleError: NSDictionary?
                        appleScript?.executeAndReturnError(&possibleError)
                        guard let error = possibleError else { return nil }
                        let desc = error.allKeys.compactMap { ($0 as? String).flatMap { error[$0] } }
                            .map { String(describing: $0) }
                            .joined(separator: "; ")
                        return desc.isEmpty ? "AppleScript error" : desc
                    }
                    if let scriptError {
                        throw PlayCoverError.appleScriptFailed(scriptError)
                    }
                    launchedSuccessfully = true
                } else {
                    try runProcess(
                        environment: sanitizedEnv,
                        binary: "/usr/bin/lldb",
                        args: ["-o", "run", url.path, "-o", "exit"]
                    )
                    launchedSuccessfully = true
                }
            } catch {
                PlayCoverDiagnostics.reportError(error)
            }
            onExit?(launchedSuccessfully)
        }
    }
}
