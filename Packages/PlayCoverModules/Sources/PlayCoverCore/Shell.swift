//
//  Shell.swift
//  PlayCover
//

import AppKit
import Foundation

public class Shell {
    public init() {}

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
        if !environment.isEmpty {
            var merged = ProcessInfo.processInfo.environment
            for (key, value) in environment {
                merged[key] = value
            }
            process.environment = merged
        }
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

    public static func signMacho(_ binary: URL) throws {
        try run("/usr/bin/codesign", "-fs-", binary.path)
    }

    public static func signAppWith(_ exec: URL, entitlements: URL) throws {
        try run("/usr/bin/codesign", "-fs-", exec.deletingLastPathComponent().path,
                "--deep", "--entitlements", entitlements.path)
    }

    public static func signApp(_ exec: URL) throws {
        try run("/usr/bin/codesign", "-fs-", exec.deletingLastPathComponent().path,
                "--deep", "--preserve-metadata=entitlements")
    }

    public static func verifyAppSignature(_ bundleURL: URL) throws {
        try run("/usr/bin/codesign", "--verify", "--deep", "--strict", bundleURL.path)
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
        try run("/usr/bin/defaults", "write", bundleID,
                "MetalForceHudEnabled", "-bool", String(enabled))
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
            let upperKey = key.uppercased()
            if upperKey == "MACOVER_AUTOMATION_TOKEN"
                || upperKey.contains("TOKEN")
                || upperKey.contains("SECRET") {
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

    public static func lldb(
        _ url: URL,
        withTerminalWindow: Bool = false,
        environment: [String: String] = [:],
        onExit: (@Sendable (Bool) -> Void)? = nil
    ) throws {
        guard !url.path.isEmpty, !containsControlCharacters(url.path) else {
            throw PlayCoverError.appCorrupted
        }
        let sanitizedEnv = environment.filter { key, value in
            isValidEnvKey(key) && !containsControlCharacters(value)
        }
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
