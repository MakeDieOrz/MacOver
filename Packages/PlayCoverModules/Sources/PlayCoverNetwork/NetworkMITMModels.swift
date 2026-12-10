import Foundation
import PlayCoverCore

public enum NetworkProxyMode: String, Codable, CaseIterable, Sendable {
    case direct
    case external
    case builtInMITM
}

public enum ExternalProxyProtocol: String, Codable, CaseIterable, Sendable {
    case http
    case socks5
}

public enum CertificateSource: String, Codable, Sendable {
    case imported
    case generatedBuiltIn
}

public struct AppCertificateRecord: Codable, Identifiable, Equatable, Sendable {
    /// Lowercase hex SHA-256 fingerprint of the DER certificate.
    public let id: String
    public var label: String
    public var subject: String
    public var issuer: String
    public var notBefore: Date?
    public var notAfter: Date?
    public var isCA: Bool
    public var enabled: Bool
    public var source: CertificateSource
    public var createdAt: Date

    public init(
        id: String,
        label: String,
        subject: String,
        issuer: String,
        notBefore: Date?,
        notAfter: Date?,
        isCA: Bool,
        enabled: Bool,
        source: CertificateSource,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.label = label
        self.subject = subject
        self.issuer = issuer
        self.notBefore = notBefore
        self.notAfter = notAfter
        self.isCA = isCA
        self.enabled = enabled
        self.source = source
        self.createdAt = createdAt
    }

    public var isExpired: Bool {
        guard let notAfter else { return false }
        return notAfter < Date()
    }

    public var shortFingerprint: String {
        let prefix = String(id.prefix(16)).uppercased()
        var grouped: [String] = []
        var idx = prefix.startIndex
        while idx < prefix.endIndex {
            let next = prefix.index(idx, offsetBy: 2, limitedBy: prefix.endIndex) ?? prefix.endIndex
            grouped.append(String(prefix[idx..<next]))
            idx = next
        }
        return grouped.joined(separator: ":")
    }
}

public enum TrafficDisposition: String, Codable, CaseIterable, Sendable {
    case forwarded
    case decrypted
    case tunnel
    case direct
    case blocked
    case mocked200
    case error
    case rewritten
    case redirected
    case mocked
}

public struct MITMMutationRecord: Codable, Equatable, Sendable {
    public let ruleID: UUID
    public let ruleName: String
    public let phase: String
    public let actionType: String
    public let summary: String

    public init(
        ruleID: UUID,
        ruleName: String,
        phase: String,
        actionType: String,
        summary: String
    ) {
        self.ruleID = ruleID
        self.ruleName = ruleName
        self.phase = phase
        self.actionType = actionType
        self.summary = summary
    }
}

public struct MITMWebSocketFrame: Codable, Identifiable, Equatable, Sendable {
    public enum Direction: String, Codable, Sendable {
        case outbound
        case inbound
    }

    public let id: UUID
    public let timestamp: Date
    public let direction: Direction
    public let opcode: UInt8
    public let isText: Bool
    public let isFin: Bool
    public let payloadSize: Int
    public let previewText: String?
    public let payloadHex: String

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        direction: Direction,
        opcode: UInt8,
        isText: Bool,
        isFin: Bool,
        payloadSize: Int,
        previewText: String?,
        payloadHex: String
    ) {
        self.id = id
        self.timestamp = timestamp
        self.direction = direction
        self.opcode = opcode
        self.isText = isText
        self.isFin = isFin
        self.payloadSize = payloadSize
        self.previewText = previewText
        self.payloadHex = payloadHex
    }
}

public struct MITMReplayOverrides: Codable, Equatable, Sendable {
    public var method: String?
    public var urlString: String?
    public var setHeaders: [String: String]
    public var removeHeaders: [String]
    public var body: Data?

    public init(
        method: String? = nil,
        urlString: String? = nil,
        setHeaders: [String: String] = [:],
        removeHeaders: [String] = [],
        body: Data? = nil
    ) {
        self.method = method
        self.urlString = urlString
        self.setHeaders = setHeaders
        self.removeHeaders = removeHeaders
        self.body = body
    }
}

public struct MITMHostStat: Codable, Equatable, Sendable {
    public let host: String
    public let count: Int

    public init(host: String, count: Int) {
        self.host = host
        self.count = count
    }
}

public struct MITMNetworkStatsSnapshot: Codable, Equatable, Sendable {
    public let counters: NetworkTrafficCountersSnapshot
    public let rewrittenCount: UInt64
    public let customMockCount: UInt64
    public let redirectedCount: UInt64
    public let replayedCount: UInt64
    public let wsFrameCount: UInt64
    public let topHosts: [MITMHostStat]

    public init(
        counters: NetworkTrafficCountersSnapshot,
        rewrittenCount: UInt64 = 0,
        customMockCount: UInt64 = 0,
        redirectedCount: UInt64 = 0,
        replayedCount: UInt64 = 0,
        wsFrameCount: UInt64 = 0,
        topHosts: [MITMHostStat] = []
    ) {
        self.counters = counters
        self.rewrittenCount = rewrittenCount
        self.customMockCount = customMockCount
        self.redirectedCount = redirectedCount
        self.replayedCount = replayedCount
        self.wsFrameCount = wsFrameCount
        self.topHosts = topHosts
    }
}

public struct MITMCaptureEntry: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public let timestamp: Date
    public let bundleID: String
    public let method: String
    public let scheme: String
    public let host: String
    public let port: Int
    public let path: String
    public let urlString: String
    public let requestHeaders: [String: String]
    public let requestBody: Data?
    public let requestBodyTruncated: Bool
    public let statusCode: Int?
    public let responseHeaders: [String: String]
    public let responseBody: Data?
    public let responseBodyTruncated: Bool
    public let durationMs: Double
    public let disposition: TrafficDisposition
    public let errorDescription: String?
    public let matchedRule: String?
    public let matchedRuleIndex: Int?
    public let appliedMutations: [MITMMutationRecord]
    public let originalRequestHeaders: [String: String]?
    public let originalRequestBody: Data?
    public let originalResponseHeaders: [String: String]?
    public let originalResponseBody: Data?
    public let isReplayed: Bool
    public let isWebSocket: Bool
    public let isMetadataOnly: Bool
    public let transportLayer: String?

    public enum CodingKeys: String, CodingKey {
        case id
        case timestamp
        case bundleID
        case method
        case scheme
        case host
        case port
        case path
        case urlString
        case requestHeaders
        case requestBody
        case requestBodyTruncated
        case statusCode
        case responseHeaders
        case responseBody
        case responseBodyTruncated
        case durationMs
        case disposition
        case errorDescription
        case matchedRule
        case matchedRuleIndex
        case appliedMutations
        case originalRequestHeaders
        case originalRequestBody
        case originalResponseHeaders
        case originalResponseBody
        case isReplayed
        case isWebSocket
        case isMetadataOnly
        case transportLayer
    }

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        bundleID: String,
        method: String,
        scheme: String,
        host: String,
        port: Int,
        path: String,
        urlString: String,
        requestHeaders: [String: String] = [:],
        requestBody: Data? = nil,
        requestBodyTruncated: Bool = false,
        statusCode: Int? = nil,
        responseHeaders: [String: String] = [:],
        responseBody: Data? = nil,
        responseBodyTruncated: Bool = false,
        durationMs: Double = 0,
        disposition: TrafficDisposition,
        errorDescription: String? = nil,
        matchedRule: String? = nil,
        matchedRuleIndex: Int? = nil,
        appliedMutations: [MITMMutationRecord] = [],
        originalRequestHeaders: [String: String]? = nil,
        originalRequestBody: Data? = nil,
        originalResponseHeaders: [String: String]? = nil,
        originalResponseBody: Data? = nil,
        isReplayed: Bool = false,
        isWebSocket: Bool = false,
        isMetadataOnly: Bool = false,
        transportLayer: String? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.bundleID = bundleID
        self.method = method
        self.scheme = scheme
        self.host = host
        self.port = port
        self.path = path
        self.urlString = urlString
        self.requestHeaders = requestHeaders
        self.requestBody = requestBody
        self.requestBodyTruncated = requestBodyTruncated
        self.statusCode = statusCode
        self.responseHeaders = responseHeaders
        self.responseBody = responseBody
        self.responseBodyTruncated = responseBodyTruncated
        self.durationMs = durationMs
        self.disposition = disposition
        self.errorDescription = errorDescription
        self.matchedRule = matchedRule
        self.matchedRuleIndex = matchedRuleIndex
        self.appliedMutations = appliedMutations
        self.originalRequestHeaders = originalRequestHeaders
        self.originalRequestBody = originalRequestBody
        self.originalResponseHeaders = originalResponseHeaders
        self.originalResponseBody = originalResponseBody
        self.isReplayed = isReplayed
        self.isWebSocket = isWebSocket
        self.isMetadataOnly = isMetadataOnly
        self.transportLayer = transportLayer
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        timestamp = try container.decode(Date.self, forKey: .timestamp)
        bundleID = try container.decode(String.self, forKey: .bundleID)
        method = try container.decode(String.self, forKey: .method)
        scheme = try container.decode(String.self, forKey: .scheme)
        host = try container.decode(String.self, forKey: .host)
        port = try container.decode(Int.self, forKey: .port)
        path = try container.decode(String.self, forKey: .path)
        urlString = try container.decode(String.self, forKey: .urlString)
        requestHeaders = try container.decodeIfPresent([String: String].self, forKey: .requestHeaders) ?? [:]
        requestBody = try container.decodeIfPresent(Data.self, forKey: .requestBody)
        requestBodyTruncated = try container.decodeIfPresent(Bool.self, forKey: .requestBodyTruncated) ?? false
        statusCode = try container.decodeIfPresent(Int.self, forKey: .statusCode)
        responseHeaders = try container.decodeIfPresent([String: String].self, forKey: .responseHeaders) ?? [:]
        responseBody = try container.decodeIfPresent(Data.self, forKey: .responseBody)
        responseBodyTruncated = try container.decodeIfPresent(Bool.self, forKey: .responseBodyTruncated) ?? false
        durationMs = try container.decodeIfPresent(Double.self, forKey: .durationMs) ?? 0
        disposition = try container.decode(TrafficDisposition.self, forKey: .disposition)
        errorDescription = try container.decodeIfPresent(String.self, forKey: .errorDescription)
        matchedRule = try container.decodeIfPresent(String.self, forKey: .matchedRule)
        matchedRuleIndex = try container.decodeIfPresent(Int.self, forKey: .matchedRuleIndex)
        appliedMutations = try container.decodeIfPresent([MITMMutationRecord].self, forKey: .appliedMutations) ?? []
        originalRequestHeaders = try container.decodeIfPresent([String: String].self, forKey: .originalRequestHeaders)
        originalRequestBody = try container.decodeIfPresent(Data.self, forKey: .originalRequestBody)
        originalResponseHeaders = try container.decodeIfPresent(
            [String: String].self,
            forKey: .originalResponseHeaders
        )
        originalResponseBody = try container.decodeIfPresent(Data.self, forKey: .originalResponseBody)
        isReplayed = try container.decodeIfPresent(Bool.self, forKey: .isReplayed) ?? false
        isWebSocket = try container.decodeIfPresent(Bool.self, forKey: .isWebSocket) ?? false
        isMetadataOnly = try container.decodeIfPresent(Bool.self, forKey: .isMetadataOnly) ?? false
        transportLayer = try container.decodeIfPresent(String.self, forKey: .transportLayer)
    }

    public func withClippedBodies(
        requestBody: Data?,
        requestBodyTruncated: Bool,
        responseBody: Data?,
        responseBodyTruncated: Bool,
        originalRequestBody: Data?? = nil,
        originalResponseBody: Data?? = nil
    ) -> MITMCaptureEntry {
        MITMCaptureEntry(
            id: id,
            timestamp: timestamp,
            bundleID: bundleID,
            method: method,
            scheme: scheme,
            host: host,
            port: port,
            path: path,
            urlString: urlString,
            requestHeaders: requestHeaders,
            requestBody: requestBody,
            requestBodyTruncated: requestBodyTruncated,
            statusCode: statusCode,
            responseHeaders: responseHeaders,
            responseBody: responseBody,
            responseBodyTruncated: responseBodyTruncated,
            durationMs: durationMs,
            disposition: disposition,
            errorDescription: errorDescription,
            matchedRule: matchedRule,
            matchedRuleIndex: matchedRuleIndex,
            appliedMutations: appliedMutations,
            originalRequestHeaders: originalRequestHeaders,
            originalRequestBody: originalRequestBody ?? self.originalRequestBody,
            originalResponseHeaders: originalResponseHeaders,
            originalResponseBody: originalResponseBody ?? self.originalResponseBody,
            isReplayed: isReplayed,
            isWebSocket: isWebSocket,
            isMetadataOnly: isMetadataOnly,
            transportLayer: transportLayer
        )
    }
}

public struct MITMServerConfiguration: Equatable, Sendable {
    public var bundleID: String
    public var listenPort: UInt16
    public var mitmAllHosts: Bool
    public var mitmHostPatterns: [String]
    public var enableNetworkRules: Bool
    public var networkBlockMock200: Bool
    public var blockedURLPatterns: [String]
    public var rewriteRules: [NetworkRewriteRule]
    public var captureBodies: Bool
    public var hostOverrides: [String: String]
    public var blockLoopbackTargets: Bool
    public var requiredProxyAuthToken: String?
    public var rewriteBufferLimit: Int

    public init(
        bundleID: String,
        listenPort: UInt16 = 0,
        mitmAllHosts: Bool = true,
        mitmHostPatterns: [String] = [],
        enableNetworkRules: Bool = false,
        networkBlockMock200: Bool = true,
        blockedURLPatterns: [String] = [],
        rewriteRules: [NetworkRewriteRule] = [],
        captureBodies: Bool = true,
        hostOverrides: [String: String] = [:],
        blockLoopbackTargets: Bool = false,
        requiredProxyAuthToken: String? = nil,
        rewriteBufferLimit: Int = 2 * 1024 * 1024
    ) {
        self.bundleID = bundleID
        self.listenPort = listenPort
        self.mitmAllHosts = mitmAllHosts
        self.mitmHostPatterns = mitmHostPatterns
        self.enableNetworkRules = enableNetworkRules
        self.networkBlockMock200 = networkBlockMock200
        self.blockedURLPatterns = blockedURLPatterns
        self.rewriteRules = rewriteRules
        self.captureBodies = captureBodies
        self.hostOverrides = hostOverrides
        self.blockLoopbackTargets = blockLoopbackTargets
        self.requiredProxyAuthToken = requiredProxyAuthToken
        self.rewriteBufferLimit = rewriteBufferLimit
    }
}

public enum MITMHostMatcher {
    public static func matches(host: String, mitmAllHosts: Bool, patterns: [String]) -> Bool {
        if mitmAllHosts {
            return true
        }
        let lowerHost = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lowerHost.isEmpty else { return false }

        for raw in patterns {
            var token = NetworkRuleParser.stripInlineComment(NetworkRuleParser.activeBody(raw))
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            if token.isEmpty || !NetworkRuleParser.isRuleEnabled(raw) {
                continue
            }
            if token.hasPrefix("||") {
                token = String(token.dropFirst(2))
            }
            if let slashIdx = token.firstIndex(of: "/") {
                token = String(token[..<slashIdx])
            }
            if let colonIdx = token.firstIndex(of: ":") {
                token = String(token[..<colonIdx])
            }
            guard !token.isEmpty else { continue }

            if token.contains("*") {
                if wildcardMatch(pattern: token, text: lowerHost) {
                    return true
                }
            } else if token.hasPrefix(".") {
                let suffix = String(token.dropFirst())
                if lowerHost == suffix || lowerHost.hasSuffix(token) {
                    return true
                }
            } else if lowerHost == token || lowerHost.hasSuffix("." + token) {
                return true
            }
        }
        return false
    }

    private static func wildcardMatch(pattern: String, text: String) -> Bool {
        let p = Array(pattern)
        let t = Array(text)
        var pi = 0
        var ti = 0
        var starIdx: Int?
        var matchIdx = 0

        while ti < t.count {
            if pi < p.count && (p[pi] == "?" || p[pi] == t[ti]) {
                pi += 1
                ti += 1
            } else if pi < p.count && p[pi] == "*" {
                starIdx = pi
                matchIdx = ti
                pi += 1
            } else if let star = starIdx {
                pi = star + 1
                matchIdx += 1
                ti = matchIdx
            } else {
                return false
            }
        }
        while pi < p.count && p[pi] == "*" {
            pi += 1
        }
        return pi == p.count
    }
}

public enum HARExporter {
    private struct HARRoot: Codable {
        let log: HARLog
    }

    private struct HARLog: Codable {
        let version: String
        let creator: HARCreator
        let entries: [HAREntry]
    }

    private struct HARCreator: Codable {
        let name: String
        let version: String
    }

    private struct HAREntry: Codable {
        let startedDateTime: String
        let time: Double
        let request: HARRequest
        let response: HARResponse
        let cache: [String: String]
        let timings: HARTimings
        let comment: String?
    }

    private struct HARHeader: Codable {
        let name: String
        let value: String
    }

    private struct HARQueryParam: Codable {
        let name: String
        let value: String
    }

    private struct HARPostData: Codable {
        let mimeType: String
        let text: String
    }

    private struct HARRequest: Codable {
        let method: String
        let url: String
        let httpVersion: String
        let headers: [HARHeader]
        let queryString: [HARQueryParam]
        let headersSize: Int
        let bodySize: Int
        let postData: HARPostData?
    }

    private struct HARContent: Codable {
        let size: Int
        let mimeType: String
        let text: String?
        let encoding: String?
    }

    private struct HARResponse: Codable {
        let status: Int
        let statusText: String
        let httpVersion: String
        let headers: [HARHeader]
        let content: HARContent
        let redirectURL: String
        let headersSize: Int
        let bodySize: Int
    }

    private struct HARTimings: Codable {
        let send: Double
        let wait: Double
        let receive: Double
    }

    private static let redactedPlaceholder = "[REDACTED]"

    private static let sensitiveHeaderExactNames: Set<String> = [
        "authorization",
        "proxy-authorization",
        "www-authenticate",
        "proxy-authenticate",
        "cookie",
        "set-cookie",
        "set-cookie2",
        "x-api-key",
        "api-key",
        "x-auth-token",
        "x-csrf-token",
        "x-xsrf-token",
        "x-session-token",
        "x-access-token",
        "x-secret",
        "x-token",
        "token"
    ]

    private static let sensitiveKeySubstrings: [String] = [
        "token",
        "secret",
        "password",
        "passwd",
        "passphrase",
        "apikey",
        "api_key",
        "api-key",
        "auth",
        "credential",
        "session",
        "cookie",
        "jwt",
        "signature",
        "subscription-key",
        "subscription_key",
        "private_key",
        "private-key",
        "access-key",
        "access_key",
        "bearer"
    ]

    private static let sensitiveQueryExactNames: Set<String> = [
        "key",
        "sig",
        "signature",
        "code",
        "otp",
        "totp",
        "mfa",
        "pwd",
        "pass",
        "pin",
        "cvv",
        "ssn",
        "sid",
        "ssid",
        "jwt",
        "bearer",
        "ticket",
        "assertion",
        "oauth_verifier",
        "client_secret",
        "access_token",
        "refresh_token",
        "id_token",
        "api_key",
        "apikey",
        "api-key"
    ]

    private static func isSensitiveHeaderName(_ name: String) -> Bool {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return false }
        if sensitiveHeaderExactNames.contains(lower) {
            return true
        }
        return sensitiveKeySubstrings.contains { lower.contains($0) }
    }

    private static func isSensitiveKeyName(_ name: String) -> Bool {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return false }
        if sensitiveQueryExactNames.contains(lower) || sensitiveHeaderExactNames.contains(lower) {
            return true
        }
        return sensitiveKeySubstrings.contains { lower.contains($0) }
    }

    private static func looksLikeInlineSecretToken(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 16 else { return false }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("bearer ") || lower.hasPrefix("basic ") {
            return true
        }
        if trimmed.hasPrefix("eyJ") {
            let segs = trimmed.split(separator: ".", omittingEmptySubsequences: false)
            if segs.count == 3 && segs.allSatisfy({ $0.count >= 4 }) {
                return true
            }
        }
        return false
    }

    private static func redactInlineTokens(in line: String) -> String {
        var output = line
        let patterns = [
            #"(?i)\b(bearer|basic)\s+[A-Za-z0-9._~+/=-]{8,}"#,
            #"\beyJ[A-Za-z0-9_-]{6,}\.eyJ[A-Za-z0-9_-]{6,}\.[A-Za-z0-9_-]{6,}\b"#
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(output.startIndex..<output.endIndex, in: output)
                output = regex.stringByReplacingMatches(
                    in: output,
                    range: range,
                    withTemplate: redactedPlaceholder
                )
            }
        }
        return output
    }

    private static func redactKeyValueDelimitedString(_ input: String, separator: Character) -> String {
        let parts = input.split(separator: separator, omittingEmptySubsequences: false)
        var modified = false
        let rewritten = parts.map { part -> String in
            let str = String(part)
            guard let eqIdx = str.firstIndex(of: "=") else {
                return str
            }
            let rawKey = String(str[..<eqIdx])
            let decodedKey = rawKey.removingPercentEncoding ?? rawKey
            let rawVal = String(str[str.index(after: eqIdx)...])
            let decodedVal = rawVal.removingPercentEncoding ?? rawVal
            if isSensitiveKeyName(decodedKey) || looksLikeInlineSecretToken(decodedVal) {
                modified = true
                return "\(rawKey)=\(redactedPlaceholder)"
            }
            return str
        }
        return modified ? rewritten.joined(separator: String(separator)) : input
    }

    private static func redactURLString(_ urlString: String) -> String {
        guard var comps = URLComponents(string: urlString) else {
            return redactMalformedURL(urlString)
        }
        if comps.user != nil {
            comps.user = redactedPlaceholder
        }
        if comps.password != nil {
            comps.password = redactedPlaceholder
        }
        if let items = comps.queryItems, !items.isEmpty {
            comps.queryItems = items.map { item in
                if isSensitiveKeyName(item.name) {
                    return URLQueryItem(name: item.name, value: redactedPlaceholder)
                }
                if let val = item.value, looksLikeInlineSecretToken(val) {
                    return URLQueryItem(name: item.name, value: redactedPlaceholder)
                }
                return item
            }
        }
        if let frag = comps.fragment, !frag.isEmpty {
            if frag.contains("=") {
                comps.fragment = redactInlineTokens(in: redactKeyValueDelimitedString(frag, separator: "&"))
            } else {
                comps.fragment = redactInlineTokens(in: frag)
            }
        }
        return comps.string ?? redactMalformedURL(urlString)
    }

    private static func redactMalformedURL(_ raw: String) -> String {
        let baseAndQuery: String
        let fragmentPart: String?
        if let hashIdx = raw.firstIndex(of: "#") {
            baseAndQuery = String(raw[..<hashIdx])
            let rawFrag = String(raw[raw.index(after: hashIdx)...])
            if rawFrag.contains("=") {
                fragmentPart = redactInlineTokens(in: redactKeyValueDelimitedString(rawFrag, separator: "&"))
            } else {
                fragmentPart = redactInlineTokens(in: rawFrag)
            }
        } else {
            baseAndQuery = raw
            fragmentPart = nil
        }

        let basePart: String
        let queryPart: String?
        if let qIdx = baseAndQuery.firstIndex(of: "?") {
            basePart = redactMalformedUserInfo(String(baseAndQuery[..<qIdx]))
            let rawQuery = String(baseAndQuery[baseAndQuery.index(after: qIdx)...])
            queryPart = redactInlineTokens(in: redactKeyValueDelimitedString(rawQuery, separator: "&"))
        } else {
            basePart = redactMalformedUserInfo(baseAndQuery)
            queryPart = nil
        }

        var rebuilt = basePart
        if let queryPart {
            rebuilt += "?" + queryPart
        }
        if let fragmentPart {
            rebuilt += "#" + fragmentPart
        }
        return rebuilt
    }

    private static func redactMalformedUserInfo(_ base: String) -> String {
        guard let schemeRange = base.range(of: "://") else {
            return base
        }
        let afterScheme = base[schemeRange.upperBound...]
        let authorityEnd = afterScheme.firstIndex(of: "/") ?? afterScheme.endIndex
        let authority = afterScheme[..<authorityEnd]
        guard let atIdx = authority.lastIndex(of: "@") else {
            return base
        }
        let userInfo = authority[..<atIdx]
        let hostAndRest = base[atIdx...]
        if userInfo.contains(":") {
            return "\(base[..<schemeRange.upperBound])\(redactedPlaceholder):\(redactedPlaceholder)\(hostAndRest)"
        }
        return "\(base[..<schemeRange.upperBound])\(redactedPlaceholder)\(hostAndRest)"
    }

    private static func redactJSONValue(_ value: Any) -> Any {
        if let dict = value as? [String: Any] {
            var out: [String: Any] = [:]
            out.reserveCapacity(dict.count)
            for (k, v) in dict {
                if isSensitiveKeyName(k) {
                    out[k] = redactedPlaceholder
                } else {
                    out[k] = redactJSONValue(v)
                }
            }
            return out
        }
        if let arr = value as? [Any] {
            return arr.map { redactJSONValue($0) }
        }
        if let str = value as? String {
            if looksLikeInlineSecretToken(str) {
                return redactedPlaceholder
            }
            var sanitized = str
            if sanitized.contains("://") {
                sanitized = redactURLsInText(sanitized)
            } else if sanitized.contains("?") && sanitized.contains("=") {
                sanitized = redactURLString(sanitized)
            }
            return redactInlineTokens(in: sanitized)
        }
        return value
    }

    private static func redactURLsInText(_ input: String) -> String {
        guard input.contains("://"),
              let urlRegex = try? NSRegularExpression(
                  pattern: #"[A-Za-z][A-Za-z0-9+.-]*://[^\s"'<>()\[\]{}]+"#
              ) else {
            return input
        }
        let nsText = input as NSString
        let matches = urlRegex.matches(in: input, range: NSRange(location: 0, length: nsText.length))
        guard !matches.isEmpty else { return input }
        let mutable = NSMutableString(string: input)
        for match in matches.reversed() {
            let candidate = nsText.substring(with: match.range)
            if candidate.contains("?") || candidate.contains("@") || candidate.contains("#") {
                mutable.replaceCharacters(in: match.range, with: redactURLString(candidate))
            }
        }
        return mutable as String
    }

    private static func redactBodyText(_ text: String, mimeType: String) -> String {
        if let data = text.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) {
            let sanitized = redactJSONValue(obj)
            if JSONSerialization.isValidJSONObject(sanitized),
               let encoded = try? JSONSerialization.data(withJSONObject: sanitized, options: [.sortedKeys]),
               let redactedStr = String(data: encoded, encoding: .utf8) {
                return redactedStr
            }
        }

        var result = text
        let lowerMime = mimeType.lowercased()
        if lowerMime.contains("x-www-form-urlencoded")
            || (!result.contains("\n") && !result.contains("://") && result.contains("=") && result.contains("&")) {
            result = redactKeyValueDelimitedString(result, separator: "&")
        }

        let lines = result.split(separator: "\n", omittingEmptySubsequences: false).map { rawLine -> String in
            var line = String(rawLine)
            if line.contains("://") {
                line = redactURLsInText(line)
            } else if line.contains("=") {
                line = redactKeyValueDelimitedString(line, separator: "&")
            }
            if let colonIdx = line.firstIndex(of: ":") {
                let key = String(line[..<colonIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
                let lowerKey = key.lowercased()
                let isScheme = lowerKey == "http" || lowerKey == "https" || lowerKey == "ws" || lowerKey == "wss"
                if !isScheme, !key.contains(" "), isSensitiveKeyName(key) {
                    line = "\(line[..<colonIdx]): \(redactedPlaceholder)"
                }
            }
            return redactInlineTokens(in: line)
        }
        return lines.joined(separator: "\n")
    }

    private static func redactHeaderValue(name: String, value: String) -> String {
        if isSensitiveHeaderName(name) || looksLikeInlineSecretToken(value) {
            return redactedPlaceholder
        }
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower == "location" || lower == "referer" || lower == "referrer"
            || (value.contains("://") && (value.contains("?") || value.contains("@") || value.contains("#"))) {
            return redactInlineTokens(in: redactURLString(value))
        }
        return redactInlineTokens(in: value)
    }

    public static func export(
        entries: [MITMCaptureEntry],
        appVersion: String = "1.0.8",
        redactSensitive: Bool = true
    ) throws -> Data {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        let harEntries: [HAREntry] = entries.map { entry in
            let reqHeaders = entry.requestHeaders.sorted { $0.key < $1.key }
                .map { pair in
                    HARHeader(
                        name: pair.key,
                        value: redactSensitive
                            ? redactHeaderValue(name: pair.key, value: pair.value)
                            : pair.value
                    )
                }
            let respHeaders = entry.responseHeaders.sorted { $0.key < $1.key }
                .map { pair in
                    HARHeader(
                        name: pair.key,
                        value: redactSensitive
                            ? redactHeaderValue(name: pair.key, value: pair.value)
                            : pair.value
                    )
                }

            let exportedURL = redactSensitive ? redactURLString(entry.urlString) : entry.urlString

            let queryParams: [HARQueryParam] = {
                guard let comps = URLComponents(string: entry.urlString), let items = comps.queryItems else {
                    return []
                }
                return items.map { item in
                    let isSecretParam = redactSensitive && (
                        isSensitiveKeyName(item.name)
                            || (item.value.map(looksLikeInlineSecretToken) == true)
                    )
                    let val = isSecretParam ? redactedPlaceholder : (item.value ?? "")
                    return HARQueryParam(name: item.name, value: val)
                }
            }()

            let reqMime = HTTPBodyDecoder.headerValue(
                named: "content-type",
                in: entry.requestHeaders
            ) ?? "application/octet-stream"
            let postData: HARPostData? = entry.requestBody.flatMap { body -> HARPostData? in
                guard !body.isEmpty else { return nil }
                let decoded = HTTPBodyDecoder.decode(body, headers: entry.requestHeaders)
                let rawText = HTTPBodyDecoder.decodeText(decoded.data, contentType: reqMime)
                let text: String
                if let rawText {
                    text = redactSensitive ? redactBodyText(rawText, mimeType: reqMime) : rawText
                } else if redactSensitive {
                    text = redactedPlaceholder
                } else {
                    text = decoded.data.base64EncodedString()
                }
                return HARPostData(mimeType: reqMime, text: text)
            }

            let respMime = HTTPBodyDecoder.headerValue(
                named: "content-type",
                in: entry.responseHeaders
            ) ?? "application/octet-stream"
            let respBody = entry.responseBody ?? Data()
            let respContent: HARContent
            if respBody.isEmpty {
                respContent = HARContent(size: 0, mimeType: respMime, text: "", encoding: nil)
            } else {
                let decodedResp = HTTPBodyDecoder.decode(respBody, headers: entry.responseHeaders)
                if let rawText = HTTPBodyDecoder.decodeText(decodedResp.data, contentType: respMime) {
                    let text = redactSensitive ? redactBodyText(rawText, mimeType: respMime) : rawText
                    respContent = HARContent(
                        size: decodedResp.data.count,
                        mimeType: respMime,
                        text: text,
                        encoding: nil
                    )
                } else if redactSensitive {
                    respContent = HARContent(
                        size: decodedResp.data.count,
                        mimeType: respMime,
                        text: redactedPlaceholder,
                        encoding: nil
                    )
                } else {
                    respContent = HARContent(
                        size: decodedResp.data.count,
                        mimeType: respMime,
                        text: decodedResp.data.base64EncodedString(),
                        encoding: "base64"
                    )
                }
            }

            let status = entry.statusCode ?? 0
            let statusText = status > 0
                ? HTTPURLResponse.localizedString(forStatusCode: status)
                : entry.disposition.rawValue

            let rawRedirect = HTTPBodyDecoder.headerValue(
                named: "location",
                in: entry.responseHeaders
            ) ?? ""
            let exportedRedirect = (redactSensitive && !rawRedirect.isEmpty)
                ? redactURLString(rawRedirect)
                : rawRedirect

            return HAREntry(
                startedDateTime: formatter.string(from: entry.timestamp),
                time: max(0, entry.durationMs),
                request: HARRequest(
                    method: entry.method,
                    url: exportedURL,
                    httpVersion: "HTTP/1.1",
                    headers: reqHeaders,
                    queryString: queryParams,
                    headersSize: -1,
                    bodySize: entry.requestBody?.count ?? 0,
                    postData: postData
                ),
                response: HARResponse(
                    status: status,
                    statusText: statusText,
                    httpVersion: "HTTP/1.1",
                    headers: respHeaders,
                    content: respContent,
                    redirectURL: exportedRedirect,
                    headersSize: -1,
                    bodySize: respBody.count
                ),
                cache: [:],
                timings: HARTimings(send: 0, wait: max(0, entry.durationMs), receive: 0),
                comment: entry.errorDescription
            )
        }

        let root = HARRoot(
            log: HARLog(
                version: "1.2",
                creator: HARCreator(name: "MacOver", version: appVersion),
                entries: harEntries
            )
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(root)
    }
}
