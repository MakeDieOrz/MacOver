import Foundation
import Security

private final class ReplayTrustDelegate: NSObject, URLSessionDelegate, @unchecked Sendable {
    private let customAnchors: [SecCertificate]

    init(customAnchorDERs: [Data]) {
        self.customAnchors = customAnchorDERs.compactMap {
            SecCertificateCreateWithData(nil, $0 as CFData)
        }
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
    case nonHTTPResponse

    public var errorDescription: String? {
        switch self {
        case let .invalidURL(url): return "Invalid replay URL: \(url)"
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

    public static func replay(
        entry: MITMCaptureEntry,
        overrides: MITMReplayOverrides = MITMReplayOverrides(),
        upstreamCustomAnchorDERs: [Data] = [],
        captureStore: TrafficCaptureStore? = nil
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

        let methodRaw = overrides.method?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let method = (methodRaw?.isEmpty == false) ? (methodRaw ?? entry.method) : entry.method

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.httpMethod = method

        var mergedHeaders = entry.requestHeaders
        let removeSet = Set(overrides.removeHeaders.map { $0.lowercased() })
        for key in Array(mergedHeaders.keys) {
            let lower = key.lowercased()
            if strippedRequestHeaders.contains(lower) || removeSet.contains(lower) {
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
        let delegate = ReplayTrustDelegate(customAnchorDERs: upstreamCustomAnchorDERs)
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
                responseBody: Data(error.localizedDescription.utf8),
                durationMs: elapsedMs(since: clockStart),
                disposition: .error,
                errorDescription: error.localizedDescription,
                isReplayed: true
            )
            captureStore?.append(failed)
            throw error
        }
    }

    private static func elapsedMs(since start: ContinuousClock.Instant) -> Double {
        let dur = start.duration(to: .now)
        return Double(dur.components.seconds) * 1000.0 + Double(dur.components.attoseconds) / 1e15
    }
}
