import Foundation
import PlayCoverCore
import Synchronization

public struct NetworkQueryParam: Codable, Equatable, Identifiable, Sendable {
    public let id: Int
    public let name: String
    public let value: String

    public init(id: Int, name: String, value: String) {
        self.id = id
        self.name = name
        self.value = value
    }
}

public enum MITMQueryParser {
    public static func queryItems(for urlString: String) -> [NetworkQueryParam] {
        guard let components = URLComponents(string: urlString),
              let items = components.queryItems else {
            return []
        }
        return items.enumerated().map { idx, item in
            NetworkQueryParam(id: idx, name: item.name, value: item.value ?? "")
        }
    }
}

public enum MITMCurlExporter {
    public static func cURLCommand(for entry: MITMCaptureEntry) -> String {
        var parts: [String] = ["curl", "-i", "-X", shellEscape(entry.method)]
        let sortedHeaders = entry.requestHeaders.sorted {
            $0.key.localizedCaseInsensitiveCompare($1.key) == .orderedAscending
        }
        for (name, value) in sortedHeaders {
            let lower = name.lowercased()
            if lower == "content-length" || lower == "proxy-connection" || lower == "host" {
                continue
            }
            parts.append("-H")
            parts.append(shellEscape("\(name): \(value)"))
        }
        if let body = entry.requestBody, !body.isEmpty {
            let decoded = HTTPBodyDecoder.decode(body, headers: entry.requestHeaders)
            if let text = String(data: decoded.data, encoding: .utf8),
               !text.contains("\0") {
                parts.append("--data-raw")
                parts.append(shellEscape(text))
            } else {
                let b64 = decoded.data.base64EncodedString()
                return "printf '%s' '\(b64)' | base64 -d | " + parts.joined(separator: " ") + " --data-binary @- " +
                    shellEscape(entry.urlString)
            }
        }
        parts.append(shellEscape(entry.urlString))
        return parts.joined(separator: " ")
    }

    private static func shellEscape(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }
}

public struct RewriteRequestPlan: Sendable {
    public var totalDelayMs: Int = 0
    public var fault: NetworkFaultKind?
    public var mockResponse: (
        statusCode: Int,
        headers: [String: String],
        body: Data,
        ruleID: UUID,
        ruleName: String
    )?
    public var redirect: (targetURL: String, statusCode: Int, ruleID: UUID, ruleName: String)?
    public var mapRemoteTarget: (
        scheme: String,
        host: String,
        port: Int,
        pathPrefix: String?,
        ruleID: UUID,
        ruleName: String
    )?
    public var requestHeaders: [(name: String, value: String)]
    public var requestHeaderMap: [String: String]
    public var needsRequestBodyBuffering: Bool = false
    public var requestBodyRules: [NetworkRewriteRule] = []
    public var mutations: [MITMMutationRecord] = []
    public var headersModified: Bool = false

    public var isShortCircuited: Bool {
        fault != nil || mockResponse != nil || redirect != nil
    }
}

public struct NetworkRewriteEngine: Sendable {
    private struct CompiledRewriteRule: Sendable {
        let rule: NetworkRewriteRule
        let allowedMethods: Set<String>
        let allowedStatusCodes: Set<Int>
        let compiledPattern: CanonicalNetworkRuleEngine.CompiledRewritePattern
        let appliesToRequest: Bool
        let appliesToResponseHeaders: Bool
        let appliesToResponseBody: Bool

        var appliesToResponse: Bool {
            appliesToResponseHeaders || appliesToResponseBody
        }

        init(_ rule: NetworkRewriteRule) {
            self.rule = rule
            self.allowedMethods = Set(rule.matcher.methods.map { $0.uppercased() })
            self.allowedStatusCodes = Set(rule.matcher.statusCodes)
            self.compiledPattern = CanonicalNetworkRuleEngine.CompiledRewritePattern(rule.matcher.urlPattern)
            switch rule.action {
            case .delay, .fault, .mockResponse, .redirect, .mapRemote:
                self.appliesToRequest = true
                self.appliesToResponseHeaders = false
                self.appliesToResponseBody = false
            case let .modifyHeaders(phase, _, _):
                self.appliesToRequest = (phase == .request)
                self.appliesToResponseHeaders = (phase == .response)
                self.appliesToResponseBody = false
            case let .replaceBody(phase, _, _, _), let .jsonPatchBody(phase, _):
                self.appliesToRequest = (phase == .request)
                self.appliesToResponseHeaders = false
                self.appliesToResponseBody = (phase == .response)
            }
        }

        func matches(upperMethod: String, host: String, urlString: String, lowerURL: String, statusCode: Int?) -> Bool {
            if !allowedMethods.isEmpty && !allowedMethods.contains(upperMethod) {
                return false
            }
            if let statusCode, !allowedStatusCodes.isEmpty && !allowedStatusCodes.contains(statusCode) {
                return false
            }
            return compiledPattern.matches(host: host, urlString: urlString, lowerURL: lowerURL)
        }
    }

    public let rules: [NetworkRewriteRule]
    private let compiledRules: [CompiledRewriteRule]
    private let requestCompiledRules: [CompiledRewriteRule]
    private let responseCompiledRules: [CompiledRewriteRule]
    private let responseBodyCompiledRules: [CompiledRewriteRule]

    public init(rules: [NetworkRewriteRule]) {
        self.rules = rules
        let enabled = rules.filter(\.enabled).map(CompiledRewriteRule.init)
        self.compiledRules = enabled
        self.requestCompiledRules = enabled.filter(\.appliesToRequest)
        self.responseCompiledRules = enabled.filter(\.appliesToResponse)
        self.responseBodyCompiledRules = enabled.filter(\.appliesToResponseBody)
    }

    public var isEmpty: Bool {
        compiledRules.isEmpty
    }

    public func matchingRules(
        method: String,
        host: String,
        urlString: String,
        statusCode: Int? = nil
    ) -> [NetworkRewriteRule] {
        matchingRules(in: compiledRules, method: method, host: host, urlString: urlString, statusCode: statusCode)
    }

    public func matchingResponseRules(
        method: String,
        host: String,
        urlString: String,
        statusCode: Int
    ) -> [NetworkRewriteRule] {
        matchingRules(
            in: responseCompiledRules,
            method: method,
            host: host,
            urlString: urlString,
            statusCode: statusCode
        )
    }

    private func matchingRules(
        in candidates: [CompiledRewriteRule],
        method: String,
        host: String,
        urlString: String,
        statusCode: Int?
    ) -> [NetworkRewriteRule] {
        guard !candidates.isEmpty else { return [] }
        let upperMethod = method.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let lowerURL = urlString.lowercased()
        var matched: [NetworkRewriteRule] = []
        for candidate in candidates where candidate.matches(
            upperMethod: upperMethod,
            host: host,
            urlString: urlString,
            lowerURL: lowerURL,
            statusCode: statusCode
        ) {
            matched.append(candidate.rule)
        }
        return matched
    }

    // swiftlint:disable:next function_parameter_count
    public func planRequest(
        method: String,
        scheme: String,
        host: String,
        port: Int,
        urlString: String,
        headers: [(name: String, value: String)],
        existingHeaderMap: [String: String]? = nil
    ) -> RewriteRequestPlan {
        guard !requestCompiledRules.isEmpty else {
            return RewriteRequestPlan(
                requestHeaders: headers,
                requestHeaderMap: existingHeaderMap ?? Self.headerMap(from: headers)
            )
        }
        let matches = matchingRules(
            in: requestCompiledRules,
            method: method,
            host: host,
            urlString: urlString,
            statusCode: nil
        )
        guard !matches.isEmpty else {
            return RewriteRequestPlan(
                requestHeaders: headers,
                requestHeaderMap: existingHeaderMap ?? Self.headerMap(from: headers)
            )
        }
        let initialHeaderMap = existingHeaderMap ?? Self.headerMap(from: headers)
        var workingHeaders = headers
        var plan = RewriteRequestPlan(
            requestHeaders: headers,
            requestHeaderMap: initialHeaderMap
        )

        for rule in matches {
            switch rule.action {
            case let .delay(milliseconds):
                let clamped = max(0, min(milliseconds, 30_000))
                if clamped > 0 {
                    plan.totalDelayMs = min(30_000, plan.totalDelayMs + clamped)
                    plan.mutations.append(MITMMutationRecord(
                        ruleID: rule.id,
                        ruleName: rule.name,
                        phase: "request",
                        actionType: rule.action.actionTypeTag,
                        summary: "Delay +\(clamped) ms"
                    ))
                }
            case let .fault(kind):
                if plan.fault == nil {
                    plan.fault = kind
                    let label: String
                    switch kind {
                    case .dropConnection: label = "Drop connection"
                    case let .httpStatus(code): label = "Fault HTTP \(code)"
                    }
                    plan.mutations.append(MITMMutationRecord(
                        ruleID: rule.id,
                        ruleName: rule.name,
                        phase: "request",
                        actionType: rule.action.actionTypeTag,
                        summary: label
                    ))
                }
            case let .mockResponse(statusCode, respHeaders, body, bodyIsBase64, delayMs):
                if plan.mockResponse == nil {
                    if delayMs > 0 {
                        plan.totalDelayMs = min(30_000, plan.totalDelayMs + min(delayMs, 30_000))
                    }
                    let bodyData: Data
                    if bodyIsBase64, let decoded = Data(base64Encoded: body) {
                        bodyData = decoded
                    } else {
                        bodyData = Data(body.utf8)
                    }
                    var safeHeaders: [String: String] = [:]
                    safeHeaders.reserveCapacity(respHeaders.count)
                    for (k, v) in respHeaders {
                        let trimmedKey = k.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard Self.isValidHeaderName(trimmedKey) else { continue }
                        safeHeaders[trimmedKey] = Self.sanitizeHeaderValue(v)
                    }
                    plan.mockResponse = (statusCode, safeHeaders, bodyData, rule.id, rule.name)
                    plan.mutations.append(MITMMutationRecord(
                        ruleID: rule.id,
                        ruleName: rule.name,
                        phase: "request",
                        actionType: rule.action.actionTypeTag,
                        summary: "Mock HTTP \(statusCode) (\(bodyData.count) B)"
                    ))
                }
            case let .redirect(targetURL, statusCode):
                if plan.redirect == nil {
                    let safeURL = Self.sanitizeHeaderValue(targetURL).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !safeURL.isEmpty, !Self.containsControlNewlineOrNull(targetURL) else {
                        continue
                    }
                    plan.redirect = (safeURL, statusCode, rule.id, rule.name)
                    plan.mutations.append(MITMMutationRecord(
                        ruleID: rule.id,
                        ruleName: rule.name,
                        phase: "request",
                        actionType: rule.action.actionTypeTag,
                        summary: "Redirect \(statusCode) -> \(safeURL)"
                    ))
                }
            case let .mapRemote(targetScheme, targetHost, targetPort, targetPathPrefix):
                let rawScheme = targetScheme ?? scheme
                guard !Self.containsControlNewlineOrNull(rawScheme),
                      !Self.containsControlNewlineOrNull(targetHost),
                      !(targetPathPrefix.map(Self.containsControlNewlineOrNull) ?? false) else {
                    continue
                }
                let cleanHost = targetHost.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleanHost.isEmpty else { continue }
                let nextScheme = !rawScheme.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? rawScheme.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    : scheme
                let nextPort = targetPort ?? (nextScheme == "https" ? 443 : 80)
                let cleanPrefix = targetPathPrefix.map { Self.sanitizeHeaderValue($0) }
                plan.mapRemoteTarget = (nextScheme, cleanHost, nextPort, cleanPrefix, rule.id, rule.name)
                plan.mutations.append(MITMMutationRecord(
                    ruleID: rule.id,
                    ruleName: rule.name,
                    phase: "request",
                    actionType: rule.action.actionTypeTag,
                    summary: "Map remote -> \(nextScheme)://\(cleanHost):\(nextPort)"
                ))
            case let .modifyHeaders(phase, set, remove) where phase == .request:
                workingHeaders = Self.applyHeaderMutations(workingHeaders, set: set, remove: remove)
                plan.headersModified = true
                plan.mutations.append(MITMMutationRecord(
                    ruleID: rule.id,
                    ruleName: rule.name,
                    phase: "request",
                    actionType: rule.action.actionTypeTag,
                    summary: "Headers +\(set.count)/-\(remove.count)"
                ))
            case let .replaceBody(phase, _, _, _) where phase == .request:
                plan.needsRequestBodyBuffering = true
                plan.requestBodyRules.append(rule)
            case let .jsonPatchBody(phase, _) where phase == .request:
                plan.needsRequestBodyBuffering = true
                plan.requestBodyRules.append(rule)
            default:
                break
            }
        }
        plan.requestHeaders = workingHeaders
        if plan.headersModified {
            plan.requestHeaderMap = Self.headerMap(from: workingHeaders)
        }
        return plan
    }

    public func needsResponseBodyBuffering(method: String, host: String, urlString: String, statusCode: Int) -> Bool {
        guard !responseBodyCompiledRules.isEmpty else { return false }
        let upperMethod = method.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let lowerURL = urlString.lowercased()
        return responseBodyCompiledRules.contains { candidate in
            candidate.matches(
                upperMethod: upperMethod,
                host: host,
                urlString: urlString,
                lowerURL: lowerURL,
                statusCode: statusCode
            )
        }
    }

    public func applyRequestBodyMutations(
        rawBody: Data,
        headers: [(name: String, value: String)],
        rules: [NetworkRewriteRule]
    ) -> (body: Data, headers: [(name: String, value: String)], mutations: [MITMMutationRecord], modified: Bool) {
        applyBodyAndHeaderMutations(
            rawBody: rawBody,
            headers: headers,
            rules: rules,
            phase: .request
        )
    }

    // swiftlint:disable:next function_parameter_count
    public func applyResponseMutations(
        method: String,
        host: String,
        urlString: String,
        statusCode: Int,
        headers: [(name: String, value: String)],
        rawBody: Data?
    ) -> (
        headers: [(name: String, value: String)],
        body: Data?,
        mutations: [MITMMutationRecord],
        headersModified: Bool,
        bodyModified: Bool
    ) {
        let matches = matchingResponseRules(method: method, host: host, urlString: urlString, statusCode: statusCode)
        return applyResponseMutations(matchedRules: matches, headers: headers, rawBody: rawBody)
    }

    public func applyResponseMutations(
        matchedRules: [NetworkRewriteRule],
        headers: [(name: String, value: String)],
        rawBody: Data?
    ) -> (
        headers: [(name: String, value: String)],
        body: Data?,
        mutations: [MITMMutationRecord],
        headersModified: Bool,
        bodyModified: Bool
    ) {
        guard !matchedRules.isEmpty else {
            return (headers, rawBody, [], false, false)
        }
        var workingHeaders = headers
        var mutations: [MITMMutationRecord] = []
        var headersModified = false
        var bodyRules: [NetworkRewriteRule] = []

        for rule in matchedRules {
            switch rule.action {
            case let .modifyHeaders(phase, set, remove) where phase == .response:
                workingHeaders = Self.applyHeaderMutations(workingHeaders, set: set, remove: remove)
                headersModified = true
                mutations.append(MITMMutationRecord(
                    ruleID: rule.id,
                    ruleName: rule.name,
                    phase: "response",
                    actionType: rule.action.actionTypeTag,
                    summary: "Headers +\(set.count)/-\(remove.count)"
                ))
            case let .replaceBody(phase, _, _, _) where phase == .response:
                bodyRules.append(rule)
            case let .jsonPatchBody(phase, _) where phase == .response:
                bodyRules.append(rule)
            default:
                break
            }
        }

        if let rawBody, !bodyRules.isEmpty {
            let bodyOut = applyBodyAndHeaderMutations(
                rawBody: rawBody,
                headers: workingHeaders,
                rules: bodyRules,
                phase: .response
            )
            mutations.append(contentsOf: bodyOut.mutations)
            return (
                bodyOut.headers,
                bodyOut.body,
                mutations,
                headersModified || bodyOut.modified,
                bodyOut.modified
            )
        }
        return (workingHeaders, rawBody, mutations, headersModified, false)
    }

    private func applyBodyAndHeaderMutations(
        rawBody: Data,
        headers: [(name: String, value: String)],
        rules: [NetworkRewriteRule],
        phase: NetworkRewritePhase
    ) -> (body: Data, headers: [(name: String, value: String)], mutations: [MITMMutationRecord], modified: Bool) {
        guard !rules.isEmpty else {
            return (rawBody, headers, [], false)
        }
        let headerMap = Self.headerMap(from: headers)
        let decoded = HTTPBodyDecoder.decode(rawBody, headers: headerMap)
        guard !decoded.decodingFailed, !decoded.outputTruncated else {
            return (rawBody, headers, [], false)
        }
        var currentData = decoded.data
        var modified = false
        var mutations: [MITMMutationRecord] = []

        for rule in rules {
            switch rule.action {
            case let .replaceBody(rPhase, find, replace, isRegex) where rPhase == phase:
                guard !find.isEmpty, var text = String(data: currentData, encoding: .utf8) else { continue }
                let updated: String
                if isRegex {
                    guard let regex = Self.compiledRegex(pattern: find, options: []) else { continue }
                    let range = NSRange(text.startIndex..<text.endIndex, in: text)
                    updated = regex.stringByReplacingMatches(in: text, range: range, withTemplate: replace)
                } else {
                    updated = text.replacingOccurrences(of: find, with: replace)
                }
                if updated != text {
                    text = updated
                    currentData = Data(text.utf8)
                    modified = true
                    mutations.append(MITMMutationRecord(
                        ruleID: rule.id,
                        ruleName: rule.name,
                        phase: phase.rawValue,
                        actionType: rule.action.actionTypeTag,
                        summary: "Body replace '\(find)'"
                    ))
                }
            case let .jsonPatchBody(rPhase, ops) where rPhase == phase:
                if let patched = Self.applyJSONPatch(operations: ops, to: currentData), patched != currentData {
                    currentData = patched
                    modified = true
                    mutations.append(MITMMutationRecord(
                        ruleID: rule.id,
                        ruleName: rule.name,
                        phase: phase.rawValue,
                        actionType: rule.action.actionTypeTag,
                        summary: "JSON patch (\(ops.count) ops)"
                    ))
                }
            default:
                break
            }
        }

        if !modified {
            return (rawBody, headers, [], false)
        }
        let cleanHeaders = Self.applyHeaderMutations(
            headers,
            set: [:],
            remove: ["content-encoding", "transfer-encoding", "content-length"]
        )
        return (currentData, cleanHeaders, mutations, true)
    }

    private struct RegexCacheKey: Hashable, Sendable {
        let pattern: String
        let optionsRawValue: UInt
    }

    private struct RegexCacheState: @unchecked Sendable {
        var entries: [RegexCacheKey: NSRegularExpression] = [:]
        var insertionOrder: [RegexCacheKey] = []
    }

    private static let maxRegexPatternLength = 1024
    private static let maxRegexGroupDepth = 16
    private static let maxCachedRegexes = 256
    private static let regexCache = Mutex<RegexCacheState>(RegexCacheState())

    /// Validates a user-supplied regex pattern against excessive length, deep nesting,
    /// and catastrophic backtracking (nested quantifiers / quantified alternations).
    public static func isSafeRegexPattern(_ pattern: String) -> Bool {
        guard !pattern.isEmpty, pattern.count <= maxRegexPatternLength else {
            return false
        }
        struct GroupFrame {
            var hasQuantifier = false
            var hasAlternation = false
            var hasRepeatingSubexpr = false
        }
        var stack: [GroupFrame] = [GroupFrame()]
        let chars = Array(pattern)
        var i = 0
        var lastTokenWasQuantifiable = false
        var lastTokenWasGroup = false
        var poppedGroupFrame: GroupFrame?

        func isQuantifierAt(_ idx: Int) -> Int? {
            guard idx < chars.count else { return nil }
            let ch = chars[idx]
            if ch == "*" || ch == "+" || ch == "?" {
                var end = idx + 1
                if end < chars.count && (chars[end] == "?" || chars[end] == "+") {
                    end += 1
                }
                return end
            }
            if ch == "{" {
                var j = idx + 1
                var hasDigit = false
                while j < chars.count && chars[j].isASCII && chars[j].isNumber {
                    hasDigit = true
                    j += 1
                }
                guard hasDigit, j < chars.count else { return nil }
                if chars[j] == "," {
                    j += 1
                    while j < chars.count && chars[j].isASCII && chars[j].isNumber {
                        j += 1
                    }
                }
                guard j < chars.count, chars[j] == "}" else { return nil }
                var end = j + 1
                if end < chars.count && (chars[end] == "?" || chars[end] == "+") {
                    end += 1
                }
                return end
            }
            return nil
        }

        while i < chars.count {
            let ch = chars[i]
            if ch == "\\" {
                i += 2
                lastTokenWasQuantifiable = true
                lastTokenWasGroup = false
                poppedGroupFrame = nil
                continue
            }
            if ch == "[" {
                i += 1
                if i < chars.count && chars[i] == "^" { i += 1 }
                if i < chars.count && chars[i] == "]" { i += 1 }
                while i < chars.count && chars[i] != "]" {
                    if chars[i] == "\\" {
                        i += 2
                    } else {
                        i += 1
                    }
                }
                guard i < chars.count else { return false }
                i += 1
                lastTokenWasQuantifiable = true
                lastTokenWasGroup = false
                poppedGroupFrame = nil
                continue
            }
            if ch == "(" {
                if stack.count > maxRegexGroupDepth {
                    return false
                }
                stack.append(GroupFrame())
                i += 1
                lastTokenWasQuantifiable = false
                lastTokenWasGroup = false
                poppedGroupFrame = nil
                continue
            }
            if ch == ")" {
                guard stack.count > 1 else { return false }
                let popped = stack.removeLast()
                if popped.hasQuantifier || popped.hasRepeatingSubexpr || popped.hasAlternation {
                    stack[stack.count - 1].hasRepeatingSubexpr = true
                }
                poppedGroupFrame = popped
                lastTokenWasQuantifiable = true
                lastTokenWasGroup = true
                i += 1
                continue
            }
            if ch == "|" {
                stack[stack.count - 1].hasAlternation = true
                lastTokenWasQuantifiable = false
                lastTokenWasGroup = false
                poppedGroupFrame = nil
                i += 1
                continue
            }
            if lastTokenWasQuantifiable, let quantEnd = isQuantifierAt(i) {
                let quantSlice = String(chars[i..<quantEnd])
                let isRepeating = !quantSlice.hasPrefix("?") && quantSlice != "{0}" && quantSlice != "{1}"
                if lastTokenWasGroup, let group = poppedGroupFrame, isRepeating {
                    if group.hasQuantifier || group.hasRepeatingSubexpr || group.hasAlternation {
                        return false
                    }
                }
                if isRepeating {
                    stack[stack.count - 1].hasQuantifier = true
                    stack[stack.count - 1].hasRepeatingSubexpr = true
                }
                lastTokenWasQuantifiable = false
                lastTokenWasGroup = false
                poppedGroupFrame = nil
                i = quantEnd
                continue
            }
            lastTokenWasQuantifiable = ch != "^" && ch != "$"
            lastTokenWasGroup = false
            poppedGroupFrame = nil
            i += 1
        }
        return stack.count == 1
    }

    public static func compiledRegex(
        pattern: String,
        options: NSRegularExpression.Options = []
    ) -> NSRegularExpression? {
        let key = RegexCacheKey(pattern: pattern, optionsRawValue: options.rawValue)
        if let cached = regexCache.withLock({ $0.entries[key] }) {
            return cached
        }
        guard isSafeRegexPattern(pattern) else { return nil }
        guard let compiled = try? NSRegularExpression(pattern: pattern, options: options) else {
            return nil
        }
        regexCache.withLock { state in
            if state.entries[key] == nil {
                state.entries[key] = compiled
                state.insertionOrder.append(key)
                if state.insertionOrder.count > maxCachedRegexes {
                    let evicted = state.insertionOrder.removeFirst()
                    state.entries.removeValue(forKey: evicted)
                }
            }
        }
        return compiled
    }

    public static func containsControlNewlineOrNull(_ value: String) -> Bool {
        value.unicodeScalars.contains { $0.value == 0x0A || $0.value == 0x0D || $0.value == 0x00 }
    }

    public static func sanitizeHeaderValue(_ value: String) -> String {
        guard containsControlNewlineOrNull(value) else { return value }
        return String(value.unicodeScalars.filter { $0.value != 0x0A && $0.value != 0x0D && $0.value != 0x00 })
    }

    public static func isValidHeaderName(_ name: String) -> Bool {
        guard !name.isEmpty else { return false }
        return name.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return v > 0x20 && v < 0x7F && v != 0x3A
        }
    }

    public static func applyHeaderMutations(
        _ headers: [(name: String, value: String)],
        set: [String: String],
        remove: [String]
    ) -> [(name: String, value: String)] {
        let removeSet = Set(remove.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        var setByLower: [String: (name: String, value: String)] = [:]
        for (k, v) in set {
            let trimmed = k.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isValidHeaderName(trimmed) else { continue }
            setByLower[trimmed.lowercased()] = (trimmed, sanitizeHeaderValue(v))
        }

        var result: [(name: String, value: String)] = []
        var appliedLower = Set<String>()
        for (name, value) in headers {
            let lower = name.lowercased()
            if removeSet.contains(lower) {
                continue
            }
            if let override = setByLower[lower] {
                if !appliedLower.contains(lower) {
                    result.append(override)
                    appliedLower.insert(lower)
                }
            } else {
                result.append((name, value))
            }
        }
        for lower in setByLower.keys.sorted() where !appliedLower.contains(lower) {
            if let entry = setByLower[lower] {
                result.append(entry)
            }
        }
        return result
    }

    public static func headerMap(from headers: [(name: String, value: String)]) -> [String: String] {
        var map: [String: String] = [:]
        map.reserveCapacity(headers.count)
        var lowerToKey: [String: String] = [:]
        lowerToKey.reserveCapacity(headers.count)
        for (name, value) in headers {
            let lower = name.lowercased()
            if let existingKey = lowerToKey[lower], let existingValue = map.removeValue(forKey: existingKey) {
                map[name] = "\(existingValue), \(value)"
            } else {
                map[name] = value
            }
            lowerToKey[lower] = name
        }
        return map
    }

    // MARK: - JSON Path Patching

    private enum JSONPathSegment {
        case key(String)
        case index(Int)
    }

    public static func applyJSONPatch(operations: [JSONBodyPatchOp], to data: Data) -> Data? {
        guard !operations.isEmpty,
              var root = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
            return nil
        }
        var changed = false
        for op in operations {
            let segments = parseJSONPath(op.path)
            guard !segments.isEmpty else { continue }
            switch op.op {
            case .set:
                let replacementValue = parsePatchValue(op.valueJSON)
                if setJSONValue(replacementValue, at: segments[...], in: &root) {
                    changed = true
                }
            case .remove:
                if removeJSONValue(at: segments[...], in: &root) {
                    changed = true
                }
            }
        }
        guard changed, JSONSerialization.isValidJSONObject(root) else {
            return changed ? try? JSONSerialization.data(withJSONObject: root, options: [.fragmentsAllowed]) : nil
        }
        return try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
    }

    private static func parsePatchValue(_ raw: String?) -> Any {
        guard let raw else { return NSNull() }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let jsonData = trimmed.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: jsonData, options: [.fragmentsAllowed]) {
            return parsed
        }
        return raw
    }

    private static func parseJSONPath(_ raw: String) -> [JSONPathSegment] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let clean = trimmed.hasPrefix("$.")
            ? String(trimmed.dropFirst(2))
            : (trimmed.hasPrefix("$") ? String(trimmed.dropFirst()) : trimmed)
        var segments: [JSONPathSegment] = []
        for token in clean.split(separator: ".", omittingEmptySubsequences: true) {
            var part = String(token)
            if let bracketStart = part.firstIndex(of: "[") {
                let keyPart = String(part[..<bracketStart])
                if !keyPart.isEmpty {
                    segments.append(.key(keyPart))
                }
                part = String(part[bracketStart...])
                while part.hasPrefix("["), let close = part.firstIndex(of: "]") {
                    let inner = String(part[part.index(after: part.startIndex)..<close])
                    if let idx = Int(inner), idx >= 0 {
                        segments.append(.index(idx))
                    }
                    let nextStart = part.index(after: close)
                    part = String(part[nextStart...])
                }
            } else if !part.isEmpty {
                segments.append(.key(part))
            }
        }
        return segments
    }

    private static func setJSONValue(
        _ value: Any,
        at path: ArraySlice<JSONPathSegment>,
        in current: inout Any
    ) -> Bool {
        guard let head = path.first else {
            current = value
            return true
        }
        let tail = path.dropFirst()
        switch head {
        case let .key(k):
            guard var dict = current as? [String: Any] else { return false }
            if tail.isEmpty {
                dict[k] = value
                current = dict
                return true
            }
            var child = dict[k] ?? (isNextIndex(tail.first) ? [Any]() : [String: Any]())
            guard setJSONValue(value, at: tail, in: &child) else { return false }
            dict[k] = child
            current = dict
            return true
        case let .index(idx):
            guard var arr = current as? [Any], idx >= 0, idx < arr.count else { return false }
            if tail.isEmpty {
                arr[idx] = value
                current = arr
                return true
            }
            var child = arr[idx]
            guard setJSONValue(value, at: tail, in: &child) else { return false }
            arr[idx] = child
            current = arr
            return true
        }
    }

    private static func removeJSONValue(at path: ArraySlice<JSONPathSegment>, in current: inout Any) -> Bool {
        guard let head = path.first else { return false }
        let tail = path.dropFirst()
        switch head {
        case let .key(k):
            guard var dict = current as? [String: Any] else { return false }
            if tail.isEmpty {
                let removed = dict.removeValue(forKey: k) != nil
                current = dict
                return removed
            }
            guard var child = dict[k], removeJSONValue(at: tail, in: &child) else { return false }
            dict[k] = child
            current = dict
            return true
        case let .index(idx):
            guard var arr = current as? [Any], idx >= 0, idx < arr.count else { return false }
            if tail.isEmpty {
                arr.remove(at: idx)
                current = arr
                return true
            }
            var child = arr[idx]
            guard removeJSONValue(at: tail, in: &child) else { return false }
            arr[idx] = child
            current = arr
            return true
        }
    }

    private static func isNextIndex(_ segment: JSONPathSegment?) -> Bool {
        if case .index = segment { return true }
        return false
    }
}
