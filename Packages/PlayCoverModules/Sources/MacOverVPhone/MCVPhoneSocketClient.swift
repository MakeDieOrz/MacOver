//
//  MCVPhoneSocketClient.swift
//  MacOverVPhone
//

import Darwin
import Foundation

public protocol MCVPhoneSocketControlling: Sendable {
    func sendRequest(
        socketPath: String,
        payload: [String: MCJSONValue],
        timeoutSeconds: TimeInterval
    ) throws -> MCJSONValue
    func ping(socketPath: String) throws -> Bool
    func rpc(
        socketPath: String,
        method: String,
        params: [String: MCJSONValue]?,
        timeoutSeconds: TimeInterval
    ) throws -> MCJSONValue
    func runShellCommand(
        socketPath: String,
        command: String,
        program: String?,
        timeoutSeconds: TimeInterval
    ) throws -> MCVPhoneShellResult
    func screenshot(socketPath: String, outputPath: String?) throws -> MCJSONValue
    func displayGeometry(socketPath: String) throws -> MCJSONValue
}

public extension MCVPhoneSocketControlling {
    func rpc(
        socketPath: String,
        method: String,
        params: [String: MCJSONValue]? = nil,
        timeoutSeconds: TimeInterval = 30
    ) throws -> MCJSONValue {
        var payload: [String: MCJSONValue] = [
            "t": .string("rpc"),
            "method": .string(method)
        ]
        if let params {
            payload["params"] = .object(params)
        }
        let response = try sendRequest(
            socketPath: socketPath,
            payload: payload,
            timeoutSeconds: timeoutSeconds
        )
        if response.objectValue?["ok"]?.boolValue == false {
            let reason = response.objectValue?["error"]?.stringValue ?? "vphone.sock rpc \(method) failed"
            throw MCRuntimeError.socketError(reason)
        }
        return response.objectValue?["result"] ?? response
    }

    func screenshot(socketPath: String, outputPath: String? = nil) throws -> MCJSONValue {
        var payload: [String: MCJSONValue] = ["t": .string("screenshot")]
        if let outputPath, !outputPath.isEmpty {
            payload["path"] = .string(outputPath)
        }
        return try sendRequest(socketPath: socketPath, payload: payload, timeoutSeconds: 15)
    }

    func displayGeometry(socketPath: String) throws -> MCJSONValue {
        try sendRequest(socketPath: socketPath, payload: ["t": .string("display.geometry")], timeoutSeconds: 10)
    }
}

public final class MCVPhoneSocketClient: MCVPhoneSocketControlling, Sendable {
    public init() {}

    public func ping(socketPath: String) throws -> Bool {
        let response = try sendRequest(
            socketPath: socketPath,
            payload: ["t": .string("ping")],
            timeoutSeconds: 3
        )
        if let ok = response.objectValue?["ok"]?.boolValue {
            return ok
        }
        return true
    }

    public func sendRequest(
        socketPath: String,
        payload: [String: MCJSONValue],
        timeoutSeconds: TimeInterval = 10
    ) throws -> MCJSONValue {
        let fd = try connectUnixSocket(socketPath: socketPath)
        defer { Darwin.close(fd) }

        var requestData = try JSONEncoder().encode(MCJSONValue.object(payload))
        requestData.append(0x0A)
        try writeAll(requestData, to: fd)

        let timeoutMs = Int32(max(100, Int(timeoutSeconds * 1000)))
        var responseData = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)

        while true {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let pollStatus = Darwin.poll(&pfd, 1, timeoutMs)
            if pollStatus < 0 {
                if errno == EINTR { continue }
                throw MCRuntimeError.socketError("poll() failed with errno \(errno)")
            }
            if pollStatus == 0 {
                throw MCRuntimeError.socketError("Timed out waiting for vphone.sock response")
            }

            let bytesRead = Darwin.read(fd, &buffer, buffer.count)
            if bytesRead < 0 {
                if errno == EINTR { continue }
                throw MCRuntimeError.socketError("read() failed with errno \(errno)")
            }
            if bytesRead == 0 {
                break
            }
            responseData.append(contentsOf: buffer[0..<bytesRead])
            if let newlineIdx = responseData.firstIndex(of: 0x0A) {
                responseData = Data(responseData[..<newlineIdx])
                break
            }
        }

        guard !responseData.isEmpty else {
            throw MCRuntimeError.socketError("Empty response from vphone.sock")
        }
        return try JSONDecoder().decode(MCJSONValue.self, from: responseData)
    }

    public func runShellCommand(
        socketPath: String,
        command: String,
        program: String? = nil,
        timeoutSeconds: TimeInterval = 60
    ) throws -> MCVPhoneShellResult {
        let trimmedCmd = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCmd.isEmpty else {
            throw MCRuntimeError.invalidArguments("Shell command cannot be empty.")
        }

        let fd = try connectUnixSocket(socketPath: socketPath)
        defer { Darwin.close(fd) }

        var header: [String: MCJSONValue] = ["t": .string("shell")]
        if let program, !program.isEmpty {
            header["program"] = .string(program)
        }
        var headerData = try JSONEncoder().encode(MCJSONValue.object(header))
        headerData.append(0x0A)
        try writeAll(headerData, to: fd)

        let scriptLine = "\(trimmedCmd)\n"
        try writeAll(Data(scriptLine.utf8), to: fd)
        Darwin.shutdown(fd, SHUT_WR)

        let deadline = Date().addingTimeInterval(max(1, timeoutSeconds))
        var rawData = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)

        while true {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else {
                throw MCRuntimeError.commandTimedOut(binary: "vphone.sock/shell", seconds: timeoutSeconds)
            }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let waitMs = Int32(max(50, min(Int(remaining * 1000), 60_000)))
            let pollStatus = Darwin.poll(&pfd, 1, waitMs)
            if pollStatus < 0 {
                if errno == EINTR { continue }
                throw MCRuntimeError.socketError("poll() failed with errno \(errno)")
            }
            if pollStatus == 0 {
                throw MCRuntimeError.commandTimedOut(binary: "vphone.sock/shell", seconds: timeoutSeconds)
            }

            let bytesRead = Darwin.read(fd, &buffer, buffer.count)
            if bytesRead < 0 {
                if errno == EINTR { continue }
                throw MCRuntimeError.socketError("read() failed with errno \(errno)")
            }
            if bytesRead == 0 {
                break
            }
            rawData.append(contentsOf: buffer[0..<bytesRead])
        }

        return Self.parseShellOutput(rawData)
    }

    private static func parseShellOutput(_ data: Data) -> MCVPhoneShellResult {
        let text = String(data: data, encoding: .utf8) ?? ""
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        while let last = lines.last, last.isEmpty {
            lines.removeLast()
        }

        if let lastLine = lines.last,
           let jsonData = lastLine.data(using: .utf8),
           let trailer = try? JSONDecoder().decode(MCJSONValue.self, from: jsonData).objectValue,
           trailer["ok"]?.boolValue != nil {
            lines.removeLast()
            let outputText = lines.joined(separator: "\n")
            if trailer["ok"]?.boolValue == true {
                let exitCode = Int32(trailer["exit"]?.intValue ?? 0)
                let signal = trailer["signal"]?.intValue.map { Int32($0) }
                return MCVPhoneShellResult(output: outputText, exitCode: exitCode, signal: signal)
            } else {
                let errMsg = trailer["error"]?.stringValue ?? "Guest shell error"
                let combined = outputText.isEmpty ? errMsg : "\(outputText)\n\(errMsg)"
                return MCVPhoneShellResult(output: combined, exitCode: 1, signal: nil)
            }
        }

        return MCVPhoneShellResult(output: text, exitCode: 0, signal: nil)
    }

    private func connectUnixSocket(socketPath: String) throws -> Int32 {
        let pathBytes = Array(socketPath.utf8)
        let maxSunPath = MemoryLayout.size(ofValue: sockaddr_un().sun_path)
        guard !pathBytes.isEmpty, pathBytes.count < maxSunPath else {
            throw MCRuntimeError.socketError("Unix socket path is empty or exceeds \(maxSunPath - 1) bytes.")
        }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw MCRuntimeError.socketError("socket() failed with errno \(errno)")
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { rawPtr in
            rawPtr.initializeMemory(as: UInt8.self, repeating: 0)
            for (index, byte) in pathBytes.enumerated() {
                rawPtr[index] = byte
            }
        }

        let addrLen = socklen_t(MemoryLayout<sa_family_t>.size + 1 + pathBytes.count + 1)
        let connectResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, addrLen)
            }
        }
        guard connectResult == 0 else {
            let err = errno
            Darwin.close(fd)
            throw MCRuntimeError.socketError("connect(\(socketPath)) failed with errno \(err)")
        }
        return fd
    }

    private func writeAll(_ data: Data, to fd: Int32) throws {
        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var offset = 0
            while offset < rawBuf.count {
                let written = Darwin.write(fd, base.advanced(by: offset), rawBuf.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw MCRuntimeError.socketError("write() failed with errno \(errno)")
                }
                if written == 0 {
                    throw MCRuntimeError.socketError("Socket closed while writing request")
                }
                offset += written
            }
        }
    }
}
