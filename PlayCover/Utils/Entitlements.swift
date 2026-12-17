//
//  Entitlements.swift
//  PlayCover
//

import Darwin
import Foundation
import Security
import Synchronization
import Yams

nonisolated class Entitlements {
    static var critical: [String] {
        EntitlementsComposer.criticalDenyPaths
    }

    private struct RulesCacheKey: Equatable, Sendable {
        let path: String
        let stamp: FileStatStamp
    }

    private struct CompositeRulesCacheKey: Equatable, Sendable {
        let bundled: RulesCacheKey?
        let custom: RulesCacheKey?
    }

    private struct CachedDefaultRules: Sendable {
        var key: CompositeRulesCacheKey?
        var rules: PlayRules?
    }

    private struct CachedBundleRulesEntry: Sendable {
        let key: RulesCacheKey?
        let rules: PlayRules?
    }

    private static let cachedDefaultRulesState = Mutex(CachedDefaultRules())
    private static let cachedBundleRulesState = Mutex<[String: CachedBundleRulesEntry]>([:])

    private static func fileCacheKey(at url: URL) -> RulesCacheKey? {
        guard let stamp = FileStatStamp(url: url) else { return nil }
        return RulesCacheKey(path: url.path, stamp: stamp)
    }

    static var playCoverEntitlementsDir: URL {
        let entFolder = PlayTools.playCoverContainer.appendingPathComponent("Entitlements")
        if !FileManager.default.fileExists(atPath: entFolder.path) {
            do {
                try FileManager.default.createDirectory(at: entFolder,
                                                        withIntermediateDirectories: true,
                                                        attributes: [:])
            } catch {
                PlayCoverDiagnostics.reportError(error)
            }
        }
        return entFolder
    }

    static func signingInfo(for url: URL) -> (isSigned: Bool, infoPlistSealed: Bool)? {
        EntitlementsComposer.signingInfo(for: url)
    }

    static func dumpEntitlements(exec: URL) throws -> [String: Any] {
        if let entitlements = SecCodeHelper.entitlementsDictionary(for: exec) {
            return entitlements
        }
        let result = try [String: Any].read(try copyEntitlements(exec: exec))
        return result ?? [:]
    }

    static func areEntitlementsValid(
        app: PlayApp,
        allowBuiltInAutomationBridge: Bool = false
    ) throws -> Bool {
        guard let old = try dumpEntitlements(exec: app.executable) as? [String: AnyHashable] else { return false }
        guard let new = try composeEntitlements(
            app,
            allowBuiltInAutomationBridge: allowBuiltInAutomationBridge
        ) as? [String: AnyHashable] else { return false }
        return (new as NSDictionary).isEqual(to: old)
    }

    private static func declaredApplicationGroups(from entitlementsURL: URL) -> [String] {
        guard FileManager.default.fileExists(atPath: entitlementsURL.path),
              let dict = try? [String: Any].read(entitlementsURL) else {
            return []
        }
        return EntitlementsComposer.declaredApplicationGroups(from: dict)
    }

    static func composeEntitlements(
        _ app: PlayApp,
        targetBundleURL: URL? = nil,
        allowBuiltInAutomationBridge: Bool = false
    ) throws -> [String: Any] {
        let bundleID = app.info.bundleIdentifier
        var rules = try getDefaultRules()
        if let bundleRules = try getBundleRules(bundleID) {
            rules.allow = EntitlementsComposer.mergeRuleLists(rules.allow, bundleRules.allow)
            rules.bypass = EntitlementsComposer.mergeRuleLists(rules.bypass, bundleRules.bypass)
            if !(bundleRules.blocklist?.isEmpty ?? true) {
                rules.blocklist = bundleRules.blocklist
            }
            if !(bundleRules.greenlist?.isEmpty ?? true) {
                rules.greenlist = bundleRules.greenlist
            }
        }

        let declaredGroups = declaredApplicationGroups(from: app.entitlements)

        return EntitlementsComposer.compose(
            bundleID: bundleID,
            bundleURL: app.url,
            targetBundleURL: targetBundleURL,
            settings: app.settings.settings,
            rules: rules,
            declaredGroups: declaredGroups,
            allowBuiltInAutomationBridge: allowBuiltInAutomationBridge
        )
    }

    private static func copyEntitlements(exec: URL) throws -> String {
        var entitlements = try excludeEntitlements(exec: exec)
        if !entitlements.contains("DOCTYPE plist PUBLIC") {
            entitlements = Entitlements.entitlements_template
        }
        return entitlements
    }

    private static func excludeEntitlements(exec: URL) throws -> String {
        let from = try PlayTools.fetchEntitlements(exec)
        if let range: Range<String.Index> = from.range(of: "<?xml") {
            return String(from[range.lowerBound...])
        } else {
            return Entitlements.entitlements_template
        }
    }

    private static func decodeRulesFile(at url: URL) throws -> PlayRules {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        return try YAMLDecoder().decode(PlayRules.self, from: data)
    }

    public static func getDefaultRules() throws -> PlayRules {
        let bundledURL = Bundle.main.path(forResource: "default", ofType: "yaml")
            .map { URL(fileURLWithPath: $0) }
        let customURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config")
            .appendingPathComponent("PlayCover")
            .appendingPathComponent("default")
            .appendingPathExtension("yaml")
        let customExists = FileManager.default.fileExists(atPath: customURL.path)

        if bundledURL == nil && !customExists {
            throw PlayCoverError.entitlementsError("Default config not found: default.yaml")
        }

        let compositeKey = CompositeRulesCacheKey(
            bundled: bundledURL.flatMap { fileCacheKey(at: $0) },
            custom: customExists ? fileCacheKey(at: customURL) : nil
        )
        let cached = cachedDefaultRulesState.withLock { state -> PlayRules? in
            (state.key == compositeKey) ? state.rules : nil
        }
        if let cached {
            return cached
        }

        func loadDefaultRules(at url: URL) throws -> PlayRules {
            do {
                return try decodeRulesFile(at: url)
            } catch {
                print("failed to get default rules at \(url): \(error)")
                throw PlayCoverError.entitlementsError("failed to get default rules at \(url): \(error)")
            }
        }

        var merged: PlayRules
        if let bundledURL {
            merged = try loadDefaultRules(at: bundledURL)
            if customExists {
                let custom = try loadDefaultRules(at: customURL)
                merged.allow = EntitlementsComposer.mergeRuleLists(merged.allow, custom.allow)
                merged.bypass = EntitlementsComposer.mergeRuleLists(merged.bypass, custom.bypass)
                merged.greenlist = EntitlementsComposer.mergeRuleLists(merged.greenlist, custom.greenlist)
                merged.blocklist = EntitlementsComposer.mergeRuleLists(merged.blocklist, custom.blocklist)
            }
        } else {
            merged = try loadDefaultRules(at: customURL)
        }

        cachedDefaultRulesState.withLock { state in
            state.key = compositeKey
            state.rules = merged
        }
        return merged
    }

    public static func getBundleRules(_ bundleID: String) throws -> PlayRules? {
        guard Shell.isValidBundleIdentifier(bundleID) else {
            return nil
        }
        let path: URL?
        let yamlURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config")
            .appendingPathComponent("PlayCover")
            .appendingPathComponent(bundleID)
            .appendingPathExtension("yaml")
        if FileManager.default.fileExists(atPath: yamlURL.path) {
            path = yamlURL
        } else if let bpath = Bundle.main.path(forResource: bundleID, ofType: "yaml") {
            path = URL(fileURLWithPath: bpath)
        } else {
            path = nil
        }

        let currentKey = path.flatMap { fileCacheKey(at: $0) }
        if let cached = cachedBundleRulesState.withLock({ $0[bundleID] }), cached.key == currentKey {
            return cached.rules
        }
        guard let path else {
            cachedBundleRulesState.withLock {
                $0[bundleID] = CachedBundleRulesEntry(key: nil, rules: nil)
            }
            return nil
        }

        do {
            let decoded = try decodeRulesFile(at: path)
            cachedBundleRulesState.withLock {
                $0[bundleID] = CachedBundleRulesEntry(key: currentKey, rules: decoded)
            }
            return decoded
        } catch {
            print("failed to get bundle rules at \(path): \(error)")
            throw error
        }
    }

    static let entitlements_template = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
        </dict>
        </plist>
        """
}

nonisolated public func == <K, L: Hashable, R: Hashable>(lhs: [K: L], rhs: [K: R]) -> Bool {
    (lhs as NSDictionary).isEqual(to: rhs)
}

nonisolated extension Dictionary {
    func store(_ toUrl: URL) throws {
        let data = try PropertyListSerialization.data(fromPropertyList: self, format: .xml, options: 0)
        try data.write(to: toUrl, options: .atomic)
    }

    private static func readPlistDictionary(from data: Data?) throws -> Dictionary? {
        guard let data else { return nil }
        var format = PropertyListSerialization.PropertyListFormat.xml
        return try PropertyListSerialization.propertyList(
            from: data,
            options: .mutableContainersAndLeaves,
            format: &format
        ) as? Dictionary
    }

    static func read(_ from: URL) throws -> Dictionary? {
        try readPlistDictionary(from: FileManager.default.contents(atPath: from.path))
    }

    static func read(_ from: String) throws -> Dictionary? {
        try readPlistDictionary(from: from.data(using: .utf8))
    }
}
