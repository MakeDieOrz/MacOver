//
//  MCVPhoneCLIExecutor.swift
//  MacOverVPhone
//

import Darwin
import Foundation
import Synchronization

public protocol MCVPhoneCommandExecuting: Sendable {
    func run(
        executableURL: URL,
        arguments: [String],
        environment: [String: String],
        workingDirectory: URL?,
        timeoutSeconds: TimeInterval?
    ) async throws -> MCCommandOutput
}

public extension MCVPhoneCommandExecuting {
    func run(
        executableURL: URL,
        arguments: [String],
        environment: [String: String] = [:],
        workingDirectory: URL? = nil,
        timeoutSeconds: TimeInterval? = 120
    ) async throws -> MCCommandOutput {
        try await run(
            executableURL: executableURL,
            arguments: arguments,
            environment: environment,
            workingDirectory: workingDirectory,
            timeoutSeconds: timeoutSeconds
        )
    }
}

public final class MCProcessVPhoneCLIExecutor: MCVPhoneCommandExecuting, Sendable {
    public static let maxStreamBytes = 4 * 1024 * 1024

    private struct ExecutionState {
        var resumed = false
        var started = false
        var terminated = false
        var timedOut = false
        var cancelled = false
    }

    public init() {}

    public func run(
        executableURL: URL,
        arguments: [String],
        environment: [String: String] = [:],
        workingDirectory: URL? = nil,
        timeoutSeconds: TimeInterval? = 120
    ) async throws -> MCCommandOutput {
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

        var mergedEnv = ProcessInfo.processInfo.environment
        for (key, value) in environment {
            mergedEnv[key] = value
        }
        process.environment = mergedEnv

        let state = Mutex(ExecutionState())

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                @Sendable
                func finishOnce(_ result: Result<MCCommandOutput, Error>) {
                    let shouldResume = state.withLock { current -> Bool in
                        guard !current.resumed else { return false }
                        current.resumed = true
                        return true
                    }
                    if shouldResume {
                        continuation.resume(with: result)
                    }
                }

                DispatchQueue.global(qos: .userInitiated).async {
                    let abortedBeforeLaunch = state.withLock { current -> Bool in
                        if current.cancelled || Task.isCancelled {
                            current.cancelled = true
                            return true
                        }
                        current.started = true
                        return false
                    }
                    if abortedBeforeLaunch {
                        try? stdoutPipe.fileHandleForReading.close()
                        try? stdoutPipe.fileHandleForWriting.close()
                        try? stderrPipe.fileHandleForReading.close()
                        try? stderrPipe.fileHandleForWriting.close()
                        finishOnce(.failure(CancellationError()))
                        return
                    }

                    let stdoutAccumulator = Mutex(Data())
                    let stderrAccumulator = Mutex(Data())
                    let readGroup = DispatchGroup()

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

                    try? stdoutPipe.fileHandleForWriting.close()
                    try? stderrPipe.fileHandleForWriting.close()

                    readGroup.enter()
                    DispatchQueue.global(qos: .utility).async {
                        let data = Self.readBoundedData(
                            from: stdoutPipe.fileHandleForReading,
                            maxBytes: Self.maxStreamBytes
                        )
                        try? stdoutPipe.fileHandleForReading.close()
                        stdoutAccumulator.withLock { $0 = data }
                        readGroup.leave()
                    }

                    readGroup.enter()
                    DispatchQueue.global(qos: .utility).async {
                        let data = Self.readBoundedData(
                            from: stderrPipe.fileHandleForReading,
                            maxBytes: Self.maxStreamBytes
                        )
                        try? stderrPipe.fileHandleForReading.close()
                        stderrAccumulator.withLock { $0 = data }
                        readGroup.leave()
                    }

                    var timeoutItem: DispatchWorkItem?
                    if let timeoutSeconds, timeoutSeconds > 0 {
                        let item = DispatchWorkItem {
                            let shouldTerminate = state.withLock { current -> Bool in
                                guard !current.terminated, !current.cancelled else { return false }
                                current.timedOut = true
                                return true
                            }
                            if shouldTerminate {
                                Self.terminateProcessTree(process, stdoutPipe: stdoutPipe, stderrPipe: stderrPipe)
                            }
                        }
                        timeoutItem = item
                        DispatchQueue.global(qos: .utility).asyncAfter(
                            deadline: .now() + timeoutSeconds,
                            execute: item
                        )
                    }

                    process.waitUntilExit()
                    timeoutItem?.cancel()
                    let didAbort = state.withLock { current -> Bool in
                        current.terminated = true
                        return current.timedOut || current.cancelled
                    }
                    _ = readGroup.wait(timeout: .now() + (didAbort ? 0.5 : 2.0))

                    let snapshot = state.withLock { $0 }
                    if snapshot.cancelled {
                        finishOnce(.failure(CancellationError()))
                        return
                    }
                    if snapshot.timedOut, let timeoutSeconds {
                        finishOnce(.failure(MCRuntimeError.commandTimedOut(
                            binary: executableURL.lastPathComponent,
                            seconds: timeoutSeconds
                        )))
                        return
                    }

                    let stdoutData = stdoutAccumulator.withLock { $0 }
                    let stderrData = stderrAccumulator.withLock { $0 }
                    let stdout = Self.decodeLossyUTF8(stdoutData)
                    let stderr = Self.decodeLossyUTF8(stderrData)
                    finishOnce(.success(MCCommandOutput(
                        exitCode: process.terminationStatus,
                        stdout: stdout,
                        stderr: stderr
                    )))
                }
            }
        } onCancel: {
            let shouldKill = state.withLock { current -> Bool in
                current.cancelled = true
                return current.started && !current.terminated
            }
            if shouldKill {
                Self.terminateProcessTree(process, stdoutPipe: stdoutPipe, stderrPipe: stderrPipe)
            }
        }
    }

    private static func readBoundedData(from handle: FileHandle, maxBytes: Int) -> Data {
        var collected = Data()
        while true {
            guard let chunk = try? handle.read(upToCount: 65_536), !chunk.isEmpty else {
                break
            }
            let remaining = maxBytes - collected.count
            if remaining > 0 {
                collected.append(chunk.prefix(remaining))
            }
        }
        return collected
    }

    private static func decodeLossyUTF8(_ data: Data) -> String {
        if let valid = String(data: data, encoding: .utf8) {
            return valid
        }
        var output = ""
        output.reserveCapacity(data.count)
        var decoder = UTF8()
        var iterator = data.makeIterator()
        while true {
            switch decoder.decode(&iterator) {
            case let .scalarValue(scalar):
                output.unicodeScalars.append(scalar)
            case .emptyInput:
                return output
            case .error:
                output.append("\u{FFFD}")
            }
        }
    }

    private static func terminateProcessTree(
        _ process: Process,
        stdoutPipe: Pipe,
        stderrPipe: Pipe
    ) {
        if process.isRunning {
            process.terminate()
            let pid = process.processIdentifier
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.2) {
                if process.isRunning && pid > 0 {
                    _ = Darwin.kill(pid, SIGKILL)
                }
                try? stdoutPipe.fileHandleForReading.close()
                try? stderrPipe.fileHandleForReading.close()
            }
        } else {
            try? stdoutPipe.fileHandleForReading.close()
            try? stderrPipe.fileHandleForReading.close()
        }
    }
}
