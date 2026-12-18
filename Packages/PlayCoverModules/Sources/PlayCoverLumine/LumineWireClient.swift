import CryptoKit
import Darwin
import Foundation
import PlayCoverCore
import Synchronization

public enum LumineWireError: Error, LocalizedError, Equatable, Sendable {
    case securityPolicy(LumineSecurityError)
    case privacyConsentRequired(String)
    case systemPromptChangedRequiresReset
    case incompatibleProtocolVersion(String)
    case unauthorized
    case slotBusy(String)
    case actionOnlyViolation(String)
    case badRequest(String)
    case serverError(Int, String)
    case invalidResponse(String)
    case transportError(String)

    public var errorDescription: String? {
        switch self {
        case .securityPolicy(let err):
            return err.localizedDescription
        case .privacyConsentRequired(let endpoint):
            return "Remote screenshot upload consent is required for \(endpoint)."
        case .systemPromptChangedRequiresReset:
            return "System prompt changed mid-session; call POST /reset before sending new frames."
        case .incompatibleProtocolVersion(let version):
            return "Incompatible Lumine server protocol version '\(version)'."
        case .unauthorized:
            return "Lumine endpoint returned 401 Unauthorized (invalid or missing Bearer token)."
        case .slotBusy(let msg):
            return "Lumine inference slot busy (409): \(msg)"
        case .actionOnlyViolation(let msg):
            return "action_only=true rejected while reasoning history is non-empty (409): \(msg)"
        case .badRequest(let msg):
            return "Lumine server rejected request (400): \(msg)"
        case .serverError(let code, let msg):
            return "Lumine server error (\(code)): \(msg)"
        case .invalidResponse(let msg):
            return "Invalid Lumine HTTP response: \(msg)"
        case .transportError(let msg):
            return "Lumine transport failure: \(msg)"
        }
    }
}

public actor LumineWireClient {
    public let endpoint: LumineEndpoint
    private let session: URLSession
    private let secretStore: any LumineSecretStoring
    private let consentStore: LuminePrivacyConsentStore
    private let requestTimeoutSeconds: TimeInterval
    private let decoder = JSONDecoder()
    private let encoder: JSONEncoder = {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return enc
    }()

    private var pinnedSystemPromptSHA256: String?
    private var sessionEpoch: UInt64 = 0
    private var cachedPromptText: String?
    private var cachedPromptSHA256: String?
    private var overrideBearerToken: String?
    private var cachedSecretToken: String?
    private var didLoadSecretToken = false

    private static let maxUnixSocketResponseBytes = 16 * 1024 * 1024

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

    private final class UnixSocketFDState: Sendable {
        private let state = Mutex<(fd: Int32, cancelled: Bool)>((-1, false))

        func register(fd: Int32) -> Bool {
            state.withLock { box in
                if box.cancelled { return false }
                box.fd = fd
                return true
            }
        }

        func clearFD() {
            state.withLock { box in
                box.fd = -1
            }
        }

        func cancel() {
            let activeFD = state.withLock { box -> Int32 in
                box.cancelled = true
                return box.fd
            }
            if activeFD >= 0 {
                _ = Darwin.shutdown(activeFD, SHUT_RDWR)
            }
        }

        var isCancelled: Bool {
            state.withLock { $0.cancelled }
        }
    }

    public init(
        endpoint: LumineEndpoint,
        sessionConfiguration: URLSessionConfiguration? = nil,
        secretStore: any LumineSecretStoring = LumineKeychainStore(),
        consentStore: LuminePrivacyConsentStore = LuminePrivacyConsentStore(),
        overrideBearerToken: String? = nil,
        requestTimeoutSeconds: TimeInterval = 15
    ) {
        self.endpoint = endpoint
        let config = sessionConfiguration ?? {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = requestTimeoutSeconds
            cfg.timeoutIntervalForResource = requestTimeoutSeconds * 2
            cfg.waitsForConnectivity = false
            if case .http(let url) = endpoint.transport,
               let host = url.host,
               LumineEndpointSecurityPolicy.isLoopbackHost(host) {
                cfg.connectionProxyDictionary = [:]
            }
            return cfg
        }()
        self.session = URLSession(configuration: config)
        self.secretStore = secretStore
        self.consentStore = consentStore
        self.requestTimeoutSeconds = max(1, requestTimeoutSeconds)
        self.overrideBearerToken = overrideBearerToken
    }

    public func health() async throws -> LumineHealthResponse {
        do {
            try LumineEndpointSecurityPolicy.validate(endpoint: endpoint)
        } catch let err as LumineSecurityError {
            throw LumineWireError.securityPolicy(err)
        }
        let (status, body) = try await performHTTP(method: "GET", path: "/health", bodyData: nil)
        try throwIfHTTPError(status: status, data: body)
        do {
            let response = try decoder.decode(LumineHealthResponse.self, from: body)
            if let proto = response.protocolVersion,
               !LumineHealthResponse.isCompatibleProtocolVersion(proto, expectedMajor: 1) {
                throw LumineWireError.incompatibleProtocolVersion(proto)
            }
            return response
        } catch let err as LumineWireError {
            throw err
        } catch {
            throw LumineWireError.invalidResponse(error.localizedDescription)
        }
    }

    @discardableResult
    public func reset() async throws -> LumineResetResponse {
        do {
            try LumineEndpointSecurityPolicy.validate(endpoint: endpoint)
        } catch let err as LumineSecurityError {
            throw LumineWireError.securityPolicy(err)
        }
        sessionEpoch &+= 1
        let resetEpoch = sessionEpoch
        let (status, body) = try await performHTTP(method: "POST", path: "/reset", bodyData: Data())
        try throwIfHTTPError(status: status, data: body)
        if sessionEpoch == resetEpoch {
            pinnedSystemPromptSHA256 = nil
        }
        do {
            return try decoder.decode(LumineResetResponse.self, from: body)
        } catch {
            throw LumineWireError.invalidResponse(error.localizedDescription)
        }
    }

    public func chatCompletions(
        systemPrompt: String,
        imageDataURI: String,
        detail: String? = nil,
        options: LumineChatCompletionOptions = LumineChatCompletionOptions()
    ) async throws -> LumineChatCompletionResponse {
        do {
            try LumineEndpointSecurityPolicy.validate(endpoint: endpoint)
        } catch let err as LumineSecurityError {
            throw LumineWireError.securityPolicy(err)
        }
        if consentStore.requiresConsent(for: endpoint) {
            throw LumineWireError.privacyConsentRequired(endpoint.fingerprint)
        }

        let promptHash: String
        if let cachedPromptText, let cachedPromptSHA256, cachedPromptText == systemPrompt {
            promptHash = cachedPromptSHA256
        } else {
            let computed = Self.sha256Hex(systemPrompt)
            cachedPromptText = systemPrompt
            cachedPromptSHA256 = computed
            promptHash = computed
        }
        if let activeHash = pinnedSystemPromptSHA256, activeHash != promptHash {
            throw LumineWireError.systemPromptChangedRequiresReset
        }

        let requestEpoch = sessionEpoch
        let payload = try LumineChatCompletionRequest(
            systemPrompt: systemPrompt,
            imageDataURI: imageDataURI,
            detail: detail,
            options: options
        )
        let bodyData = try encoder.encode(payload)
        let (status, responseBody) = try await performHTTP(
            method: "POST",
            path: "/v1/chat/completions",
            bodyData: bodyData
        )
        try throwIfHTTPError(status: status, data: responseBody)

        do {
            let decoded = try decoder.decode(LumineChatCompletionResponse.self, from: responseBody)
            if pinnedSystemPromptSHA256 == nil && sessionEpoch == requestEpoch {
                pinnedSystemPromptSHA256 = promptHash
                sessionEpoch &+= 1
            }
            return decoded
        } catch {
            throw LumineWireError.invalidResponse(error.localizedDescription)
        }
    }

    public func clearPinnedPromptSession() {
        sessionEpoch &+= 1
        pinnedSystemPromptSHA256 = nil
    }

    public static func resolveEndpointURL(baseURL: URL, path: String) throws -> URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw LumineWireError.securityPolicy(.invalidURL)
        }
        var basePath = components.path
        while basePath.hasSuffix("/") {
            basePath.removeLast()
        }
        if basePath.lowercased().hasSuffix("/v1"),
           path == "/health" || path == "/reset" || path.hasPrefix("/v1/") {
            basePath.removeLast(3)
        }
        components.path = basePath + path
        guard let targetURL = components.url else {
            throw LumineWireError.securityPolicy(.invalidURL)
        }
        return targetURL
    }

    public static func sha256Hex(_ string: String) -> String {
        POSIXFileIO.sha256Hex(string)
    }

    private func resolvedBearerToken() throws -> String? {
        if let sanitizedOverride = try LumineEndpointSecurityPolicy.sanitizedBearerToken(overrideBearerToken) {
            return sanitizedOverride
        }
        if didLoadSecretToken {
            return cachedSecretToken
        }
        let rawLoaded = try? secretStore.loadToken(forAccount: endpoint.fingerprint)
        let loaded = try LumineEndpointSecurityPolicy.sanitizedBearerToken(rawLoaded)
        if let loaded {
            cachedSecretToken = loaded
            didLoadSecretToken = true
        } else {
            cachedSecretToken = nil
            didLoadSecretToken = false
        }
        return loaded
    }

    private func throwIfHTTPError(status: Int, data: Data) throws {
        guard !(200...299).contains(status) else { return }
        let parsedError = try? decoder.decode(LumineErrorResponse.self, from: data)
        let message = parsedError?.effectiveMessage ?? (String(data: data, encoding: .utf8) ?? "")
        switch status {
        case 401:
            cachedSecretToken = nil
            didLoadSecretToken = false
            throw LumineWireError.unauthorized
        case 400:
            throw LumineWireError.badRequest(message)
        case 409:
            if parsedError?.isActionOnlyViolation == true {
                throw LumineWireError.actionOnlyViolation(message)
            }
            throw LumineWireError.slotBusy(message)
        default:
            throw LumineWireError.serverError(status, message)
        }
    }

    private func performHTTP(method: String, path: String, bodyData: Data?) async throws -> (Int, Data) {
        let token: String?
        do {
            token = try resolvedBearerToken()
        } catch let err as LumineSecurityError {
            throw LumineWireError.securityPolicy(err)
        }
        switch endpoint.transport {
        case .http(let baseURL):
            let targetURL = try Self.resolveEndpointURL(baseURL: baseURL, path: path)
            var request = URLRequest(url: targetURL)
            request.httpMethod = method
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            if let token {
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            }
            if let bodyData {
                request.httpBody = bodyData
                if method == "POST" {
                    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                }
            }
            do {
                let (data, response) = try await session.data(for: request, delegate: NoRedirectDelegate.shared)
                guard let http = response as? HTTPURLResponse else {
                    throw LumineWireError.invalidResponse("Missing HTTPURLResponse")
                }
                return (http.statusCode, data)
            } catch let err as LumineWireError {
                throw err
            } catch {
                throw LumineWireError.transportError(error.localizedDescription)
            }

        case .unixSocket(let socketPath):
            return try await performUnixSocketHTTP(
                UnixSocketHTTPRequest(
                    socketPath: socketPath,
                    method: method,
                    path: path,
                    bearerToken: token,
                    bodyData: bodyData,
                    timeoutSeconds: requestTimeoutSeconds
                )
            )
        }
    }

    private struct UnixSocketHTTPRequest: Sendable {
        let socketPath: String
        let method: String
        let path: String
        let bearerToken: String?
        let bodyData: Data?
        let timeoutSeconds: TimeInterval
    }

    private static let unixSocketQueue = DispatchQueue(
        label: "app.makedie.MacOver.LumineUnixSocket",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private static let headerEndSeparator = Data("\r\n\r\n".utf8)

    private func performUnixSocketHTTP(_ request: UnixSocketHTTPRequest) async throws -> (Int, Data) {
        let fdState = UnixSocketFDState()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                Self.unixSocketQueue.async {
                    do {
                        let result = try Self.performBlockingUnixSocketHTTP(request, fdState: fdState)
                        continuation.resume(returning: result)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            fdState.cancel()
        }
    }

    private static func performBlockingUnixSocketHTTP(
        _ request: UnixSocketHTTPRequest,
        fdState: UnixSocketFDState
    ) throws -> (Int, Data) {
        guard !fdState.isCancelled else {
            throw CancellationError()
        }
        guard !request.socketPath.contains("\0") else {
            throw LumineWireError.securityPolicy(.invalidSocketPath(request.socketPath))
        }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw LumineWireError.transportError("socket(AF_UNIX) failed: errno=\(errno)")
        }
        _ = Darwin.fcntl(fd, F_SETFD, FD_CLOEXEC)
        defer {
            fdState.clearFD()
            _ = Darwin.close(fd)
        }
        guard fdState.register(fd: fd) else {
            throw CancellationError()
        }
        var noSigPipe: Int32 = 1
        _ = Darwin.setsockopt(
            fd,
            SOL_SOCKET,
            SO_NOSIGPIPE,
            &noSigPipe,
            socklen_t(MemoryLayout<Int32>.size)
        )

        let clampedSec = max(1, Int(ceil(request.timeoutSeconds)))
        var timeout = timeval(tv_sec: clampedSec, tv_usec: 0)
        _ = withUnsafePointer(to: &timeout) { ptr in
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, ptr, socklen_t(MemoryLayout<timeval>.size))
        }
        _ = withUnsafePointer(to: &timeout) { ptr in
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, ptr, socklen_t(MemoryLayout<timeval>.size))
        }
        let deadlineNs = DispatchTime.now().uptimeNanoseconds
            &+ UInt64(clampedSec) &* 1_000_000_000

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(request.socketPath.utf8CString)
        let maxSunPath = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count <= maxSunPath else {
            throw LumineWireError.securityPolicy(.invalidSocketPath(request.socketPath))
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.initializeMemory(as: CChar.self, repeating: 0)
            for (idx, ch) in pathBytes.enumerated() {
                raw[idx] = UInt8(bitPattern: ch)
            }
        }

        let connectRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connectRC == 0 else {
            if fdState.isCancelled { throw CancellationError() }
            throw LumineWireError.transportError("connect(\(request.socketPath)) failed: errno=\(errno)")
        }

        var headers = [
            "\(request.method) \(request.path) HTTP/1.1",
            "Host: localhost",
            "Accept: application/json",
            "Connection: close"
        ]
        if let bearerToken = request.bearerToken {
            headers.append("Authorization: Bearer \(bearerToken)")
        }
        let body = request.bodyData ?? Data()
        if !body.isEmpty || request.method == "POST" {
            headers.append("Content-Type: application/json")
            headers.append("Content-Length: \(body.count)")
        }
        let headerData = Data((headers.joined(separator: "\r\n") + "\r\n\r\n").utf8)

        do {
            try POSIXFileIO.writevAll(fd: fd, header: headerData, body: body)
        } catch {
            if fdState.isCancelled { throw CancellationError() }
            throw LumineWireError.transportError("writev() failed: \(error.localizedDescription)")
        }

        var responseData = Data()
        responseData.reserveCapacity(16_384)
        let readChunkSize = 16_384
        try withUnsafeTemporaryAllocation(byteCount: readChunkSize, alignment: 16) { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                throw LumineWireError.transportError("Failed to allocate unix socket read buffer")
            }
            while true {
                if fdState.isCancelled {
                    throw CancellationError()
                }
                let nowNs = DispatchTime.now().uptimeNanoseconds
                if nowNs >= deadlineNs {
                    throw LumineWireError.transportError("Unix socket read timed out")
                }
                let remainingMs = Int32(min(Int64(Int32.max), Int64((deadlineNs - nowNs) / 1_000_000) + 1))
                var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let pollRC = Darwin.poll(&pfd, 1, remainingMs)
                if pollRC < 0 {
                    if errno == EINTR { continue }
                    if fdState.isCancelled { throw CancellationError() }
                    throw LumineWireError.transportError("poll() on unix socket failed: errno=\(errno)")
                }
                if pollRC == 0 {
                    throw LumineWireError.transportError("Unix socket read timed out")
                }
                let n = Darwin.read(fd, base, readChunkSize)
                if n < 0 {
                    if errno == EINTR { continue }
                    if fdState.isCancelled { throw CancellationError() }
                    throw LumineWireError.transportError("read() on unix socket failed: errno=\(errno)")
                }
                if n == 0 {
                    break
                }
                let nextCount = responseData.count + Int(n)
                guard nextCount <= maxUnixSocketResponseBytes else {
                    throw LumineWireError.invalidResponse("Unix socket response exceeded maximum size")
                }
                responseData.append(base, count: Int(n))
            }
        }

        return try parseRawHTTPResponse(responseData)
    }

    private static func parseRawHTTPResponse(_ data: Data) throws -> (Int, Data) {
        guard let headerEndRange = data.range(of: headerEndSeparator) else {
            throw LumineWireError.invalidResponse("Missing HTTP header terminator")
        }
        let headerData = data[..<headerEndRange.lowerBound]
        guard let headerString = String(data: headerData, encoding: .utf8) else {
            throw LumineWireError.invalidResponse("Non-UTF8 HTTP headers")
        }
        let lines = headerString.components(separatedBy: "\r\n")
        guard let statusLine = lines.first else {
            throw LumineWireError.invalidResponse("Empty HTTP status line")
        }
        let statusParts = statusLine.split(separator: " ")
        guard statusParts.count >= 2, let statusCode = Int(statusParts[1]) else {
            throw LumineWireError.invalidResponse("Malformed HTTP status line: \(statusLine)")
        }

        var isChunked = false
        for line in lines.dropFirst() {
            let parts = line.split(separator: ":", maxSplits: 1)
            if parts.count == 2,
               parts[0].trimmingCharacters(in: .whitespaces).lowercased() == "transfer-encoding",
               parts[1].lowercased().contains("chunked") {
                isChunked = true
            }
        }

        let bodySlice = Data(data[headerEndRange.upperBound...])
        if isChunked {
            return (statusCode, try decodeChunkedBody(bodySlice))
        }
        return (statusCode, bodySlice)
    }

    static func decodeChunkedBody(_ data: Data) throws -> Data {
        var result = Data()
        var index = data.startIndex
        let crlf = Data("\r\n".utf8)

        while index < data.endIndex {
            guard let lineRange = data.range(of: crlf, in: index..<data.endIndex) else {
                throw LumineWireError.invalidResponse("Truncated HTTP chunked header")
            }
            let sizeLine = String(data: data[index..<lineRange.lowerBound], encoding: .utf8)?
                .split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !sizeLine.isEmpty,
                  sizeLine.allSatisfy(\.isHexDigit),
                  let chunkSize = Int(sizeLine, radix: 16),
                  chunkSize >= 0 else {
                throw LumineWireError.invalidResponse("Invalid chunk size: \(sizeLine)")
            }
            index = lineRange.upperBound
            if chunkSize == 0 {
                break
            }
            guard data.distance(from: index, to: data.endIndex) >= chunkSize else {
                throw LumineWireError.invalidResponse("Truncated HTTP chunk body")
            }
            let chunkEnd = data.index(index, offsetBy: chunkSize)
            result.append(data[index..<chunkEnd])
            index = chunkEnd
            if data[index...].starts(with: crlf) {
                index = data.index(index, offsetBy: 2)
            }
        }
        return result
    }
}
