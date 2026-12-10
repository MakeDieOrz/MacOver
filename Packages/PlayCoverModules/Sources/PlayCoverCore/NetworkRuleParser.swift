//
//  NetworkRuleParser.swift
//  PlayCover
//

@preconcurrency import CPlayCoverNetRules
import Foundation

public enum NetworkRuleAction: Equatable, Sendable {
    case defaultBlock
    case forceMock200
    case forceFail
}

public enum NetworkRuleDecision: Equatable, Sendable {
    case pass
    case allow
    case block(NetworkRuleAction)
}

public struct NetworkRuleAttribution: Equatable, Sendable {
    public let decision: NetworkRuleDecision
    public let matchedRuleIndex: Int?
    public let matchedRule: String?

    public init(decision: NetworkRuleDecision, matchedRuleIndex: Int? = nil, matchedRule: String? = nil) {
        self.decision = decision
        self.matchedRuleIndex = matchedRuleIndex
        self.matchedRule = matchedRule
    }
}

public struct MITMScopeDecision: Equatable, Sendable {
    public let decrypt: Bool
    public let matchedRuleIndex: Int?
    public let matchedRule: String?

    public init(decrypt: Bool, matchedRuleIndex: Int? = nil, matchedRule: String? = nil) {
        self.decrypt = decrypt
        self.matchedRuleIndex = matchedRuleIndex
        self.matchedRule = matchedRule
    }
}

public struct NetworkRuleDryRunResult: Codable, Equatable, Sendable {
    public let method: String
    public let host: String
    public let urlString: String
    public let mitmDecrypt: Bool
    public let mitmMatchedRule: String?
    public let mitmMatchedRuleIndex: Int?
    public let decision: String
    public let action: String?
    public let matchedRule: String?
    public let matchedRuleIndex: Int?
    public let matchedRewriteRuleIDs: [UUID]
    public let matchedRewriteRuleNames: [String]

    public init(
        method: String,
        host: String,
        urlString: String,
        mitmDecrypt: Bool,
        mitmMatchedRule: String?,
        mitmMatchedRuleIndex: Int?,
        decision: String,
        action: String?,
        matchedRule: String?,
        matchedRuleIndex: Int?,
        matchedRewriteRuleIDs: [UUID],
        matchedRewriteRuleNames: [String]
    ) {
        self.method = method
        self.host = host
        self.urlString = urlString
        self.mitmDecrypt = mitmDecrypt
        self.mitmMatchedRule = mitmMatchedRule
        self.mitmMatchedRuleIndex = mitmMatchedRuleIndex
        self.decision = decision
        self.action = action
        self.matchedRule = matchedRule
        self.matchedRuleIndex = matchedRuleIndex
        self.matchedRewriteRuleIDs = matchedRewriteRuleIDs
        self.matchedRewriteRuleNames = matchedRewriteRuleNames
    }
}

private final class PTRegexBox {
    let regex: NSRegularExpression
    init(_ regex: NSRegularExpression) {
        self.regex = regex
    }
}

private struct RegexEvalTLSContext {
    let cStringPtr: UnsafePointer<CChar>
    let nsText: NSString
    let utf16Length: Int
}

private let regexEvalTLSKey: pthread_key_t = {
    var key = pthread_key_t(0)
    pthread_key_create(&key, nil)
    return key
}()

private func withActiveURLCString<R>(_ urlString: String, _ body: (UnsafePointer<CChar>) -> R) -> R {
    let nsText = urlString as NSString
    let utf16Length = nsText.length
    return urlString.withCString { urlPtr in
        var ctx = RegexEvalTLSContext(cStringPtr: urlPtr, nsText: nsText, utf16Length: utf16Length)
        let prev = pthread_getspecific(regexEvalTLSKey)
        return withUnsafeMutablePointer(to: &ctx) { ctxPtr in
            pthread_setspecific(regexEvalTLSKey, ctxPtr)
            defer { pthread_setspecific(regexEvalTLSKey, prev) }
            return body(urlPtr)
        }
    }
}

private func makeSwiftRegexOps() -> pt_net_regex_ops_t {
    pt_net_regex_ops_t(
        compile: { patternPtr, _ in
            guard let patternPtr else { return nil }
            let pattern = String(cString: patternPtr)
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
                return nil
            }
            return Unmanaged.passRetained(PTRegexBox(regex)).toOpaque()
        },
        matches: { compiledPtr, textPtr, _ in
            guard let compiledPtr, let textPtr else { return false }
            let box = Unmanaged<PTRegexBox>.fromOpaque(compiledPtr).takeUnretainedValue()
            if let rawCtx = pthread_getspecific(regexEvalTLSKey) {
                let ctx = rawCtx.assumingMemoryBound(to: RegexEvalTLSContext.self).pointee
                if ctx.cStringPtr == textPtr {
                    return box.regex.firstMatch(
                        in: ctx.nsText as String,
                        options: [],
                        range: NSRange(location: 0, length: ctx.utf16Length)
                    ) != nil
                }
            }
            let text = String(cString: textPtr)
            let range = NSRange(location: 0, length: (text as NSString).length)
            return box.regex.firstMatch(in: text, options: [], range: range) != nil
        },
        release: { compiledPtr, _ in
            guard let compiledPtr else { return }
            Unmanaged<PTRegexBox>.fromOpaque(compiledPtr).release()
        },
        ctx: nil
    )
}

/// Canonical network rule compiler/evaluator backed by shared `CPlayCoverNetRules` (`PTNetRuleCore`).
public struct CanonicalNetworkRuleEngine: Sendable {
    private final class HandleBox: @unchecked Sendable {
        let ptr: OpaquePointer?

        init(rawPatterns: [String]) {
            var ops = makeSwiftRegexOps()
            self.ptr = Self.withCStringArray(rawPatterns) { cPtrs, count in
                pt_net_rule_set_compile(cPtrs, count, &ops)
            }
        }

        deinit {
            if let ptr {
                pt_net_rule_set_destroy(ptr)
            }
        }

        static func withCStringArray<R>(
            _ strings: [String],
            _ body: (UnsafePointer<UnsafePointer<CChar>?>?, Int) -> R
        ) -> R {
            if strings.isEmpty {
                return body(nil, 0)
            }
            let cStrings = strings.map { strdup($0) }
            defer {
                for p in cStrings {
                    free(p)
                }
            }
            let constPtrs = cStrings.map { UnsafePointer<CChar>($0) }
            return constPtrs.withUnsafeBufferPointer { buf in
                body(buf.baseAddress, buf.count)
            }
        }
    }

    private let handle: HandleBox

    public init(rawPatterns: [String]) {
        self.handle = HandleBox(rawPatterns: rawPatterns)
    }

    public func evaluate(host: String, urlString: String) -> NetworkRuleDecision {
        evaluateWithAttribution(host: host, urlString: urlString).decision
    }

    public func evaluateWithAttribution(host: String, urlString: String) -> NetworkRuleAttribution {
        guard let setPtr = handle.ptr else {
            return NetworkRuleAttribution(decision: .pass)
        }
        var result = pt_net_eval_result_t(action: PT_NET_ACTION_PASS, matched_index: -1, matched_rule: nil)
        host.withCString { hostPtr in
            withActiveURLCString(urlString) { urlPtr in
                _ = pt_net_rule_set_eval_url(setPtr, hostPtr, urlPtr, &result)
            }
        }
        return Self.attribution(from: result)
    }

    /// Host-level evaluation for opaque HTTPS CONNECT tunnels (mirrors `ps_should_block_host_cstr`).
    public func evaluateHostForTunnel(host: String) -> NetworkRuleDecision {
        evaluateHostForTunnelWithAttribution(host: host).decision
    }

    public func evaluateHostForTunnelWithAttribution(host: String) -> NetworkRuleAttribution {
        guard let setPtr = handle.ptr else {
            return NetworkRuleAttribution(decision: .pass)
        }
        var result = pt_net_eval_result_t(action: PT_NET_ACTION_PASS, matched_index: -1, matched_rule: nil)
        host.withCString { hostPtr in
            _ = pt_net_rule_set_eval_host_tunnel(setPtr, hostPtr, &result)
        }
        return Self.attribution(from: result)
    }

    public func evaluateMITMScope(
        host: String,
        urlString: String? = nil,
        mitmAllHosts: Bool,
        legacyPatterns: [String]
    ) -> MITMScopeDecision {
        guard let setPtr = handle.ptr else {
            return MITMScopeDecision(decrypt: mitmAllHosts)
        }
        var result = pt_net_eval_result_t(action: PT_NET_ACTION_MITM_BYPASS, matched_index: -1, matched_rule: nil)
        let shouldDecrypt: Bool = host.withCString { hostPtr in
            HandleBox.withCStringArray(legacyPatterns) { legacyPtrs, legacyCount in
                if let urlString {
                    return withActiveURLCString(urlString) { urlPtr in
                        pt_net_rule_set_eval_mitm_scope(
                            setPtr,
                            hostPtr,
                            urlPtr,
                            mitmAllHosts,
                            legacyPtrs,
                            legacyCount,
                            &result
                        )
                    }
                } else {
                    return pt_net_rule_set_eval_mitm_scope(
                        setPtr,
                        hostPtr,
                        nil,
                        mitmAllHosts,
                        legacyPtrs,
                        legacyCount,
                        &result
                    )
                }
            }
        }
        let idx: Int? = result.matched_index >= 0 ? Int(result.matched_index) : nil
        let rule: String? = result.matched_rule.map { String(cString: $0) }
        return MITMScopeDecision(decrypt: shouldDecrypt, matchedRuleIndex: idx, matchedRule: rule)
    }

    public struct CompiledRewritePattern: Sendable {
        private let isMatchAll: Bool
        private let ruleEngine: CanonicalNetworkRuleEngine?
        private let lowerPattern: String
        private let hasWildcard: Bool

        public init(_ rawPattern: String) {
            let trimmed = rawPattern.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                self.isMatchAll = true
                self.ruleEngine = nil
                self.lowerPattern = ""
                self.hasWildcard = false
                return
            }
            self.isMatchAll = false
            let normalizedLine = trimmed.hasPrefix("@@") || trimmed.hasPrefix("!")
                ? String(trimmed.dropFirst(trimmed.hasPrefix("@@") ? 2 : 1))
                : trimmed
            self.ruleEngine = CanonicalNetworkRuleEngine(rawPatterns: [normalizedLine])
            self.lowerPattern = trimmed.lowercased()
            self.hasWildcard = lowerPattern.contains("*")
        }

        public func matches(host: String, urlString: String, lowerURL: String? = nil) -> Bool {
            if isMatchAll {
                return true
            }
            if let ruleEngine, case .block = ruleEngine.evaluate(host: host, urlString: urlString) {
                return true
            }
            let resolvedLowerURL = lowerURL ?? urlString.lowercased()
            if !hasWildcard, resolvedLowerURL.contains(lowerPattern) {
                return true
            }
            if hasWildcard {
                return lowerPattern.withCString { patPtr in
                    resolvedLowerURL.withCString { urlPtr in
                        Darwin.fnmatch(patPtr, urlPtr, 0) == 0
                    }
                }
            }
            return false
        }
    }

    public static func matchesRewritePattern(_ rawPattern: String, host: String, urlString: String) -> Bool {
        CompiledRewritePattern(rawPattern).matches(host: host, urlString: urlString)
    }

    public func dryRun(
        method: String = "GET",
        urlString: String,
        enableNetworkRules: Bool,
        networkBlockMock200: Bool,
        mitmAllHosts: Bool,
        mitmHostPatterns: [String],
        rewriteRules: [NetworkRewriteRule] = []
    ) -> NetworkRuleDryRunResult {
        let trimmedURL = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        let components = URLComponents(string: trimmedURL)
        let fallbackHost = trimmedURL.contains("://") ? "" : (trimmedURL.components(separatedBy: "/").first ?? "")
        let host = components?.host ?? fallbackHost
        let mitmScope = evaluateMITMScope(
            host: host,
            urlString: trimmedURL.isEmpty ? nil : trimmedURL,
            mitmAllHosts: mitmAllHosts,
            legacyPatterns: mitmHostPatterns
        )

        let attr = enableNetworkRules
            ? evaluateWithAttribution(host: host, urlString: trimmedURL)
            : NetworkRuleAttribution(decision: .pass)

        let decisionName: String
        let actionName: String?
        switch attr.decision {
        case .pass:
            decisionName = "pass"
            actionName = nil
        case .allow:
            decisionName = "allow"
            actionName = "allow"
        case let .block(act):
            decisionName = "block"
            switch act {
            case .forceMock200:
                actionName = "mock200"
            case .forceFail:
                actionName = "fail"
            case .defaultBlock:
                actionName = networkBlockMock200 ? "mock200" : "block"
            }
        }

        let upperMethod = method.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let matchingRewrites = rewriteRules.filter { rule in
            guard rule.enabled else { return false }
            if !rule.matcher.methods.isEmpty {
                let allowedMethods = Set(rule.matcher.methods.map { $0.uppercased() })
                if !allowedMethods.contains(upperMethod) {
                    return false
                }
            }
            return Self.matchesRewritePattern(rule.matcher.urlPattern, host: host, urlString: trimmedURL)
        }

        return NetworkRuleDryRunResult(
            method: upperMethod.isEmpty ? "GET" : upperMethod,
            host: host,
            urlString: trimmedURL,
            mitmDecrypt: mitmScope.decrypt,
            mitmMatchedRule: mitmScope.matchedRule,
            mitmMatchedRuleIndex: mitmScope.matchedRuleIndex,
            decision: decisionName,
            action: actionName,
            matchedRule: attr.matchedRule,
            matchedRuleIndex: attr.matchedRuleIndex,
            matchedRewriteRuleIDs: matchingRewrites.map(\.id),
            matchedRewriteRuleNames: matchingRewrites.map(\.name)
        )
    }

    private static func attribution(from result: pt_net_eval_result_t) -> NetworkRuleAttribution {
        let idx: Int? = result.matched_index >= 0 ? Int(result.matched_index) : nil
        let rule: String? = result.matched_rule.map { String(cString: $0) }
        switch result.action {
        case PT_NET_ACTION_ALLOW:
            return NetworkRuleAttribution(decision: .allow, matchedRuleIndex: idx, matchedRule: rule)
        case PT_NET_ACTION_BLOCK_DEFAULT:
            return NetworkRuleAttribution(decision: .block(.defaultBlock), matchedRuleIndex: idx, matchedRule: rule)
        case PT_NET_ACTION_BLOCK_MOCK200:
            return NetworkRuleAttribution(decision: .block(.forceMock200), matchedRuleIndex: idx, matchedRule: rule)
        case PT_NET_ACTION_BLOCK_FAIL:
            return NetworkRuleAttribution(decision: .block(.forceFail), matchedRuleIndex: idx, matchedRule: rule)
        default:
            return NetworkRuleAttribution(decision: .pass, matchedRuleIndex: nil, matchedRule: nil)
        }
    }
}

public enum NetworkRuleParser {
    public static let disabledPrefix = "#!OFF "

    public enum Directive: Equatable, Sendable {
        case block
        case mock200
        case fail
        case allow
        case mitm
        case noMitm
    }

    public struct RuleMeta: Equatable, Sendable {
        public let isEnabled: Bool
        public let isAllow: Bool
        public let kindKey: String
        public let body: String
        public let directive: Directive

        public init(
            isEnabled: Bool,
            isAllow: Bool,
            kindKey: String,
            body: String,
            directive: Directive = .block
        ) {
            self.isEnabled = isEnabled
            self.isAllow = isAllow
            self.kindKey = kindKey
            self.body = body
            self.directive = directive
        }
    }

    public static func isRuleEnabled(_ raw: String) -> Bool {
        raw.withCString { pt_net_rule_is_enabled($0) }
    }

    public static func activeBody(_ raw: String) -> String {
        copyCStringResult(raw) { ptr, buf, cap in
            pt_net_rule_active_body(ptr, buf, cap)
        }
    }

    public static func stripInlineComment(_ rule: String) -> String {
        copyCStringResult(rule) { ptr, buf, cap in
            pt_net_rule_strip_inline_comment(ptr, buf, cap)
        }
    }

    public static func classifyRule(_ raw: String) -> RuleMeta {
        var meta = pt_net_rule_meta_t()
        _ = raw.withCString { pt_net_rule_classify_line($0, &meta) }

        let kindKey: String
        switch meta.kind {
        case PT_NET_KIND_REGEX:
            kindKey = "settings.network.kind.regex"
        case PT_NET_KIND_SUFFIX:
            kindKey = "settings.network.kind.suffix"
        case PT_NET_KIND_KEYWORD:
            kindKey = "settings.network.kind.keyword"
        case PT_NET_KIND_URL:
            kindKey = "settings.network.kind.url"
        default:
            kindKey = "settings.network.kind.domain"
        }

        let directive: Directive
        switch meta.action {
        case PT_NET_ACTION_ALLOW:
            directive = .allow
        case PT_NET_ACTION_BLOCK_MOCK200:
            directive = .mock200
        case PT_NET_ACTION_BLOCK_FAIL:
            directive = .fail
        case PT_NET_ACTION_MITM_DECRYPT:
            directive = .mitm
        case PT_NET_ACTION_MITM_BYPASS:
            directive = .noMitm
        default:
            directive = .block
        }

        let bodyTuple = meta.body
        let body = withUnsafeBytes(of: bodyTuple) { rawBuf -> String in
            let bytes = Array(rawBuf.prefix { $0 != 0 })
            return String(bytes: bytes, encoding: .utf8) ?? ""
        }
        return RuleMeta(
            isEnabled: meta.is_enabled,
            isAllow: meta.is_allow,
            kindKey: kindKey,
            body: body,
            directive: directive
        )
    }

    public static func isImportableRuleLine(_ line: String) -> Bool {
        line.withCString { pt_net_rule_is_importable($0) }
    }

    public static func normalizedAllowRule(_ line: String) -> String {
        copyCStringResult(line, extraCapacity: 16) { ptr, buf, cap in
            pt_net_rule_normalize_allow(ptr, buf, cap)
        }
    }

    private static func copyCStringResult(
        _ input: String,
        extraCapacity: Int = 4,
        _ call: (UnsafePointer<CChar>, UnsafeMutablePointer<CChar>, Int) -> Int
    ) -> String {
        input.withCString { ptr in
            let initialCap = max(256, input.utf8.count + extraCapacity + 1)
            var buffer = [CChar](repeating: 0, count: initialCap)
            let needed = buffer.withUnsafeMutableBufferPointer { buf -> Int in
                guard let base = buf.baseAddress else { return 0 }
                return call(ptr, base, buf.count)
            }
            if needed >= initialCap {
                buffer = [CChar](repeating: 0, count: needed + 1)
                _ = buffer.withUnsafeMutableBufferPointer { buf -> Int in
                    guard let base = buf.baseAddress else { return 0 }
                    return call(ptr, base, buf.count)
                }
            }
            let validBytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
            return String(bytes: validBytes, encoding: .utf8) ?? ""
        }
    }
}
