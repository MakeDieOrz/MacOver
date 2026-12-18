import Darwin
import Foundation
import Security
import Synchronization

struct ReplayOrigin: Equatable, Sendable {
    let scheme: String
    let host: String
    let port: Int
}

private final class ReplayTrustDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private static let maxBufferedResponseBytes = 32 * 1024 * 1024

    private let customAnchors: [SecCertificate]
    private let initialOrigin: ReplayOrigin?
    private let blockLoopbackTargets: Bool
    private let blockedRedirectError = Mutex<String?>(nil)
    private let stateLock = NSLock()
    private var responseData = Data()
    private var capturedResponse: URLResponse?
    private var continuation: CheckedContinuation<(Data, URLResponse), Error>?
    private var hasCompleted = false
    private var cancelledByHost = false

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

    func execute(_ task: URLSessionDataTask) async throws -> (Data, URLResponse) {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                stateLock.lock()
                if cancelledByHost || hasCompleted || Task.isCancelled {
                    cancelledByHost = true
                    hasCompleted = true
                    stateLock.unlock()
                    cont.resume(throwing: CancellationError())
                    return
                }
                self.continuation = cont
                stateLock.unlock()
                task.resume()
            }
        } onCancel: {
            stateLock.lock()
            cancelledByHost = true
            hasCompleted = true
            let cont = continuation
            continuation = nil
            stateLock.unlock()
            task.cancel()
            cont?.resume(throwing: CancellationError())
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        stateLock.lock()
        capturedResponse = response
        stateLock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        stateLock.lock()
        let overflowed = responseData.count + data.count > Self.maxBufferedResponseBytes
        if !overflowed {
            responseData.append(data)
        }
        stateLock.unlock()
        if overflowed {
            blockedRedirectError.withLock {
                $0 = "Replay response exceeded \(Self.maxBufferedResponseBytes) byte safety cap"
            }
            dataTask.cancel()
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didFinishCollecting metrics: URLSessionTaskMetrics
    ) {
        let addrs = metrics.transactionMetrics.compactMap(\.remoteAddress)
        if let reason = NetworkReplayClient.validateConnectedRemoteAddresses(
            addrs,
            blockLoopbackTargets: blockLoopbackTargets
        ) {
            blockedRedirectError.withLock { current in
                if current == nil {
                    current = reason
                }
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        stateLock.lock()
        guard !hasCompleted else {
            stateLock.unlock()
            return
        }
        hasCompleted = true
        let cont = continuation
        continuation = nil
        let data = responseData
        let resp = capturedResponse ?? task.response
        stateLock.unlock()

        if let blocked = blockedRedirectReason {
            cont?.resume(throwing: NetworkReplayError.blockedTarget(blocked))
            return
        }
        if let error {
            cont?.resume(throwing: error)
            return
        }
        guard let resp else {
            cont?.resume(throwing: NetworkReplayError.nonHTTPResponse)
            return
        }
        cont?.resume(returning: (data, resp))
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
        if blockLoopbackTargets && NetworkReplayClient.isBlockedTargetHost(newOrigin.host, useCache: false) {
            blockedRedirectError.withLock {
                $0 = "Blocked redirect to loopback/private target: \(newOrigin.host)"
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
              let cleanHost = cleanNormalizedHost(url.host) else {
            return nil
        }
        let port = url.port ?? (scheme == "https" ? 443 : 80)
        return ReplayOrigin(scheme: scheme, host: cleanHost.lowercased(), port: port)
    }

    private static func cleanNormalizedHost(_ rawHost: String?) -> String? {
        guard var host = rawHost?.trimmingCharacters(in: .whitespacesAndNewlines), !host.isEmpty else {
            return nil
        }
        if host.hasPrefix("[") && host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        while host.hasSuffix(".") {
            host.removeLast()
        }
        return host.isEmpty ? nil : host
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
            || lower.contains("x-api")
            || lower.contains("x-csrf")
            || lower.contains("signature")
            || lower.contains("credential")
            || lower.contains("password")
            || lower.contains("passwd")
            || lower.contains("jwt")
            || lower.contains("bearer")
    }

    private struct CachedDNSEntry {
        let addresses: [String]
        let expiresAt: ContinuousClock.Instant
        var lastUsedTick: UInt64
    }

    private struct DNSWaiter {
        let id: UUID
        let deliver: @Sendable ([String]) -> Void
    }

    private struct DNSCacheState {
        var entries: [String: CachedDNSEntry] = [:]
        var inFlight: [String: [DNSWaiter]] = [:]
        var tick: UInt64 = 0
    }

    private static let maxDNSCacheEntries = 512
    private static let dnsCacheTTL: Duration = .seconds(30)
    private static let dnsState = Mutex<DNSCacheState>(DNSCacheState())

    private static let dnsOperationQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "app.makedie.MacOver.NetworkReplayClient.dns"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 16
        return queue
    }()

    public static func validateConnectedRemoteAddresses(
        _ addresses: [String],
        blockLoopbackTargets: Bool
    ) -> String? {
        guard blockLoopbackTargets else { return nil }
        for addr in addresses where !addr.isEmpty {
            if LocalMITMProxyServer.isBlockedSSRFTargetIP(addr) {
                return "Blocked SSRF connection to resolved private/loopback IP: \(addr)"
            }
        }
        return nil
    }

    private static func lookupCachedDNS(for key: String) -> [String]? {
        let now = ContinuousClock.now
        return dnsState.withLock { state -> [String]? in
            guard var entry = state.entries[key] else { return nil }
            if entry.expiresAt <= now {
                state.entries.removeValue(forKey: key)
                return nil
            }
            state.tick &+= 1
            entry.lastUsedTick = state.tick
            state.entries[key] = entry
            return entry.addresses
        }
    }

    private static func storeCachedDNS(_ addresses: [String], for key: String) {
        guard !addresses.isEmpty else { return }
        let expires = ContinuousClock.now.advanced(by: dnsCacheTTL)
        dnsState.withLock { state in
            state.tick &+= 1
            if state.entries[key] == nil && state.entries.count >= maxDNSCacheEntries {
                if let evictKey = state.entries.min(by: { $0.value.lastUsedTick < $1.value.lastUsedTick })?.key {
                    state.entries.removeValue(forKey: evictKey)
                }
            }
            state.entries[key] = CachedDNSEntry(
                addresses: addresses,
                expiresAt: expires,
                lastUsedTick: state.tick
            )
        }
    }

    private static func uncachedResolveHostAddressesSync(_ cleanHost: String) -> [String] {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(cleanHost, nil, &hints, &res) == 0, let first = res else {
            return []
        }
        defer { freeaddrinfo(res) }
        var resolved: [String] = []
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ai_next }
            if let addr = entry.pointee.ai_addr, let ip = formatSockaddrIP(addr) {
                resolved.append(ip)
            }
        }
        return resolved
    }

    private static func formatSockaddrIP(_ addr: UnsafePointer<sockaddr>) -> String? {
        let family = addr.pointee.sa_family
        if family == sa_family_t(AF_INET) {
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            var sin = UnsafeRawPointer(addr).assumingMemoryBound(to: sockaddr_in.self).pointee
            guard inet_ntop(AF_INET, &sin.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil else { return nil }
            return String(bytes: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, encoding: .utf8)
        }
        if family == sa_family_t(AF_INET6) {
            var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            var sin6 = UnsafeRawPointer(addr).assumingMemoryBound(to: sockaddr_in6.self).pointee
            guard inet_ntop(AF_INET6, &sin6.sin6_addr, &buf, socklen_t(INET6_ADDRSTRLEN)) != nil else { return nil }
            return String(bytes: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, encoding: .utf8)
        }
        return nil
    }

    private static func resolutionTarget(for host: String) -> (cleanHost: String, cacheKey: String, isLiteral: Bool)? {
        guard let cleanHost = cleanNormalizedHost(host) else { return nil }
        return (cleanHost, cleanHost.lowercased(), LocalMITMProxyServer.isIPLiteral(cleanHost))
    }

    public static func resolveHostAddressesSync(_ host: String, useCache: Bool = true) -> [String] {
        guard let target = resolutionTarget(for: host) else { return [] }
        if target.isLiteral { return [target.cleanHost] }
        if useCache, let cached = lookupCachedDNS(for: target.cacheKey) { return cached }
        let resolved = uncachedResolveHostAddressesSync(target.cleanHost)
        storeCachedDNS(resolved, for: target.cacheKey)
        return resolved
    }

    /// Resolves host addresses off the Swift cooperative thread pool on a bounded queue with timeout.
    public static func resolveHostAddressesAsync(
        _ host: String,
        timeoutSeconds: Double = 3.0,
        useCache: Bool = true
    ) async -> [String] {
        guard let target = resolutionTarget(for: host) else { return [] }
        if target.isLiteral { return [target.cleanHost] }
        let cacheKey = target.cacheKey
        if useCache, let cached = lookupCachedDNS(for: cacheKey) { return cached }

        let hostToResolve = target.cleanHost
        return await withCheckedContinuation { continuation in
            let settled = Mutex(false)
            let waiterID = UUID()
            let deliver: @Sendable ([String]) -> Void = { addrs in
                if settled.withLock({ done -> Bool in
                    guard !done else { return false }
                    done = true
                    return true
                }) {
                    continuation.resume(returning: addrs)
                }
            }

            let timeout = max(0.25, timeoutSeconds)
            let (cachedHit, shouldEnqueue) = dnsState.withLock { state -> ([String]?, Bool) in
                let now = ContinuousClock.now
                if useCache, var entry = state.entries[cacheKey], entry.expiresAt > now {
                    state.tick &+= 1
                    entry.lastUsedTick = state.tick
                    state.entries[cacheKey] = entry
                    return (entry.addresses, false)
                }
                if state.inFlight[cacheKey] != nil {
                    state.inFlight[cacheKey]?.append(DNSWaiter(id: waiterID, deliver: deliver))
                    return (nil, false)
                }
                state.inFlight[cacheKey] = [DNSWaiter(id: waiterID, deliver: deliver)]
                return (nil, true)
            }

            if let cachedHit {
                deliver(cachedHit)
                return
            }

            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeout) {
                let removed = dnsState.withLock { state -> Bool in
                    guard var list = state.inFlight[cacheKey] else { return false }
                    let before = list.count
                    list.removeAll { $0.id == waiterID }
                    if list.isEmpty {
                        state.inFlight.removeValue(forKey: cacheKey)
                    } else {
                        state.inFlight[cacheKey] = list
                    }
                    return list.count < before
                }
                if removed {
                    deliver([])
                }
            }
            guard shouldEnqueue else { return }

            dnsOperationQueue.addOperation {
                let addrs = uncachedResolveHostAddressesSync(hostToResolve)
                storeCachedDNS(addrs, for: cacheKey)
                let waiters = dnsState.withLock { state in
                    state.inFlight.removeValue(forKey: cacheKey) ?? []
                }
                for waiter in waiters {
                    waiter.deliver(addrs)
                }
            }
        }
    }

    public static func isBlockedTargetHost(_ host: String, useCache: Bool = false) -> Bool {
        if LocalMITMProxyServer.isBlockedSSRFTargetIP(host) {
            return true
        }
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty else { return true }
        let addrs = resolveHostAddressesSync(cleanHost, useCache: useCache)
        guard !addrs.isEmpty else { return true }
        return addrs.contains {
            LocalMITMProxyServer.isBlockedSSRFTargetIP($0)
        }
    }

    public static func isBlockedTargetHostAsync(_ host: String, useCache: Bool = false) async -> Bool {
        if LocalMITMProxyServer.isBlockedSSRFTargetIP(host) {
            return true
        }
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty else { return true }
        let addrs = await resolveHostAddressesAsync(cleanHost, useCache: useCache)
        guard !addrs.isEmpty else { return true }
        return addrs.contains { LocalMITMProxyServer.isBlockedSSRFTargetIP($0) }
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

        if blockLoopbackTargets {
            let blocked = await isBlockedTargetHostAsync(host)
            if blocked {
                throw NetworkReplayError.blockedTarget("Blocked loopback/private replay target: \(host)")
            }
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
        } else if stripOriginalSensitiveHeaders {
            effectiveReqBody = nil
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
        let delegateQueue = OperationQueue()
        delegateQueue.name = "app.makedie.MacOver.NetworkReplayClient.session"
        delegateQueue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: delegateQueue)
        defer { session.finishTasksAndInvalidate() }

        func makeCapture(
            statusCode: Int,
            respHeaders: [String: String],
            respBody: Data?,
            disposition: TrafficDisposition,
            errDesc: String? = nil
        ) -> MITMCaptureEntry {
            MITMCaptureEntry(
                bundleID: entry.bundleID,
                method: method,
                scheme: scheme,
                host: host,
                port: port,
                path: path,
                urlString: targetURLString,
                requestHeaders: mergedHeaders,
                requestBody: effectiveReqBody,
                statusCode: statusCode,
                responseHeaders: respHeaders,
                responseBody: respBody,
                durationMs: LocalMITMProxyServer.elapsedMs(since: clockStart),
                disposition: disposition,
                errorDescription: errDesc,
                isReplayed: true
            )
        }

        do {
            let task = session.dataTask(with: request)
            let (data, urlResponse) = try await delegate.execute(task)
            guard let httpResp = urlResponse as? HTTPURLResponse else {
                throw NetworkReplayError.nonHTTPResponse
            }
            var respHeaders: [String: String] = [:]
            for (k, v) in httpResp.allHeaderFields {
                respHeaders[String(describing: k)] = String(describing: v)
            }
            let replayed = makeCapture(
                statusCode: httpResp.statusCode,
                respHeaders: respHeaders,
                respBody: data,
                disposition: scheme == "https" ? .decrypted : .forwarded
            )
            captureStore?.append(replayed)
            return replayed
        } catch {
            let effectiveError: Error = delegate.blockedRedirectReason.map(NetworkReplayError.blockedTarget) ?? error
            let failed = makeCapture(
                statusCode: 502,
                respHeaders: ["Content-Type": "text/plain"],
                respBody: Data(effectiveError.localizedDescription.utf8),
                disposition: .error,
                errDesc: effectiveError.localizedDescription
            )
            captureStore?.append(failed)
            throw effectiveError
        }
    }
}
