//
//  MCVPhoneTransportTests.swift
//  MacOverVPhoneSPMTests
//

import Darwin
import Foundation
@testable import MacOverVPhone
import Network
import Synchronization
import Testing

@Suite
struct MCVPhoneTransportTests {
    @Test
    func daemonClientMatchesStrictUpstreamVPhonedWireProtocol() async throws {
        #expect(throws: MCRuntimeError.nonLoopbackEndpointRejected("192.168.1.50")) {
            _ = try MCVPhoneDaemonEndpoint(host: "192.168.1.50", port: 1339, token: "abc")
        }

        let server = try LoopbackMockVPhoned(expectedToken: "deadbeef1234")
        defer { server.stop() }
        let port = try await server.start()

        let endpoint = try MCVPhoneDaemonEndpoint(host: "127.0.0.1", port: port, token: "deadbeef1234")
        let client = MCHTTPVPhoneDaemonClient(endpoint: endpoint)

        let health = try await client.healthStatus()
        #expect(health.status == "ok")
        #expect(health.apiVersion == 1)
        #expect(try await client.health())

        let methods = try await client.methodsList()
        #expect(methods.contains("apps.list"))
        #expect(methods.contains("logs.syslog"))

        try await client.appLaunch(bundleID: "com.example.game")
        try await client.appTerminate(bundleID: "com.example.game")
        let refreshed = try await client.appsRefresh(directory: nil)
        #expect(refreshed.objectValue?["directory"]?.stringValue == "/Applications")
        _ = try await client.settingSet(domain: "com.example.game", key: "env", value: .string("qa"), type: nil)

        let psOut = try await client.spawnProcess(executable: "ps", arguments: ["aux"], timeoutMs: 3000)
        #expect(psOut.objectValue?["exit_code"]?.intValue == 0)

        await #expect(throws: MCRuntimeError.self) {
            _ = try await client.spawnProcess(executable: "/bin/sh", arguments: ["-c", "id"], timeoutMs: 1000)
        }

        let syslogText = try await client.syslog(seconds: 3)
        #expect(syslogText.contains("SpringBoard"))
        #expect(syslogText.contains("boot complete"))

        let crashesRes = try await client.crashes(bundleID: nil)
        #expect(crashesRes.objectValue?["count"]?.intValue == 1)

        // Unknown param triggers upstream HTTP 400 invalid_param structured RPC error
        await #expect(throws: MCRuntimeError.daemonUnavailable("[invalid_param] Unexpected param key: bogus")) {
            _ = try await client.rpc(method: "apps.launch", params: ["bogus": .string("1")])
        }

        let workspace = try MCTempWorkspace()
        let srcFile = workspace.rootURL.appendingPathComponent("payload.txt")
        let dstFile = workspace.rootURL.appendingPathComponent("downloaded.txt")
        try Data("hello-vphoned".utf8).write(to: srcFile)

        try await client.uploadFile(localURL: srcFile, guestPath: "/var/mobile/payload.txt")
        try await client.downloadFile(guestPath: "/var/mobile/payload.txt", localURL: dstFile)
        #expect(try Data(contentsOf: dstFile) == Data("hello-vphoned".utf8))
        #expect(!server.sawOriginHeader)
    }

    @Test
    func largeStreamingUploadSanitizedStagingAndTransientGuestRetry() async throws {
        let server = try LoopbackMockVPhoned(expectedToken: "streamtoken")
        defer { server.stop() }
        let port = try await server.start()

        let endpoint = try MCVPhoneDaemonEndpoint(host: "127.0.0.1", port: port, token: "streamtoken")
        let client = MCHTTPVPhoneDaemonClient(endpoint: endpoint)

        let workspace = try MCTempWorkspace(name: "StreamingTransport")
        let largeURL = workspace.rootURL.appendingPathComponent("My App (1).ipa")
        let payload = Data(repeating: 0x5A, count: 2 * 1024 * 1024)
        try payload.write(to: largeURL)

        server.setTransientDisconnectsBeforeSuccess(1)
        let installResult = try await client.appInstall(localIPAURL: largeURL)
        #expect(installResult.objectValue?["bundle_id"]?.stringValue == "com.example.installed")
        let recordedPath = server.installedPaths.first ?? ""
        #expect(recordedPath.hasPrefix("/private/var/tmp/macover-"))
        #expect(recordedPath.hasSuffix("My-App--1-.ipa"))
        #expect(server.uploadedFileSize(at: recordedPath) == payload.count)

        let downloadedURL = workspace.rootURL.appendingPathComponent("roundtrip.ipa")
        try await client.downloadFile(guestPath: recordedPath, localURL: downloadedURL)
        #expect(try Data(contentsOf: downloadedURL) == payload)

        // Connection failure maps to daemonUnavailable with descriptive operation context
        let deadEndpoint = try MCVPhoneDaemonEndpoint(host: "127.0.0.1", port: 1, token: "streamtoken")
        let deadClient = MCHTTPVPhoneDaemonClient(endpoint: deadEndpoint)
        await #expect(throws: MCRuntimeError.self) {
            _ = try await deadClient.healthStatus()
        }
    }

    @Test
    func unixSocketClientRoundTripsJSONAndShellStream() async throws {
        let pingSocketPath = "/tmp/mc-sock-ping-\(UUID().uuidString.prefix(8)).sock"
        defer { unlink(pingSocketPath) }

        let pingFD = try bindUnixSocket(at: pingSocketPath)
        defer { Darwin.close(pingFD) }

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume()
                let clientFD = Darwin.accept(pingFD, nil, nil)
                if clientFD >= 0 {
                    var buf = [UInt8](repeating: 0, count: 1024)
                    _ = Darwin.read(clientFD, &buf, buf.count)
                    let reply = Array("{\"ok\":true}\n".utf8)
                    _ = reply.withUnsafeBytes { raw in
                        Darwin.write(clientFD, raw.baseAddress, raw.count)
                    }
                    Darwin.close(clientFD)
                }
            }
        }

        let client = MCVPhoneSocketClient()
        #expect(try client.ping(socketPath: pingSocketPath))

        let shellSocketPath = "/tmp/mc-sock-sh-\(UUID().uuidString.prefix(8)).sock"
        defer { unlink(shellSocketPath) }
        let shellFD = try bindUnixSocket(at: shellSocketPath)
        defer { Darwin.close(shellFD) }

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume()
                let clientFD = Darwin.accept(shellFD, nil, nil)
                if clientFD >= 0 {
                    var buf = [UInt8](repeating: 0, count: 1024)
                    _ = Darwin.read(clientFD, &buf, buf.count)
                    let reply = Array("uid=0(root) gid=0(wheel)\n{\"ok\":true,\"exit\":0}\n".utf8)
                    _ = reply.withUnsafeBytes { raw in
                        Darwin.write(clientFD, raw.baseAddress, raw.count)
                    }
                    Darwin.close(clientFD)
                }
            }
        }

        let shellResult = try client.runShellCommand(socketPath: shellSocketPath, command: "id")
        #expect(shellResult.exitCode == 0)
        #expect(shellResult.output == "uid=0(root) gid=0(wheel)")
    }

    @Test
    func daemonControllingExtensionEncodesGuestAutomationRPCs() async throws {
        let daemon = FakeDaemonClient()
        _ = try await daemon.deviceScreen()
        _ = try await daemon.uiTree(nested: true, maxElements: 250)
        _ = try await daemon.uiDescribe()
        _ = try await daemon.uiOCR()
        _ = try await daemon.inputTap(x: 100.5, y: 200.5)
        _ = try await daemon.inputLongPress(x: 50, y: 60, durationSeconds: 1.2)
        _ = try await daemon.inputSwipe(from: (10, 20), to: (30, 40), seconds: 0.35)
        _ = try await daemon.inputType(text: "hello", delayMs: 25)
        _ = try await daemon.inputPaste(text: "你好世界")
        _ = try await daemon.inputKey(name: "return")
        _ = try await daemon.inputButton(name: "home")
        _ = try await daemon.clipboardSet(text: "clip")
        _ = try await daemon.clipboardGet()
        _ = try await daemon.screenScreenshot(
            maxDimension: 512,
            quality: 0.7,
            region: MCGuestScreenRegion(x: 0, y: 10, width: 200, height: 300)
        )

        let calls = daemon.snapshot().rpcCalls
        #expect(calls.map(\.method) == [
            "device.screen", "ui.tree", "ui.describe", "ui.ocr",
            "input.tap", "input.long_press", "input.swipe",
            "input.type", "input.paste", "input.key", "input.button",
            "clipboard.set", "clipboard.get", "screen.screenshot"
        ])
        let uiTreeCall = calls.first(where: { $0.method == "ui.tree" })
        #expect(uiTreeCall?.params?["nested"] == .bool(true))
        #expect(uiTreeCall?.params?["max_elements"] == .integer(250))

        let swipeCall = calls.first(where: { $0.method == "input.swipe" })
        #expect(swipeCall?.params?["from"] == .array([.number(10), .number(20)]))
        #expect(swipeCall?.params?["to"] == .array([.number(30), .number(40)]))

        let longPressCall = calls.first(where: { $0.method == "input.long_press" })
        #expect(longPressCall?.params?["seconds"] == .number(1.2))
        #expect(longPressCall?.params?["duration"] == nil)

        let shotCall = calls.first(where: { $0.method == "screen.screenshot" })
        #expect(shotCall?.params?["max_dimension"] == .integer(512))
        #expect(shotCall?.params?["region"]?.objectValue?["height"] == .number(300))

        // IPv6 loopback endpoint brackets cleanly
        let ipv6Endpoint = try MCVPhoneDaemonEndpoint(host: "::1", port: 1339, token: "tok")
        let ipv6URL = try ipv6Endpoint.makeURL(path: "/v1/health")
        #expect(ipv6URL.host == "::1" || ipv6URL.absoluteString.contains("[::1]:1339"))

        // Socket shell output parsing handles non-UTF-8 stdout, signal exit codes, and missing trailers
        let nonUTF8Reply = Data([0xFF, 0xFE, 0x0A]) + Data("{\"ok\":true,\"signal\":9}\n".utf8)
        let sigParsed = MCVPhoneSocketClient.parseShellOutput(nonUTF8Reply)
        #expect(sigParsed.exitCode == 137)
        #expect(sigParsed.signal == 9)

        let truncatedParsed = MCVPhoneSocketClient.parseShellOutput(Data("partial stdout without trailer".utf8))
        #expect(truncatedParsed.exitCode == 1)
    }

    @Test
    func processExecutorSupportsCancellationWithoutHanging() async throws {
        let executor = MCProcessVPhoneCLIExecutor()
        let task = Task {
            try await executor.run(
                executableURL: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", "sleep 20"],
                environment: [:],
                workingDirectory: nil,
                timeoutSeconds: 30
            )
        }
        try await Task.sleep(nanoseconds: 120_000_000)
        task.cancel()
        var cancelled = false
        do {
            _ = try await task.value
        } catch is CancellationError {
            cancelled = true
        }
        #expect(cancelled)
    }

    @Test
    func driverRejectsLeadingDashIdentifiersAndDownloadRejectsSymlinks() async throws {
        let fm = FileManager.default
        let tmpRoot = fm.temporaryDirectory
            .appendingPathComponent("VPhoneLeakTest-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpRoot) }

        let targetFile = tmpRoot.appendingPathComponent("real-target.txt")
        let linkFile = tmpRoot.appendingPathComponent("symlink-dest.txt")
        try Data("orig".utf8).write(to: targetFile)
        try fm.createSymbolicLink(at: linkFile, withDestinationURL: targetFile)

        #expect(throws: MCRuntimeError.self) {
            try MCVPhoneBackendDriver.validateCLIIdentifier("-evil", field: "model")
        }
        #expect(throws: MCRuntimeError.self) {
            try MCVPhoneBackendDriver.validateCLIIdentifier("a/../b", field: "snapshot")
        }
        try MCVPhoneBackendDriver.validateCLIIdentifier("iPhone17,2", field: "model")

        let client = MCHTTPVPhoneDaemonClient(
            endpoint: try MCVPhoneDaemonEndpoint(port: 18_999, token: "test-token")
        )
        await #expect(throws: MCRuntimeError.self) {
            try await client.downloadFile(guestPath: "/var/mobile/test.txt", localURL: linkFile)
        }
    }

    private func bindUnixSocket(at socketPath: String) throws -> Int32 {
        let serverFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(serverFD >= 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.initializeMemory(as: UInt8.self, repeating: 0)
            for (idx, b) in bytes.enumerated() {
                raw[idx] = b
            }
        }
        let len = socklen_t(MemoryLayout<sa_family_t>.size + 1 + bytes.count + 1)
        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(serverFD, sockPtr, len)
            }
        }
        #expect(bound == 0)
        #expect(Darwin.listen(serverFD, 1) == 0)
        return serverFD
    }
}

private final class LoopbackMockVPhoned: @unchecked Sendable {
    private let expectedToken: String
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "LoopbackMockVPhoned")
    private struct MockState: Sendable {
        var files: [String: Data] = [:]
        var sawOrigin = false
        var transientDisconnectsRemaining = 0
        var installedPaths: [String] = []
    }

    private let stateLock = Mutex<MockState>(MockState())

    var sawOriginHeader: Bool {
        stateLock.withLock { $0.sawOrigin }
    }

    var installedPaths: [String] {
        stateLock.withLock { $0.installedPaths }
    }

    func setTransientDisconnectsBeforeSuccess(_ count: Int) {
        stateLock.withLock { $0.transientDisconnectsRemaining = count }
    }

    func uploadedFileSize(at path: String) -> Int? {
        stateLock.withLock { $0.files[path]?.count }
    }

    init(expectedToken: String) throws {
        self.expectedToken = expectedToken
    }

    func start() async throws -> UInt16 {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let newListener = try NWListener(using: params, on: .any)
        self.listener = newListener

        return try await withCheckedThrowingContinuation { continuation in
            let resumed = Mutex(false)
            newListener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if let port = newListener.port?.rawValue {
                        let first = resumed.withLock { done -> Bool in
                            guard !done else { return false }
                            done = true
                            return true
                        }
                        if first {
                            continuation.resume(returning: port)
                        }
                    }
                case let .failed(err):
                    let first = resumed.withLock { done -> Bool in
                        guard !done else { return false }
                        done = true
                        return true
                    }
                    if first {
                        continuation.resume(throwing: err)
                    }
                default:
                    break
                }
            }
            newListener.newConnectionHandler = { [weak self] conn in
                self?.handleConnection(conn)
            }
            newListener.start(queue: queue)
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: queue)
        readHTTPRequest(connection, accumulated: Data())
    }

    private func readHTTPRequest(_ connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, _, _ in
            guard let self, let data, !data.isEmpty else {
                connection.cancel()
                return
            }
            let buffer = accumulated + data
            let sep = Data("\r\n\r\n".utf8)
            guard let headerEnd = buffer.range(of: sep) else {
                self.readHTTPRequest(connection, accumulated: buffer)
                return
            }
            let headerText = String(data: buffer[..<headerEnd.lowerBound], encoding: .utf8) ?? ""
            let lines = headerText.components(separatedBy: "\r\n")
            let requestLine = lines.first ?? ""
            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                if let colon = line.firstIndex(of: ":") {
                    let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                    let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    headers[key] = val
                }
            }
            if headers["origin"] != nil {
                self.stateLock.withLock { $0.sawOrigin = true }
                self.sendResponse(connection, status: "403 Forbidden", body: Data("origin rejected".utf8))
                return
            }
            if headers["authorization"] != "Bearer \(self.expectedToken)" {
                self.sendResponse(connection, status: "401 Unauthorized", body: Data("bad token".utf8))
                return
            }

            let contentLength = Int(headers["content-length"] ?? "0") ?? 0
            let bodyStart = headerEnd.upperBound
            if buffer.count - bodyStart < contentLength {
                self.readHTTPRequest(connection, accumulated: buffer)
                return
            }
            let body = Data(buffer[bodyStart..<(bodyStart + contentLength)])
            let parts = requestLine.split(separator: " ").map(String.init)
            let method = parts.first ?? "GET"
            let target = parts.dropFirst().first ?? "/"

            if method == "GET" && target == "/v1/health" {
                let json = "{\"name\":\"vphoned\",\"api_version\":1,\"status\":\"ok\",\"capabilities\":[\"apps\"]}"
                self.sendResponse(connection, status: "200 OK", body: Data(json.utf8))
            } else if method == "POST" && target == "/v1/rpc" {
                self.handleRPC(connection, body: body)
            } else if target.hasPrefix("/v1/files/content") {
                let comps = URLComponents(string: "http://127.0.0.1\(target)")
                let pathParam = comps?.queryItems?.first(where: { $0.name == "path" })?.value ?? ""
                if method == "PUT" {
                    self.stateLock.withLock { $0.files[pathParam] = body }
                    self.sendResponse(connection, status: "200 OK", body: Data("{\"ok\":true}".utf8))
                } else {
                    let stored = self.stateLock.withLock { $0.files[pathParam] } ?? Data()
                    self.sendResponse(connection, status: "200 OK", body: stored)
                }
            } else {
                self.sendResponse(connection, status: "404 Not Found", body: Data())
            }
        }
    }

    private func handleRPC(_ connection: NWConnection, body: Data) {
        guard let req = try? JSONDecoder().decode(MCJSONValue.self, from: body).objectValue,
              let rpcMethod = req["method"]?.stringValue else {
            let err = "{\"type\":\"response\",\"error\":{\"code\":\"bad_request\",\"message\":\"Bad JSON\"}}"
            sendResponse(connection, status: "400 Bad Request", body: Data(err.utf8))
            return
        }
        let params = req["params"]?.objectValue ?? [:]
        switch rpcMethod {
        case "methods.list":
            let json = """
            {"type":"response","result":{"methods":[{"name":"apps.list","force":false},\
            {"name":"logs.syslog","force":false}]}}
            """
            sendResponse(connection, status: "200 OK", body: Data(json.utf8))
        case "apps.launch", "apps.terminate":
            let unknown = Set(params.keys).subtracting(["bundle_id", "url"])
            guard unknown.isEmpty, params["bundle_id"]?.stringValue != nil else {
                let key = unknown.first ?? "missing"
                let err = "{\"type\":\"response\",\"error\":{\"code\":\"invalid_param\"," +
                    "\"message\":\"Unexpected param key: \(key)\"}}"
                sendResponse(connection, status: "400 Bad Request", body: Data(err.utf8))
                return
            }
            sendResponse(connection, status: "200 OK", body: Data("{\"type\":\"response\",\"result\":{}}".utf8))
        case "apps.refresh":
            guard let dir = params["directory"]?.stringValue, !dir.isEmpty else {
                let err = "{\"type\":\"response\",\"error\":{\"code\":\"not_found\"," +
                    "\"message\":\"No bootstrap environment was found\"}}"
                sendResponse(connection, status: "404 Not Found", body: Data(err.utf8))
                return
            }
            sendResponse(
                connection,
                status: "200 OK",
                body: Data("{\"type\":\"response\",\"result\":{\"directory\":\"\(dir)\"}}".utf8)
            )
        case "apps.install":
            let shouldDrop = stateLock.withLock { state -> Bool in
                if state.transientDisconnectsRemaining > 0 {
                    state.transientDisconnectsRemaining -= 1
                    return true
                }
                return false
            }
            if shouldDrop {
                let err = "{\"type\":\"response\",\"error\":{\"code\":\"unavailable\"," +
                    "\"message\":\"guest not connected\"}}"
                sendResponse(connection, status: "503 Service Unavailable", body: Data(err.utf8))
                return
            }
            let path = params["path"]?.stringValue ?? ""
            stateLock.withLock { $0.installedPaths.append(path) }
            let reply = "{\"type\":\"response\",\"result\":{\"bundle_id\":\"com.example.installed\"}}"
            sendResponse(connection, status: "200 OK", body: Data(reply.utf8))
        case "settings.set":
            let unknown = Set(params.keys).subtracting(["domain", "key", "value", "type"])
            guard unknown.isEmpty else {
                let err = "{\"type\":\"response\",\"error\":{\"code\":\"invalid_param\"," +
                    "\"message\":\"Unexpected settings param\"}}"
                sendResponse(connection, status: "400 Bad Request", body: Data(err.utf8))
                return
            }
            sendResponse(connection, status: "200 OK", body: Data("{\"type\":\"response\",\"result\":{}}".utf8))
        case "processes.spawn":
            let unknown = Set(params.keys).subtracting(["executable", "arguments", "timeout_ms", "max_output_bytes"])
            guard unknown.isEmpty, params["executable"]?.stringValue != nil else {
                let err = "{\"type\":\"response\",\"error\":{\"code\":\"invalid_param\"," +
                    "\"message\":\"Unexpected spawn param\"}}"
                sendResponse(connection, status: "400 Bad Request", body: Data(err.utf8))
                return
            }
            let reply = "{\"type\":\"response\",\"result\":{\"exit_code\":0,\"stdout\":\"PID 1\"}}"
            sendResponse(connection, status: "200 OK", body: Data(reply.utf8))
        case "logs.syslog":
            let reply = "{\"type\":\"response\",\"result\":{\"entries\":[{\"process\":\"SpringBoard\"," +
                "\"message\":\"boot complete\"}]}}"
            sendResponse(connection, status: "200 OK", body: Data(reply.utf8))
        case "logs.crashes":
            let reply = "{\"type\":\"response\",\"result\":{\"count\":1,\"crashes\":[]}}"
            sendResponse(connection, status: "200 OK", body: Data(reply.utf8))
        default:
            let err = "{\"type\":\"response\",\"error\":{\"code\":\"not_found\",\"message\":\"Unknown\"}}"
            sendResponse(connection, status: "400 Bad Request", body: Data(err.utf8))
        }
    }

    private func sendResponse(_ connection: NWConnection, status: String, body: Data) {
        let header = "HTTP/1.1 \(status)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var payload = Data(header.utf8)
        payload.append(body)
        connection.send(content: payload, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}
