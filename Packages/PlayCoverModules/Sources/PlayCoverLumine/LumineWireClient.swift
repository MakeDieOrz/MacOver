import CryptoKit
import Darwin
import Foundation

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
    private let decoder = JSONDecoder()
    private let encoder: JSONEncoder = {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return enc
    }()

    private var pinnedSystemPromptSHA256: String?
    private var cachedPromptText: String?
    private var cachedPromptSHA256: String?
    private var overrideBearerToken: String?
    private var cachedSecretToken: String?
    private var didLoadSecretToken = false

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
            return cfg
        }()
        self.session = URLSession(configuration: config)
        self.secretStore = secretStore
        self.consentStore = consentStore
        self.overrideBearerToken = overrideBearerToken
    }

    public func setBearerToken(_ token: String?) {
        self.overrideBearerToken = token
        self.cachedSecretToken = nil
        self.didLoadSecretToken = false
    }

    public func health() async throws -> LumineHealthResponse {
        try LumineEndpointSecurityPolicy.validate(endpoint: endpoint)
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
        try LumineEndpointSecurityPolicy.validate(endpoint: endpoint)
        let (status, body) = try await performHTTP(method: "POST", path: "/reset", bodyData: Data())
        try throwIfHTTPError(status: status, data: body)
        pinnedSystemPromptSHA256 = nil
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
            if pinnedSystemPromptSHA256 == nil {
                pinnedSystemPromptSHA256 = promptHash
            }
            return decoded
        } catch {
            throw LumineWireError.invalidResponse(error.localizedDescription)
        }
    }

    public func clearPinnedPromptSession() {
        pinnedSystemPromptSHA256 = nil
    }

    public var currentPinnedPromptSHA256: String? {
        pinnedSystemPromptSHA256
    }

    public static func sha256Hex(_ string: String) -> String {
        let digest = SHA256.hash(data: Data(string.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func resolvedBearerToken() -> String? {
        if let overrideBearerToken, !overrideBearerToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return overrideBearerToken
        }
        if didLoadSecretToken {
            return cachedSecretToken
        }
        let loaded = try? secretStore.loadToken(forAccount: endpoint.fingerprint)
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
        let token = resolvedBearerToken()
        switch endpoint.transport {
        case .http(let baseURL):
            guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
                throw LumineWireError.securityPolicy(.invalidURL)
            }
            let basePath = components.path == "/" ? "" : components.path
            components.path = basePath + path
            guard let targetURL = components.url else {
                throw LumineWireError.securityPolicy(.invalidURL)
            }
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
                let (data, response) = try await session.data(for: request)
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
                socketPath: socketPath,
                method: method,
                path: path,
                bearerToken: token,
                bodyData: bodyData
            )
        }
    }

    private static let unixSocketQueue = DispatchQueue(
        label: "app.makedie.MacOver.LumineUnixSocket",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private static let headerEndSeparator = Data("\r\n\r\n".utf8)

    private func performUnixSocketHTTP(
        socketPath: String,
        method: String,
        path: String,
        bearerToken: String?,
        bodyData: Data?
    ) async throws -> (Int, Data) {
        try await withCheckedThrowingContinuation { continuation in
            Self.unixSocketQueue.async {
                do {
                    let result = try Self.performBlockingUnixSocketHTTP(
                        socketPath: socketPath,
                        method: method,
                        path: path,
                        bearerToken: bearerToken,
                        bodyData: bodyData
                    )
                    continuation.resume(returning: result)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func performBlockingUnixSocketHTTP(
        socketPath: String,
        method: String,
        path: String,
        bearerToken: String?,
        bodyData: Data?
    ) throws -> (Int, Data) {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw LumineWireError.transportError("socket(AF_UNIX) failed: errno=\(errno)")
        }
        defer { _ = Darwin.close(fd) }

        var timeout = timeval(tv_sec: 15, tv_usec: 0)
        _ = withUnsafePointer(to: &timeout) { ptr in
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, ptr, socklen_t(MemoryLayout<timeval>.size))
        }
        _ = withUnsafePointer(to: &timeout) { ptr in
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, ptr, socklen_t(MemoryLayout<timeval>.size))
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8CString)
        let maxSunPath = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count <= maxSunPath else {
            throw LumineWireError.securityPolicy(.invalidSocketPath(socketPath))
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
            throw LumineWireError.transportError("connect(\(socketPath)) failed: errno=\(errno)")
        }

        var headers = [
            "\(method) \(path) HTTP/1.1",
            "Host: localhost",
            "Accept: application/json",
            "Connection: close"
        ]
        if let bearerToken {
            headers.append("Authorization: Bearer \(bearerToken)")
        }
        let body = bodyData ?? Data()
        if !body.isEmpty || method == "POST" {
            headers.append("Content-Type: application/json")
            headers.append("Content-Length: \(body.count)")
        }
        let headerData = Data((headers.joined(separator: "\r\n") + "\r\n\r\n").utf8)

        try writeAllParts(fd: fd, header: headerData, body: body)

        var responseData = Data()
        responseData.reserveCapacity(16_384)
        let readChunkSize = 16_384
        try withUnsafeTemporaryAllocation(byteCount: readChunkSize, alignment: 16) { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                throw LumineWireError.transportError("Failed to allocate unix socket read buffer")
            }
            while true {
                let n = Darwin.read(fd, base, readChunkSize)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw LumineWireError.transportError("read() on unix socket failed: errno=\(errno)")
                }
                if n == 0 {
                    break
                }
                responseData.append(base, count: Int(n))
            }
        }

        return try parseRawHTTPResponse(responseData)
    }

    private static func writeAllParts(fd: Int32, header: Data, body: Data) throws {
        if body.isEmpty {
            try writeAll(fd: fd, data: header)
            return
        }
        try header.withUnsafeBytes { hRaw in
            try body.withUnsafeBytes { bRaw in
                guard let hBase = hRaw.baseAddress, let bBase = bRaw.baseAddress else { return }
                var hOffset = 0
                var bOffset = 0
                while hOffset < header.count || bOffset < body.count {
                    var vectors: (iovec, iovec) = (iovec(), iovec())
                    var iovCount: Int32 = 0
                    if hOffset < header.count {
                        vectors.0 = iovec(
                            iov_base: UnsafeMutableRawPointer(mutating: hBase.advanced(by: hOffset)),
                            iov_len: header.count - hOffset
                        )
                        vectors.1 = iovec(
                            iov_base: UnsafeMutableRawPointer(mutating: bBase.advanced(by: bOffset)),
                            iov_len: body.count - bOffset
                        )
                        iovCount = 2
                    } else {
                        vectors.0 = iovec(
                            iov_base: UnsafeMutableRawPointer(mutating: bBase.advanced(by: bOffset)),
                            iov_len: body.count - bOffset
                        )
                        iovCount = 1
                    }
                    let written = withUnsafeMutablePointer(to: &vectors) { tuplePtr in
                        tuplePtr.withMemoryRebound(to: iovec.self, capacity: 2) { iovPtr in
                            Darwin.writev(fd, iovPtr, iovCount)
                        }
                    }
                    if written < 0 {
                        if errno == EINTR { continue }
                        throw LumineWireError.transportError("writev() failed: errno=\(errno)")
                    }
                    var remaining = written
                    if hOffset < header.count {
                        let hTake = min(remaining, header.count - hOffset)
                        hOffset += hTake
                        remaining -= hTake
                    }
                    if remaining > 0 {
                        bOffset += remaining
                    }
                }
            }
        }
    }

    private static func writeAll(fd: Int32, data: Data) throws {
        var written = 0
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            while written < data.count {
                let n = Darwin.write(fd, base.advanced(by: written), data.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw LumineWireError.transportError("write() failed: errno=\(errno)")
                }
                written += Int(n)
            }
        }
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

    private static func decodeChunkedBody(_ data: Data) throws -> Data {
        var result = Data()
        var index = data.startIndex
        let crlf = Data("\r\n".utf8)

        while index < data.endIndex {
            guard let lineRange = data.range(of: crlf, in: index..<data.endIndex) else {
                throw LumineWireError.invalidResponse("Truncated HTTP chunked header")
            }
            let sizeLine = String(data: data[index..<lineRange.lowerBound], encoding: .utf8)?
                .split(separator: ";").first?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard let chunkSize = Int(sizeLine, radix: 16) else {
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
