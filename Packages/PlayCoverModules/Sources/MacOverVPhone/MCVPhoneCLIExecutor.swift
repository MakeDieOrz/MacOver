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
    public init() {}

    public func run(
        executableURL: URL,
        arguments: [String],
        environment: [String: String] = [:],
        workingDirectory: URL? = nil,
        timeoutSeconds: TimeInterval? = 120
    ) async throws -> MCCommandOutput {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()

                process.executableURL = executableURL
                process.arguments = arguments
                process.currentDirectoryURL = workingDirectory

                var mergedEnv = ProcessInfo.processInfo.environment
                for (key, value) in environment {
                    mergedEnv[key] = value
                }
                process.environment = mergedEnv
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe

                let resumed = Mutex(false)
                let timedOut = Mutex(false)

                func finishOnce(_ result: Result<MCCommandOutput, Error>) {
                    let shouldResume = resumed.withLock { done -> Bool in
                        guard !done else { return false }
                        done = true
                        return true
                    }
                    if shouldResume {
                        continuation.resume(with: result)
                    }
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
                    let data = (try? stdoutPipe.fileHandleForReading.readToEnd()) ?? Data()
                    try? stdoutPipe.fileHandleForReading.close()
                    stdoutAccumulator.withLock { $0 = data }
                    readGroup.leave()
                }

                readGroup.enter()
                DispatchQueue.global(qos: .utility).async {
                    let data = (try? stderrPipe.fileHandleForReading.readToEnd()) ?? Data()
                    try? stderrPipe.fileHandleForReading.close()
                    stderrAccumulator.withLock { $0 = data }
                    readGroup.leave()
                }

                var timeoutItem: DispatchWorkItem?
                if let timeoutSeconds, timeoutSeconds > 0 {
                    let item = DispatchWorkItem {
                        timedOut.withLock { $0 = true }
                        if process.isRunning {
                            process.terminate()
                            usleep(200_000)
                            if process.isRunning {
                                kill(process.processIdentifier, SIGKILL)
                            }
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
                readGroup.wait()

                if timedOut.withLock({ $0 }), let timeoutSeconds {
                    finishOnce(.failure(MCRuntimeError.commandTimedOut(
                        binary: executableURL.lastPathComponent,
                        seconds: timeoutSeconds
                    )))
                    return
                }

                let stdout = String(data: stdoutAccumulator.withLock { $0 }, encoding: .utf8) ?? ""
                let stderr = String(data: stderrAccumulator.withLock { $0 }, encoding: .utf8) ?? ""
                finishOnce(.success(MCCommandOutput(
                    exitCode: process.terminationStatus,
                    stdout: stdout,
                    stderr: stderr
                )))
            }
        }
    }
}
