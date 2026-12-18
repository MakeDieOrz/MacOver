//
//  MCVPhoneDaemonClient.swift
//  MacOverVPhone
//

import Foundation
import PlayCoverCore

public struct MCVPhoneDaemonEndpoint: Equatable, Sendable {
    public let host: String
    public let port: UInt16
    public let token: String

    public init(host: String = "127.0.0.1", port: UInt16, token: String) throws {
        var normalized = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized == "[::1]" {
            normalized = "::1"
        }
        guard normalized == "127.0.0.1" || normalized == "localhost" || normalized == "::1" else {
            throw MCRuntimeError.nonLoopbackEndpointRejected(host)
        }
        self.host = normalized
        self.port = port
        self.token = token
    }

    public func makeURL(path: String, queryItems: [URLQueryItem] = []) throws -> URL {
        var components = URLComponents()
        components.scheme = "http"
        components.host = host.contains(":") ? "[\(host)]" : host
        components.port = Int(port)
        components.path = path.hasPrefix("/") ? path : "/\(path)"
        if !queryItems.isEmpty {
            components.queryItems = queryItems
        }
        guard let url = components.url else {
            throw MCRuntimeError.daemonUnavailable("Invalid daemon URL path: \(path)")
        }
        return url
    }
}

public struct MCGuestScreenRegion: Equatable, Sendable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

public protocol MCVPhoneDaemonControlling: Sendable {
    func healthStatus() async throws -> MCVPhoneHealthStatus
    func health() async throws -> Bool
    func methodsList() async throws -> Set<String>
    func rpc(
        method: String,
        params: [String: MCJSONValue]?,
        timeoutInterval: TimeInterval?
    ) async throws -> MCJSONValue
    func rpc(method: String, params: [String: MCJSONValue]?) async throws -> MCJSONValue
    func appsList(filter: String?) async throws -> [MCGuestAppInfo]
    func appsRefresh(directory: String?) async throws -> MCJSONValue
    func appInstall(localIPAURL: URL) async throws -> MCJSONValue
    func appLaunch(bundleID: String) async throws
    func appTerminate(bundleID: String) async throws
    func appUninstall(bundleID: String) async throws -> MCJSONValue
    func appInfo(bundleID: String) async throws -> MCJSONValue
    func foregroundApp() async throws -> MCJSONValue
    func uploadFile(localURL: URL, guestPath: String, mode: String?) async throws
    func downloadFile(guestPath: String, localURL: URL) async throws
    func spawnProcess(executable: String, arguments: [String], timeoutMs: Int?) async throws -> MCJSONValue
    func evalScript(source: String, timeoutMs: Int?) async throws -> MCJSONValue
    func settingGet(domain: String, key: String?) async throws -> MCJSONValue
    func settingSet(domain: String, key: String, value: MCJSONValue, type: String?) async throws -> MCJSONValue
    func settingDelete(domain: String, key: String) async throws -> MCJSONValue
    func installCA(pemData: Data, admin: Bool) async throws
    func listCAs() async throws -> MCJSONValue
    func removeCA(sha256: String) async throws
    func syslog(seconds: Int) async throws -> String
    func crashes(bundleID: String?) async throws -> MCJSONValue
    func crashContent(path: String) async throws -> MCJSONValue
}

public extension MCVPhoneDaemonControlling {
    func rpc(method: String, params: [String: MCJSONValue]? = nil) async throws -> MCJSONValue {
        try await rpc(method: method, params: params, timeoutInterval: nil)
    }

    func health() async throws -> Bool {
        try await healthStatus().status.lowercased() == "ok"
    }

    func methodsList() async throws -> Set<String> {
        let result = try await rpc(method: "methods.list", params: nil, timeoutInterval: 15)
        let items = result.arrayValue
            ?? result.objectValue?["methods"]?.arrayValue
            ?? []
        var names = Set<String>()
        for item in items {
            if let methodName = item.stringValue {
                names.insert(methodName)
            } else if let objName = item.objectValue?["name"]?.stringValue {
                names.insert(objName)
            }
        }
        return names
    }

    func appsList() async throws -> [MCGuestAppInfo] {
        try await appsList(filter: nil)
    }

    func appsList(filter: String? = nil) async throws -> [MCGuestAppInfo] {
        var params: [String: MCJSONValue]?
        if let filter, !filter.isEmpty {
            params = ["filter": .string(filter)]
        }
        let result = try await rpc(method: "apps.list", params: params)
        let items = result.arrayValue
            ?? result.objectValue?["apps"]?.arrayValue
            ?? []
        return items.compactMap { item -> MCGuestAppInfo? in
            guard let object = item.objectValue else { return nil }
            let bundleID = object["bundle_id"]?.stringValue
                ?? object["bundleIdentifier"]?.stringValue
                ?? object["identifier"]?.stringValue
            guard let bundleID, !bundleID.isEmpty else { return nil }
            let name = object["name"]?.stringValue
                ?? object["displayName"]?.stringValue
                ?? bundleID
            let version = object["version"]?.stringValue
            let appType = object["type"]?.stringValue ?? object["appType"]?.stringValue
            return MCGuestAppInfo(
                bundleIdentifier: bundleID,
                name: name,
                version: version,
                appType: appType
            )
        }
    }

    func appsRefresh(directory: String? = nil) async throws -> MCJSONValue {
        if let directory, !directory.isEmpty {
            return try await rpc(
                method: "apps.refresh",
                params: ["directory": .string(directory)],
                timeoutInterval: 180
            )
        }
        do {
            return try await rpc(method: "apps.refresh", params: nil, timeoutInterval: 180)
        } catch let MCRuntimeError.daemonUnavailable(reason)
            where reason.contains("No bootstrap environment was found") {
            return try await rpc(
                method: "apps.refresh",
                params: ["directory": .string("/Applications")],
                timeoutInterval: 180
            )
        }
    }

    func appInstall(localIPAURL: URL) async throws -> MCJSONValue {
        let sanitizedName = MCHTTPVPhoneDaemonClient.sanitizeGuestIPAFilename(localIPAURL.lastPathComponent)
        let guestTempPath = "/private/var/tmp/macover-\(UUID().uuidString)-\(sanitizedName)"
        try await uploadFile(localURL: localIPAURL, guestPath: guestTempPath, mode: nil)
        do {
            return try await rpc(
                method: "apps.install",
                params: ["path": .string(guestTempPath)],
                timeoutInterval: 600
            )
        } catch {
            _ = try? await rpc(
                method: "files.delete",
                params: ["path": .string(guestTempPath)],
                timeoutInterval: 10
            )
            throw error
        }
    }

    func appLaunch(bundleID: String) async throws {
        _ = try await rpc(method: "apps.launch", params: ["bundle_id": .string(bundleID)])
    }

    func appTerminate(bundleID: String) async throws {
        _ = try await rpc(method: "apps.terminate", params: ["bundle_id": .string(bundleID)])
    }

    func appUninstall(bundleID: String) async throws -> MCJSONValue {
        try await rpc(
            method: "apps.uninstall",
            params: [
                "bundle_id": .string(bundleID),
                "force": .bool(true)
            ],
            timeoutInterval: 120
        )
    }

    func appInfo(bundleID: String) async throws -> MCJSONValue {
        try await rpc(method: "apps.info", params: ["bundle_id": .string(bundleID)])
    }

    func foregroundApp() async throws -> MCJSONValue {
        try await rpc(method: "apps.foreground", params: nil)
    }

    func uploadFile(localURL: URL, guestPath: String) async throws {
        try await uploadFile(localURL: localURL, guestPath: guestPath, mode: nil)
    }

    func spawnProcess(command: [String], timeoutMs: Int? = nil) async throws -> MCJSONValue {
        guard let executable = command.first, !executable.isEmpty else {
            throw MCRuntimeError.invalidArguments("Command executable cannot be empty.")
        }
        return try await spawnProcess(
            executable: executable,
            arguments: Array(command.dropFirst()),
            timeoutMs: timeoutMs
        )
    }

    func spawnProcess(
        executable: String,
        arguments: [String],
        timeoutMs: Int? = nil
    ) async throws -> MCJSONValue {
        let normalizedExec = URL(fileURLWithPath: executable).lastPathComponent
        guard MCHTTPVPhoneDaemonClient.allowedSpawnExecutables.contains(normalizedExec) else {
            let allowed = MCHTTPVPhoneDaemonClient.allowedSpawnExecutables.sorted().joined(separator: ", ")
            throw MCRuntimeError.invalidArguments(
                "vphoned processes.spawn only allows [\(allowed)], not '\(executable)'."
            )
        }
        var params: [String: MCJSONValue] = [
            "executable": .string(normalizedExec),
            "arguments": .array(arguments.map { .string($0) })
        ]
        if let timeoutMs {
            let clamped = max(100, min(timeoutMs, 10_000))
            params["timeout_ms"] = .integer(Int64(clamped))
        }
        return try await rpc(method: "processes.spawn", params: params)
    }

    func evalScript(source: String, timeoutMs: Int? = nil) async throws -> MCJSONValue {
        var params: [String: MCJSONValue] = ["source": .string(source)]
        var rpcTimeout: TimeInterval?
        if let timeoutMs {
            let clamped = max(1_000, min(timeoutMs, 600_000))
            params["timeout_ms"] = .integer(Int64(clamped))
            rpcTimeout = TimeInterval(clamped) / 1000.0 + 30
        }
        return try await rpc(method: "script.eval", params: params, timeoutInterval: rpcTimeout)
    }

    func settingGet(domain: String, key: String? = nil) async throws -> MCJSONValue {
        var params: [String: MCJSONValue] = ["domain": .string(domain)]
        if let key, !key.isEmpty {
            params["key"] = .string(key)
        }
        return try await rpc(method: "settings.get", params: params)
    }

    func settingSet(
        domain: String,
        key: String,
        value: MCJSONValue,
        type: String? = nil
    ) async throws -> MCJSONValue {
        var params: [String: MCJSONValue] = [
            "domain": .string(domain),
            "key": .string(key),
            "value": value
        ]
        if let type, !type.isEmpty {
            params["type"] = .string(type)
        }
        return try await rpc(method: "settings.set", params: params)
    }

    func settingDelete(domain: String, key: String) async throws -> MCJSONValue {
        try await rpc(method: "settings.delete", params: [
            "domain": .string(domain),
            "key": .string(key)
        ])
    }

    func installCA(pemData: Data, admin: Bool = false) async throws {
        guard pemData.count <= MCHTTPVPhoneDaemonClient.maxCAPEMBytes else {
            throw MCRuntimeError.invalidArguments(
                "CA PEM exceeds vphoned 64 KiB single-certificate limit."
            )
        }
        guard let pem = String(data: pemData, encoding: .utf8), !pem.isEmpty else {
            throw MCRuntimeError.invalidArguments("Invalid PEM certificate data.")
        }
        _ = try await rpc(method: "security.ca_install", params: [
            "pem": .string(pem),
            "admin": .bool(admin),
            "force": .bool(true)
        ])
    }

    func listCAs() async throws -> MCJSONValue {
        try await rpc(method: "security.ca_list", params: nil)
    }

    func removeCA(sha256: String) async throws {
        _ = try await rpc(method: "security.ca_remove", params: [
            "sha256": .string(sha256),
            "force": .bool(true)
        ])
    }

    func syslog(seconds: Int = 5) async throws -> String {
        let clamped = max(1, min(seconds, 60))
        let result = try await rpc(method: "logs.syslog", params: [
            "seconds": .number(Double(clamped))
        ])
        if let text = result.stringValue {
            return text
        }
        if let entries = result.objectValue?["entries"]?.arrayValue {
            return entries.map(MCHTTPVPhoneDaemonClient.formatSyslogEntry).joined(separator: "\n")
        }
        if let lines = result.objectValue?["lines"]?.arrayValue {
            return lines.compactMap(\.stringValue).joined(separator: "\n")
        }
        if let text = result.objectValue?["output"]?.stringValue {
            return text
        }
        let encoded = try JSONEncoder().encode(result)
        return String(data: encoded, encoding: .utf8) ?? ""
    }

    func crashes() async throws -> MCJSONValue {
        try await crashes(bundleID: nil)
    }

    func crashes(bundleID: String? = nil) async throws -> MCJSONValue {
        var params: [String: MCJSONValue]?
        if let bundleID, !bundleID.isEmpty {
            params = ["bundle_id": .string(bundleID)]
        }
        return try await rpc(method: "logs.crashes", params: params)
    }

    func crashContent(path: String) async throws -> MCJSONValue {
        try await rpc(method: "logs.crash", params: ["path": .string(path)])
    }

    func deviceScreen() async throws -> MCJSONValue {
        try await rpc(method: "device.screen", params: nil)
    }

    func uiTree(nested: Bool = false, maxElements: Int? = 500) async throws -> MCJSONValue {
        var params: [String: MCJSONValue] = [:]
        if nested {
            params["nested"] = .bool(true)
        }
        if let maxElements {
            params["max_elements"] = .integer(Int64(maxElements))
        }
        return try await rpc(method: "ui.tree", params: params.isEmpty ? nil : params)
    }

    func uiDescribe() async throws -> MCJSONValue {
        try await rpc(method: "ui.describe", params: nil)
    }

    func uiOCR() async throws -> MCJSONValue {
        try await rpc(method: "ui.ocr", params: nil)
    }

    func inputTap(x: Double, y: Double) async throws -> MCJSONValue {
        try await rpc(method: "input.tap", params: ["x": .number(x), "y": .number(y)])
    }

    func inputLongPress(x: Double, y: Double, durationSeconds: Double? = nil) async throws -> MCJSONValue {
        var params: [String: MCJSONValue] = ["x": .number(x), "y": .number(y)]
        if let durationSeconds {
            params["seconds"] = .number(durationSeconds)
        }
        return try await rpc(method: "input.long_press", params: params)
    }

    func inputSwipe(
        from: (Double, Double),
        to: (Double, Double),
        seconds: Double? = nil
    ) async throws -> MCJSONValue {
        var params: [String: MCJSONValue] = [
            "from": .array([.number(from.0), .number(from.1)]),
            "to": .array([.number(to.0), .number(to.1)])
        ]
        if let seconds {
            params["seconds"] = .number(seconds)
        }
        return try await rpc(method: "input.swipe", params: params)
    }

    func inputType(text: String, delayMs: Int? = nil) async throws -> MCJSONValue {
        var params: [String: MCJSONValue] = ["text": .string(text)]
        if let delayMs {
            params["delay_ms"] = .integer(Int64(delayMs))
        }
        return try await rpc(method: "input.type", params: params)
    }

    func inputPaste(text: String) async throws -> MCJSONValue {
        try await rpc(method: "input.paste", params: ["text": .string(text)])
    }

    func inputKey(name: String) async throws -> MCJSONValue {
        try await rpc(method: "input.key", params: ["name": .string(name)])
    }

    func inputButton(name: String) async throws -> MCJSONValue {
        try await rpc(method: "input.button", params: ["name": .string(name)])
    }

    func clipboardGet() async throws -> MCJSONValue {
        try await rpc(method: "clipboard.get", params: nil)
    }

    func clipboardSet(text: String) async throws -> MCJSONValue {
        try await rpc(method: "clipboard.set", params: ["text": .string(text)])
    }

    func screenScreenshot(
        maxDimension: Int? = nil,
        quality: Double? = nil,
        region: MCGuestScreenRegion? = nil
    ) async throws -> MCJSONValue {
        var params: [String: MCJSONValue] = [:]
        if let maxDimension {
            params["max_dimension"] = .integer(Int64(maxDimension))
        }
        if let quality {
            params["quality"] = .number(quality)
        }
        if let region {
            params["region"] = .object([
                "x": .number(region.x),
                "y": .number(region.y),
                "width": .number(region.width),
                "height": .number(region.height)
            ])
        }
        return try await rpc(method: "screen.screenshot", params: params.isEmpty ? nil : params)
    }
}

public final class MCHTTPVPhoneDaemonClient: MCVPhoneDaemonControlling, Sendable {
    public static let allowedSpawnExecutables: Set<String> = ["ps", "launchctl", "log"]
    public static let maxCAPEMBytes = 65_536
    public static let maxDownloadBytes: Int64 = 8 * 1024 * 1024 * 1024

    private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
        static let shared = NoRedirectDelegate()

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    private static let sharedSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 120
        config.timeoutIntervalForResource = 1200
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.connectionProxyDictionary = [:]
        return URLSession(configuration: config, delegate: NoRedirectDelegate.shared, delegateQueue: nil)
    }()

    public let endpoint: MCVPhoneDaemonEndpoint
    private let session: URLSession
    private let verifyLoopbackPeer: Bool
    private let peerPIDResolver: @Sendable (UInt16) -> pid_t?

    public init(
        endpoint: MCVPhoneDaemonEndpoint,
        session: URLSession? = nil,
        peerPIDResolver: (@Sendable (UInt16) -> pid_t?)? = nil
    ) {
        self.endpoint = endpoint
        self.session = session ?? Self.sharedSession
        self.verifyLoopbackPeer = (session == nil)
        self.peerPIDResolver = peerPIDResolver ?? { port in
            LoopbackPeerIdentity.findSameUIDPeerPID(peerPort: port, listenPort: 0)
        }
    }

    public func healthStatus() async throws -> MCVPhoneHealthStatus {
        var request = try makeRequest(path: "/v1/health", method: "GET")
        request.timeoutInterval = 5
        let (data, response) = try await performTransport(operation: "health", timeoutSeconds: 5) {
            try await session.data(for: request, delegate: NoRedirectDelegate.shared)
        }
        guard let http = response as? HTTPURLResponse else {
            throw MCRuntimeError.daemonUnavailable("Non-HTTP response from vphoned /v1/health")
        }
        guard (200..<300).contains(http.statusCode) else {
            let text = String(data: data.prefix(4096), encoding: .utf8) ?? ""
            throw MCRuntimeError.daemonUnavailable("vphoned /v1/health HTTP \(http.statusCode): \(text)")
        }
        if data.isEmpty {
            return MCVPhoneHealthStatus(status: "ok")
        }
        return try JSONDecoder().decode(MCVPhoneHealthStatus.self, from: data)
    }

    public func rpc(
        method: String,
        params: [String: MCJSONValue]? = nil,
        timeoutInterval: TimeInterval? = nil
    ) async throws -> MCJSONValue {
        var payload: [String: MCJSONValue] = [
            "id": .string(UUID().uuidString),
            "method": .string(method)
        ]
        if let params {
            payload["params"] = .object(params)
        }
        let body = try JSONEncoder().encode(MCJSONValue.object(payload))
        var request = try makeRequest(
            path: "/v1/rpc",
            method: "POST",
            contentType: "application/json",
            body: body
        )
        let effectiveTimeout = timeoutInterval ?? request.timeoutInterval
        if let timeoutInterval {
            request.timeoutInterval = timeoutInterval
        }

        return try await retryOnTransientGuestDisconnect(
            maxAttempts: 6,
            exhaustedError: { $0.isEmpty ? "vphoned RPC \(method) failed after guest connection retries." : $0 },
            work: {
                let (data, response) = try await performTransport(
                    operation: "RPC \(method)",
                    timeoutSeconds: effectiveTimeout
                ) {
                    try await session.data(for: request, delegate: NoRedirectDelegate.shared)
                }
                guard let http = response as? HTTPURLResponse else {
                    throw MCRuntimeError.daemonUnavailable("Non-HTTP response from vphoned")
                }
                do {
                    return .done(try decodeRPCReply(data: data, statusCode: http.statusCode, method: method))
                } catch let MCRuntimeError.daemonUnavailable(reason)
                    where Self.isTransientGuestNotConnected(reason) {
                    return .retry(reason)
                }
            }
        )
    }

    private func decodeRPCReply(data: Data, statusCode: Int, method: String) throws -> MCJSONValue {
        if let decoded = try? JSONDecoder().decode(MCJSONValue.self, from: data),
           let object = decoded.objectValue {
            if let errorValue = object["error"], errorValue != .null {
                throw MCRuntimeError.daemonUnavailable(formatRPCError(errorValue, method: method))
            }
            if (200..<300).contains(statusCode) {
                return object["result"] ?? decoded
            }
        }

        guard (200..<300).contains(statusCode) else {
            let text = String(data: data.prefix(4096), encoding: .utf8) ?? ""
            throw MCRuntimeError.daemonUnavailable("HTTP \(statusCode): \(text)")
        }
        return try JSONDecoder().decode(MCJSONValue.self, from: data)
    }

    public func uploadFile(localURL: URL, guestPath: String, mode: String? = nil) async throws {
        try Self.validateGuestPath(guestPath)
        try Self.verifyRegularUploadFileNoFollow(at: localURL)
        var queryItems = [URLQueryItem(name: "path", value: guestPath)]
        if let mode, !mode.isEmpty {
            queryItems.append(URLQueryItem(name: "mode", value: mode))
        }
        var request = try makeRequest(
            path: "/v1/files/content",
            queryItems: queryItems,
            method: "PUT",
            contentType: "application/octet-stream",
            body: nil
        )
        let uploadTimeout: TimeInterval = 600
        request.timeoutInterval = uploadTimeout

        _ = try await retryOnTransientGuestDisconnect(
            maxAttempts: 6,
            exhaustedError: { "Upload to \(guestPath) failed \($0)" },
            work: {
                let (data, response) = try await performTransport(
                    operation: "upload to \(guestPath)",
                    timeoutSeconds: uploadTimeout
                ) {
                    try await session.upload(for: request, fromFile: localURL, delegate: NoRedirectDelegate.shared)
                }
                guard let http = response as? HTTPURLResponse else {
                    throw MCRuntimeError.daemonUnavailable("Non-HTTP response uploading to \(guestPath)")
                }
                if (200..<300).contains(http.statusCode) {
                    return .done(())
                }
                let text = String(data: data.prefix(4096), encoding: .utf8) ?? ""
                if Self.isTransientGuestNotConnected(text) {
                    return .retry("(HTTP \(http.statusCode)): \(text)")
                }
                throw MCRuntimeError.daemonUnavailable(
                    "Upload to \(guestPath) failed (HTTP \(http.statusCode)): \(text)"
                )
            }
        )
    }

    public func downloadFile(guestPath: String, localURL: URL) async throws {
        try Self.validateGuestPath(guestPath)
        var preStat = Darwin.stat()
        if Darwin.lstat(localURL.path, &preStat) == 0, (preStat.st_mode & S_IFMT) == S_IFLNK {
            throw MCRuntimeError.invalidArguments(
                "Refused symbolic link download destination: '\(localURL.lastPathComponent)'."
            )
        }
        var request = try makeRequest(
            path: "/v1/files/content",
            queryItems: [URLQueryItem(name: "path", value: guestPath)],
            method: "GET"
        )
        let downloadTimeout: TimeInterval = 600
        request.timeoutInterval = downloadTimeout

        let _: Void = try await retryOnTransientGuestDisconnect(
            maxAttempts: 4,
            exhaustedError: { "Download from \(guestPath) failed \($0)" },
            work: { () async throws -> TransientRetryOutcome<Void> in
                let (tempFileURL, response) = try await performTransport(
                    operation: "download from \(guestPath)",
                    timeoutSeconds: downloadTimeout
                ) {
                    try await session.download(for: request, delegate: NoRedirectDelegate.shared)
                }
                defer { try? FileManager.default.removeItem(at: tempFileURL) }
                guard let http = response as? HTTPURLResponse else {
                    throw MCRuntimeError.daemonUnavailable("Non-HTTP response downloading from \(guestPath)")
                }
                guard (200..<300).contains(http.statusCode) else {
                    let errData = (try? POSIXFileIO.readRegularFileNoFollow(at: tempFileURL, maxBytes: 4096))
                        ?? Data()
                    let text = String(data: errData, encoding: .utf8) ?? ""
                    if Self.isTransientGuestNotConnected(text) {
                        return .retry("(HTTP \(http.statusCode)): \(text)")
                    }
                    throw MCRuntimeError.daemonUnavailable(
                        "Download from \(guestPath) failed (HTTP \(http.statusCode)): \(text)"
                    )
                }

                if http.expectedContentLength > Self.maxDownloadBytes {
                    throw MCRuntimeError.invalidArguments("Download exceeds maximum allowed size.")
                }
                var tmpStat = Darwin.stat()
                guard Darwin.lstat(tempFileURL.path, &tmpStat) == 0,
                      (tmpStat.st_mode & S_IFMT) == S_IFREG,
                      Int64(tmpStat.st_size) <= Self.maxDownloadBytes else {
                    throw MCRuntimeError.invalidArguments("Downloaded payload invalid or exceeds size limit.")
                }

                let fm = FileManager.default
                var localStat = Darwin.stat()
                if Darwin.lstat(localURL.path, &localStat) == 0, (localStat.st_mode & S_IFMT) == S_IFLNK {
                    throw MCRuntimeError.invalidArguments(
                        "Refused symbolic link download destination: '\(localURL.lastPathComponent)'."
                    )
                }
                var isDir: ObjCBool = false
                let destinationURL: URL
                if fm.fileExists(atPath: localURL.path, isDirectory: &isDir), isDir.boolValue {
                    let remoteName = URL(fileURLWithPath: guestPath).lastPathComponent
                    guard !remoteName.isEmpty,
                          remoteName != "/",
                          remoteName != ".",
                          remoteName != "..",
                          !remoteName.contains("/"),
                          !remoteName.contains("\0") else {
                        throw MCRuntimeError.invalidArguments(
                            "Invalid guest filename for directory download: '\(guestPath)'."
                        )
                    }
                    let candidate = localURL.appendingPathComponent(remoteName, isDirectory: false)
                    let stdLocal = localURL.standardizedFileURL
                    guard candidate.standardizedFileURL.deletingLastPathComponent() == stdLocal else {
                        throw MCRuntimeError.invalidArguments(
                            "Download destination escapes target directory: '\(guestPath)'."
                        )
                    }
                    destinationURL = candidate
                } else {
                    destinationURL = localURL
                }
                try Self.ensureDirectoryHierarchyNoSymlinks(at: destinationURL.deletingLastPathComponent())
                var destStat = Darwin.stat()
                if Darwin.lstat(destinationURL.path, &destStat) == 0, (destStat.st_mode & S_IFMT) == S_IFLNK {
                    throw MCRuntimeError.invalidArguments(
                        "Refused symbolic link download destination: '\(destinationURL.lastPathComponent)'."
                    )
                }
                if fm.fileExists(atPath: destinationURL.path) {
                    _ = try fm.replaceItemAt(destinationURL, withItemAt: tempFileURL)
                } else {
                    try fm.moveItem(at: tempFileURL, to: destinationURL)
                }
                Self.enforcePrivateFileModeNoFollow(at: destinationURL.path)
                return .done(())
            }
        )
    }

    private enum TransientRetryOutcome<T> {
        case done(T)
        case retry(String)
    }

    private func retryOnTransientGuestDisconnect<T>(
        maxAttempts: Int,
        exhaustedError: (String) -> String,
        work: () async throws -> TransientRetryOutcome<T>
    ) async throws -> T {
        var lastTransientMessage = ""
        for attempt in 1...maxAttempts {
            switch try await work() {
            case let .done(value):
                return value
            case let .retry(message):
                lastTransientMessage = message
                if attempt < maxAttempts {
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                }
            }
        }
        throw MCRuntimeError.daemonUnavailable(exhaustedError(lastTransientMessage))
    }

    fileprivate static func formatSyslogEntry(_ entry: MCJSONValue) -> String {
        if let text = entry.stringValue {
            return text
        }
        if let object = entry.objectValue {
            let timestamp = object["timestamp"]?.stringValue ?? object["date"]?.stringValue ?? ""
            let process = object["process"]?.stringValue ?? object["sender"]?.stringValue ?? ""
            let message = object["message"]?.stringValue ?? object["eventMessage"]?.stringValue ?? ""
            let prefix = [timestamp, process].filter { !$0.isEmpty }.joined(separator: " ")
            if !prefix.isEmpty && !message.isEmpty {
                return "[\(prefix)] \(message)"
            }
            if !message.isEmpty {
                return message
            }
        }
        let data = try? JSONEncoder().encode(entry)
        return data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
    }

    private func formatRPCError(_ errorValue: MCJSONValue, method: String) -> String {
        if let errorObject = errorValue.objectValue {
            let code = errorObject["code"]?.stringValue ?? "rpc_error"
            let message = errorObject["message"]?.stringValue ?? "RPC \(method) failed"
            if let hint = errorObject["hint"]?.stringValue, !hint.isEmpty {
                return "[\(code)] \(message) (\(hint))"
            }
            return "[\(code)] \(message)"
        }
        return errorValue.stringValue ?? "RPC \(method) failed"
    }

    private func performTransport<T>(
        operation: String,
        timeoutSeconds: TimeInterval?,
        _ work: () async throws -> T
    ) async throws -> T {
        if verifyLoopbackPeer, peerPIDResolver(endpoint.port) == nil {
            throw MCRuntimeError.daemonUnavailable(
                "No same-user vphoned process is listening on 127.0.0.1:\(endpoint.port)"
            )
        }
        do {
            return try await work()
        } catch {
            throw Self.mapTransportError(error, operation: operation, timeoutSeconds: timeoutSeconds)
        }
    }

    private static func validateGuestPath(_ guestPath: String) throws {
        let trimmed = guestPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !guestPath.contains("\0") else {
            throw MCRuntimeError.invalidArguments("Guest path cannot be empty or contain NUL bytes.")
        }
    }

    private static func verifyRegularUploadFileNoFollow(at url: URL) throws {
        let path = url.standardizedFileURL.path
        let components = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !components.isEmpty else {
            throw MCRuntimeError.invalidArguments("Invalid local upload path: \(path)")
        }
        var curFD = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard curFD >= 0 else {
            throw MCRuntimeError.invalidArguments("Cannot open root directory: errno=\(errno)")
        }
        defer { _ = Darwin.close(curFD) }
        for (idx, component) in components.dropLast().enumerated() {
            let nextFD = Darwin.openat(curFD, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if nextFD < 0 {
                let openErr = errno
                // On macOS /var, /tmp, /etc at root are symlinks to /private/...; allow symlink traversal only at root.
                if idx == 0,
                   openErr == ENOTDIR || openErr == ELOOP,
                   let resolvedRootLink = Self.resolveMacOSRootAlias(component) {
                    let linkFD = Darwin.open(resolvedRootLink, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    if linkFD >= 0 {
                        _ = Darwin.close(curFD)
                        curFD = linkFD
                        continue
                    }
                }
                throw MCRuntimeError.invalidArguments(
                    "Upload directory component '\(component)' rejected or not found (errno=\(openErr))."
                )
            }
            _ = Darwin.close(curFD)
            curFD = nextFD
        }
        let leaf = components[components.count - 1]
        let fileFD = Darwin.openat(curFD, leaf, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fileFD >= 0 else {
            throw MCRuntimeError.invalidArguments("Local file not found or symbolic link rejected: \(path)")
        }
        defer { _ = Darwin.close(fileFD) }
        var st = Darwin.stat()
        guard Darwin.fstat(fileFD, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw MCRuntimeError.invalidArguments("Local upload target is not a regular file: \(path)")
        }
    }

    private static func resolveMacOSRootAlias(_ component: String) -> String? {
        switch component {
        case "var", "tmp", "etc":
            return "/private/\(component)"
        default:
            return nil
        }
    }

    private static func ensureDirectoryHierarchyNoSymlinks(at directoryURL: URL) throws {
        let stdPath = directoryURL.standardizedFileURL.path
        let components = stdPath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        var curPath = ""
        for (index, comp) in components.enumerated() {
            curPath += "/\(comp)"
            var st = Darwin.stat()
            if Darwin.lstat(curPath, &st) == 0 {
                if (st.st_mode & S_IFMT) == S_IFLNK {
                    // Allow macOS firmlinks/symlinks only at root (/var -> /private/var, /tmp -> /private/tmp).
                    if index == 0, let realRoot = Self.resolveMacOSRootAlias(comp) {
                        curPath = realRoot
                        continue
                    }
                    throw MCRuntimeError.invalidArguments(
                        "Refused symbolic link parent directory: '\(curPath)'."
                    )
                }
                guard (st.st_mode & S_IFMT) == S_IFDIR else {
                    throw MCRuntimeError.invalidArguments("Parent path is not a directory: '\(curPath)'.")
                }
            } else {
                try FileManager.default.createDirectory(
                    atPath: curPath,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            }
        }
    }

    private static func enforcePrivateFileModeNoFollow(at path: String) {
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd >= 0 {
            _ = Darwin.fchmod(fd, mode_t(0o600))
            _ = Darwin.close(fd)
        }
    }

    private static func isTransientGuestNotConnected(_ message: String) -> Bool {
        let lower = message.lowercased()
        return lower.contains("guest not connected")
            || lower.contains("guest agent is not connected")
            || message.contains("客户机未连接")
            || message.contains("客户机代理未连接")
    }

    private static func mapTransportError(
        _ error: Error,
        operation: String,
        timeoutSeconds: TimeInterval?
    ) -> Error {
        guard let urlError = error as? URLError else {
            return error
        }
        switch urlError.code {
        case .timedOut:
            let seconds = Int(timeoutSeconds ?? 0)
            let suffix = seconds > 0 ? " after \(seconds)s" : ""
            return MCRuntimeError.daemonUnavailable(
                "vphoned \(operation) timed out\(suffix): \(urlError.localizedDescription)"
            )
        case .cannotConnectToHost, .cannotFindHost, .networkConnectionLost, .notConnectedToInternet:
            return MCRuntimeError.daemonUnavailable(
                "vphoned \(operation) connection failed: \(urlError.localizedDescription)"
            )
        default:
            return MCRuntimeError.daemonUnavailable(
                "vphoned \(operation) transport error (\(urlError.code.rawValue)): \(urlError.localizedDescription)"
            )
        }
    }

    fileprivate static func sanitizeGuestIPAFilename(_ rawName: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-_"))
        let cleaned = String(rawName.unicodeScalars.map {
            allowed.contains($0) ? Character($0) : "-"
        })
        let collapsed = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: ".-"))
        guard !collapsed.isEmpty else {
            return "app.ipa"
        }
        let limited = String(collapsed.prefix(80))
        return limited.lowercased().hasSuffix(".ipa") ? limited : "\(limited).ipa"
    }

    private func makeRequest(
        path: String,
        queryItems: [URLQueryItem] = [],
        method: String,
        contentType: String? = nil,
        body: Data? = nil
    ) throws -> URLRequest {
        let url = try endpoint.makeURL(path: path, queryItems: queryItems)
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(endpoint.token)", forHTTPHeaderField: "Authorization")
        // Intentionally never set Origin header: vphoned rejects Origin with HTTP 403.
        if let contentType {
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        request.httpBody = body
        return request
    }
}
