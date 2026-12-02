import Darwin
import Foundation
import Security
import Synchronization

struct ReplayOrigin: Equatable, Sendable {
    let scheme: String
    let host: String
    let port: Int
}

private final class ReplayTrustDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate, @unchecked Sendable {
    private let customAnchors: [SecCertificate]
    private let initialOrigin: ReplayOrigin?
    private let blockLoopbackTargets: Bool
    private let blockedRedirectError = Mutex<String?>(nil)

    var blockedRedirectReason: String? {
        blockedRedirectError.withLock { $0 }
    }

    init(
        customAnchorDERs: [Data],
        initialOrigin: ReplayOrigin?,
        blockLoopbackTargets: Bool
    ) {
        self.customAnchors = customAnchorDERs.compactMap {
            SecCertificateCreateWithData(nil, $0 as CFData)
        }
        self.initialOrigin = initialOrigin
        self.blockLoopbackTargets = blockLoopbackTargets
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        guard let newURL = request.url,
              let newOrigin = NetworkReplayClient.normalizedOrigin(of: newURL) else {
            blockedRedirectError.withLock { $0 = "Blocked redirect to invalid URL" }
            task.cancel()
            completionHandler(nil)
            return
        }
        if blockLoopbackTargets && NetworkReplayClient.isBlockedTargetHost(newOrigin.host) {
            blockedRedirectError.withLock {
                $0 = "Blocked redirect to loopback/link-local target: \(newOrigin.host)"
            }
            task.cancel()
            completionHandler(nil)
            return
        }
        if let initialOrigin {
            let downgradedScheme = initialOrigin.scheme == "https" && newOrigin.scheme != "https"
            let changedOrigin = initialOrigin != newOrigin
            if downgradedScheme || changedOrigin {
                blockedRedirectError.withLock {
                    $0 = "Blocked cross-origin redirect to \(newOrigin.scheme)://\(newOrigin.host):\(newOrigin.port)"
                }
                task.cancel()
                completionHandler(nil)
                return
            }
        }
        completionHandler(request)
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        if customAnchors.isEmpty {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        SecTrustSetAnchorCertificates(trust, customAnchors as CFArray)
        SecTrustSetAnchorCertificatesOnly(trust, false)
        var cfErr: CFError?
        if SecTrustEvaluateWithError(trust, &cfErr) {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
}

public enum NetworkReplayError: Error, LocalizedError, Sendable {
    case invalidURL(String)
    case blockedTarget(String)
    case nonHTTPResponse

    public var errorDescription: String? {
        switch self {
        case let .invalidURL(url): return "Invalid replay URL: \(url)"
        case let .blockedTarget(reason): return reason
        case .nonHTTPResponse: return "Upstream returned non-HTTP response"
        }
    }
}

public enum NetworkReplayClient {
    private static let strippedRequestHeaders: Set<String> = [
        "host",
        "content-length",
        "connection",
        "proxy-connection",
        "proxy-authorization",
        "transfer-encoding",
        "keep-alive",
        "upgrade"
    ]

    private static let exactSensitiveHeaderNames: Set<String> = [
        "authorization",
        "proxy-authorization",
        "cookie",
        "cookie2",
        "set-cookie",
        "set-cookie2",
        "x-api-key",
        "api-key",
        "x-auth-token",
        "x-access-token",
        "x-csrf-token",
        "x-xsrf-token",
        "x-session-token",
        "x-token",
        "token"
    ]

    static func normalizedOrigin(of url: URL) -> ReplayOrigin? {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              var host = url.host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !host.isEmpty else {
            return nil
        }
        while host.hasSuffix(".") {
            host.removeLast()
        }
        guard !host.isEmpty else { return nil }
        let port = url.port ?? (scheme == "https" ? 443 : 80)
        return ReplayOrigin(scheme: scheme, host: host, port: port)
    }

    public static func isSensitiveHeaderName(_ name: String) -> Bool {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if exactSensitiveHeaderNames.contains(lower) {
            return true
        }
        return lower.contains("auth")
            || lower.contains("token")
            || lower.contains("secret")
            || lower.contains("cookie")
            || lower.contains("session")
            || lower.contains("api-key")
    }

    public static func isBlockedTargetHost(_ host: String) -> Bool {
        if LocalMITMProxyServer.isLoopbackHost(host) {
            return true
        }
        var cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanHost.hasPrefix("[") && cleanHost.hasSuffix("]") {
            cleanHost = String(cleanHost.dropFirst().dropLast())
        }
        guard !cleanHost.isEmpty else { return true }
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(cleanHost, nil, &hints, &res) == 0, let first = res else {
            return false
        }
        defer { freeaddrinfo(res) }
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ai_next }
            guard let addr = entry.pointee.ai_addr else { continue }
            if addr.pointee.sa_family == sa_family_t(AF_INET) {
                var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                var sin = UnsafeRawPointer(addr).assumingMemoryBound(to: sockaddr_in.self).pointee
                if inet_ntop(AF_INET, &sin.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil,
                   let ip = String(
                       bytes: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) },
                       encoding: .utf8
                   ),
                   LocalMITMProxyServer.isLoopbackHost(ip) {
                    return true
                }
            } else if addr.pointee.sa_family == sa_family_t(AF_INET6) {
                var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                var sin6 = UnsafeRawPointer(addr).assumingMemoryBound(to: sockaddr_in6.self).pointee
                if inet_ntop(AF_INET6, &sin6.sin6_addr, &buf, socklen_t(INET6_ADDRSTRLEN)) != nil,
                   let ip = String(
                       bytes: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) },
                       encoding: .utf8
                   ),
                   LocalMITMProxyServer.isLoopbackHost(ip) {
                    return true
                }
            }
        }
        return false
    }

    public static func replay(
        entry: MITMCaptureEntry,
        overrides: MITMReplayOverrides = MITMReplayOverrides(),
        upstreamCustomAnchorDERs: [Data] = [],
        captureStore: TrafficCaptureStore? = nil,
        allowSensitiveHeaders: Bool = false,
        blockLoopbackTargets: Bool = true
    ) async throws -> MITMCaptureEntry {
        let clockStart = ContinuousClock.now
        let rawURL = overrides.urlString?.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetURLString = (rawURL?.isEmpty == false) ? (rawURL ?? entry.urlString) : entry.urlString
        guard let url = URL(string: targetURLString),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host,
              !host.isEmpty else {
            throw NetworkReplayError.invalidURL(targetURLString)
        }

        if blockLoopbackTargets && isBlockedTargetHost(host) {
            throw NetworkReplayError.blockedTarget("Blocked loopback/link-local replay target: \(host)")
        }

        let entryOrigin = URL(string: entry.urlString).flatMap(normalizedOrigin(of:))
        let targetOrigin = normalizedOrigin(of: url)
        let stripOriginalSensitiveHeaders = !allowSensitiveHeaders && entryOrigin != targetOrigin

        let methodRaw = overrides.method?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let method = (methodRaw?.isEmpty == false) ? (methodRaw ?? entry.method) : entry.method

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.httpMethod = method

        var mergedHeaders = entry.requestHeaders
        let removeSet = Set(overrides.removeHeaders.map { $0.lowercased() })
        for key in Array(mergedHeaders.keys) {
            let lower = key.lowercased()
            if strippedRequestHeaders.contains(lower)
                || removeSet.contains(lower)
                || (stripOriginalSensitiveHeaders && isSensitiveHeaderName(key)) {
                mergedHeaders.removeValue(forKey: key)
            }
        }
        for (k, v) in overrides.setHeaders {
            for existingKey in Array(mergedHeaders.keys) where existingKey.lowercased() == k.lowercased() {
                mergedHeaders.removeValue(forKey: existingKey)
            }
            mergedHeaders[k] = v
        }
        for (k, v) in mergedHeaders {
            request.setValue(v, forHTTPHeaderField: k)
        }

        let effectiveReqBody: Data?
        if let overrideBody = overrides.body {
            effectiveReqBody = overrideBody
            if !mergedHeaders.keys.contains(where: { $0.lowercased() == "content-encoding" }) {
                // Overrides carry plain payload; skip stale compression header if present.
            } else {
                request.setValue(nil, forHTTPHeaderField: "Content-Encoding")
                mergedHeaders = mergedHeaders.filter { $0.key.lowercased() != "content-encoding" }
            }
        } else {
            effectiveReqBody = entry.requestBody
        }
        if let effectiveReqBody, !effectiveReqBody.isEmpty,
           method != "GET", method != "HEAD" {
            request.httpBody = effectiveReqBody
        }

        let port = url.port ?? (scheme == "https" ? 443 : 80)
        var path = url.path.isEmpty ? "/" : url.path
        if let query = url.query, !query.isEmpty {
            path += "?" + query
        }

        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let delegate = ReplayTrustDelegate(
            customAnchorDERs: upstreamCustomAnchorDERs,
            initialOrigin: targetOrigin,
            blockLoopbackTargets: blockLoopbackTargets
        )
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        do {
            let (data, urlResponse) = try await session.data(for: request)
            guard let httpResp = urlResponse as? HTTPURLResponse else {
                throw NetworkReplayError.nonHTTPResponse
            }
            var respHeaders: [String: String] = [:]
            for (k, v) in httpResp.allHeaderFields {
                respHeaders[String(describing: k)] = String(describing: v)
            }
            let replayed = MITMCaptureEntry(
                bundleID: entry.bundleID,
                method: method,
                scheme: scheme,
                host: host,
                port: port,
                path: path,
                urlString: targetURLString,
                requestHeaders: mergedHeaders,
                requestBody: effectiveReqBody,
                statusCode: httpResp.statusCode,
                responseHeaders: respHeaders,
                responseBody: data,
                durationMs: elapsedMs(since: clockStart),
                disposition: scheme == "https" ? .decrypted : .forwarded,
                isReplayed: true
            )
            captureStore?.append(replayed)
            return replayed
        } catch {
            let effectiveError: Error
            if let redirectReason = delegate.blockedRedirectReason {
                effectiveError = NetworkReplayError.blockedTarget(redirectReason)
            } else {
                effectiveError = error
            }
            let failed = MITMCaptureEntry(
                bundleID: entry.bundleID,
                method: method,
                scheme: scheme,
                host: host,
                port: port,
                path: path,
                urlString: targetURLString,
                requestHeaders: mergedHeaders,
                requestBody: effectiveReqBody,
                statusCode: 502,
                responseHeaders: ["Content-Type": "text/plain"],
                responseBody: Data(effectiveError.localizedDescription.utf8),
                durationMs: elapsedMs(since: clockStart),
                disposition: .error,
                errorDescription: effectiveError.localizedDescription,
                isReplayed: true
            )
            captureStore?.append(failed)
            throw effectiveError
        }
    }

    private static func elapsedMs(since start: ContinuousClock.Instant) -> Double {
        let dur = start.duration(to: .now)
        return Double(dur.components.seconds) * 1000.0 + Double(dur.components.attoseconds) / 1e15
    }
}
