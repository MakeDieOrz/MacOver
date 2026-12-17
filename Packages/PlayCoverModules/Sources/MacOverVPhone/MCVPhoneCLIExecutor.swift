//
//  MCVPhoneCLIExecutor.swift
//  MacOverVPhone
//

import Darwin
import Foundation
import PlayCoverCore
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

    public init() {}

    public func run(
        executableURL: URL,
        arguments: [String],
        environment: [String: String] = [:],
        workingDirectory: URL? = nil,
        timeoutSeconds: TimeInterval? = 120
    ) async throws -> MCCommandOutput {
        let result = try await Shell.runBounded(
            executableURL: executableURL,
            arguments: arguments,
            environment: environment,
            workingDirectory: workingDirectory,
            timeoutSeconds: timeoutSeconds,
            maxStreamBytes: Self.maxStreamBytes
        )
        if result.timedOut, let timeoutSeconds {
            throw MCRuntimeError.commandTimedOut(
                binary: executableURL.lastPathComponent,
                seconds: timeoutSeconds
            )
        }
        return MCCommandOutput(exitCode: result.exitCode, stdout: result.stdout, stderr: result.stderr)
    }
}
