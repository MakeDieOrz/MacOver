//
//  StudioConfigControllers.swift
//  PlayCover
//
//  Pure, unit-testable configuration logic for the 1.1 App Stage. These mirror the
//  behaviour of the 1.0.x configuration panes without depending on any Classic view.
//

import Foundation
import PlayCoverCore

/// Long-running work that temporarily locks parts of the App Stage.
enum StudioBlockingTask: Equatable, Sendable {
    case none
    case playTools
    case introspection
    case iosFrameworks
    case applicationCategoryType
}

enum StudioDisplayController {
    struct Option: Hashable {
        let tag: Int
        let titleKey: String
    }

    static let resolutionOptions: [Option] = [
        Option(tag: 0, titleKey: "settings.picker.adaptiveRes.0"),
        Option(tag: 1, titleKey: "settings.picker.adaptiveRes.1"),
        Option(tag: 2, titleKey: "1080p"),
        Option(tag: 3, titleKey: "1440p"),
        Option(tag: 4, titleKey: "4K"),
        Option(tag: 5, titleKey: "settings.picker.adaptiveRes.5"),
        Option(tag: 6, titleKey: "settings.picker.adaptiveRes.6")
    ]

    /// New window size for the current resolution preset, or nil when nothing changes.
    static func dimensionUpdate(
        for data: AppSettingsData,
        customWidth: Int,
        customHeight: Int
    ) -> (width: Int, height: Int)? {
        guard !data.strictEmulationMode else { return nil }
        let dims = AppSettingsData.computedDimensions(
            resolution: data.resolution,
            aspectRatio: data.aspectRatio,
            customWidth: customWidth,
            customHeight: customHeight
        )
        guard data.windowWidth != dims.width || data.windowHeight != dims.height else { return nil }
        return (dims.width, dims.height)
    }

    /// Width/height ratio stored for each resizable aspect preset (0 = free form).
    static func resizableRatio(type: Int, customWidth: Int, customHeight: Int) -> (width: Int, height: Int) {
        switch type {
        case 0: return (0, 0)
        case 1: return (max(1, customWidth), max(1, customHeight))
        case 2: return (4, 3)
        case 3: return (16, 9)
        case 4: return (16, 10)
        default: return (16, 9)
        }
    }

    /// Scaler clamped to 0.25…8 and rounded to two decimals; nil for non-finite input.
    static func clampedScaler(_ value: Double) -> Double? {
        guard value.isFinite else { return nil }
        return (min(8.0, max(0.25, value)) * 100.0).rounded() / 100.0
    }

    /// Aspect ratio used by the inline window preview.
    static func previewAspectRatio(for data: AppSettingsData) -> Double {
        if data.effectiveResolution == 6 {
            switch data.resizableAspectRatioType {
            case 2: return 4.0 / 3.0
            case 3: return 16.0 / 9.0
            case 4: return 16.0 / 10.0
            case 1 where data.resizableAspectRatioWidth > 0 && data.resizableAspectRatioHeight > 0:
                return Double(data.resizableAspectRatioWidth) / Double(data.resizableAspectRatioHeight)
            default:
                return 16.0 / 10.0
            }
        }
        return Double(max(data.effectiveWindowWidth, 1)) / Double(max(data.effectiveWindowHeight, 1))
    }

    static func frameRateKey(_ mode: FrameRateTarget) -> String {
        switch mode {
        case .adaptive: return "display.frameRate.adaptive"
        case .fixed120: return "display.frameRate.fixed120"
        case .fixed60: return "display.frameRate.fixed60"
        case .fixed30: return "display.frameRate.fixed30"
        }
    }
}

enum StudioKeymapNameValidation: Equatable {
    case malformed
    case duplicate
    case empty
    case valid
}

enum StudioKeymapController {
    /// Same rules as the 1.0.x keymap editor: valid keymap filename, non-empty and unique.
    static func validate(_ candidate: String, exists: (String) -> Bool) -> StudioKeymapNameValidation {
        if candidate.isEmpty { return .empty }
        if !Keymapping.isValidKeymapName(candidate) { return .malformed }
        if exists(candidate) { return .duplicate }
        return .valid
    }

    static func displayName(for url: URL) -> String {
        url.deletingPathExtension().lastPathComponent
    }
}

enum StudioRuleListController {
    struct Stats: Equatable {
        var block = 0
        var allow = 0
        var disabled = 0
        var mitm = 0
        var noMitm = 0
    }

    static func stats(_ rules: [String]) -> Stats {
        var stats = Stats()
        for rule in rules {
            let meta = NetworkRuleParser.classifyRule(rule)
            if !meta.isEnabled {
                stats.disabled += 1
            } else {
                switch meta.directive {
                case .allow: stats.allow += 1
                case .mitm: stats.mitm += 1
                case .noMitm: stats.noMitm += 1
                case .block, .mock200, .fail: stats.block += 1
                }
            }
        }
        return stats
    }

    static func isInvalidInput(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let lines = trimmed.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return lines.isEmpty || !lines.allSatisfy { NetworkRuleParser.isImportableRuleLine($0) }
    }

    /// Appends importable lines, skipping rules whose active body already exists.
    static func adding(_ rawText: String, forceAllow: Bool = false, to rules: [String]) -> [String] {
        let lines = rawText.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { NetworkRuleParser.isImportableRuleLine($0) }
        var updated = rules
        var existingActive = Set(rules.map { NetworkRuleParser.activeBody($0) })
        for rawLine in lines {
            let line = forceAllow ? NetworkRuleParser.normalizedAllowRule(rawLine) : rawLine
            let active = NetworkRuleParser.activeBody(line)
            if !active.isEmpty && !existingActive.contains(active) {
                updated.append(line)
                existingActive.insert(active)
            }
        }
        return updated
    }

    static func addingWithDirective(
        _ rawText: String,
        directive: NetworkRuleParser.Directive,
        to rules: [String]
    ) -> [String] {
        if directive == .allow {
            return adding(rawText, forceAllow: true, to: rules)
        }
        let suffix: String
        switch directive {
        case .mitm: suffix = "MITM"
        case .noMitm: suffix = "NO-MITM"
        case .mock200: suffix = "MOCK-200"
        case .fail: suffix = "FAIL"
        case .block: suffix = "BLOCK"
        case .allow: suffix = "ALLOW"
        }
        let lines = rawText.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { NetworkRuleParser.isImportableRuleLine($0) }
        let formatted = lines.map { line -> String in
            let meta = NetworkRuleParser.classifyRule(line)
            if meta.directive == directive {
                return line
            }
            if directive == .mitm || directive == .noMitm {
                let hostCandidate = meta.body
                    .trimmingCharacters(in: CharacterSet(charactersIn: "|^"))
                if !hostCandidate.isEmpty, !hostCandidate.contains(","), !hostCandidate.contains("/") {
                    return "DOMAIN-SUFFIX,\(hostCandidate),\(suffix)"
                }
            }
            return line
        }
        return adding(formatted.joined(separator: "\n"), to: rules)
    }

    static func settingEnabled(_ enabled: Bool, at index: Int, in rules: [String]) -> [String] {
        guard rules.indices.contains(index) else { return rules }
        let body = NetworkRuleParser.activeBody(rules[index])
        guard !body.isEmpty else { return rules }
        var updated = rules
        updated[index] = enabled ? body : NetworkRuleParser.disabledPrefix + body
        return updated
    }

    static func replacing(at index: Int, with text: String, in rules: [String]) -> [String]? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard rules.indices.contains(index), !trimmed.isEmpty, NetworkRuleParser.isImportableRuleLine(trimmed) else {
            return nil
        }
        var updated = rules
        updated[index] = trimmed
        return updated
    }

    static func moving(from index: Int, by offset: Int, in rules: [String]) -> [String] {
        let target = index + offset
        guard rules.indices.contains(index), rules.indices.contains(target) else { return rules }
        var updated = rules
        updated.swapAt(index, target)
        return updated
    }

    static func filtered(_ rules: [String], query: String) -> [(offset: Int, element: String)] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let enumerated = Array(rules.enumerated()).map { (offset: $0.offset, element: $0.element) }
        guard !trimmed.isEmpty else { return enumerated }
        return enumerated.filter { $0.element.localizedCaseInsensitiveContains(trimmed) }
    }

    static func exportContent(bundleID: String, rules: [String]) -> String {
        "# MacOver Network Rules for \(bundleID)\n" + rules.joined(separator: "\n") + "\n"
    }

    static func badgeKey(for meta: NetworkRuleParser.RuleMeta) -> String {
        if !meta.isEnabled { return "settings.network.badge.disabled" }
        switch meta.directive {
        case .allow: return "settings.network.badge.allow"
        case .mitm: return "settings.network.badge.mitm"
        case .noMitm: return "settings.network.badge.noMitm"
        case .block, .mock200, .fail: return "settings.network.badge.block"
        }
    }

    static func badgeTone(for meta: NetworkRuleParser.RuleMeta) -> MCTone {
        guard meta.isEnabled else { return .neutral }
        switch meta.directive {
        case .allow: return .positive
        case .mitm: return .info
        case .noMitm: return .accent
        case .block, .mock200, .fail: return .critical
        }
    }
}

nonisolated enum StudioMaintenanceController {
    /// PlayChain files belonging to `bundleID` that "Clear PlayChain" must also remove.
    static func residualPlayChainFiles(for bundleID: String, in names: [String]) -> [String] {
        guard !bundleID.isEmpty else { return [] }
        let exact: Set<String> = [
            bundleID, "\(bundleID).key", "\(bundleID).keyCover", "\(bundleID).db",
            "\(bundleID).db-wal", "\(bundleID).db-shm", "\(bundleID).db-journal"
        ]
        return names.filter { exact.contains($0) || isVersionedBackup($0, bundleID: bundleID) }
    }

    static func removeResidualPlayChainArtifacts(
        for bundleID: String,
        in directory: URL = KeyCover.playChainPath
    ) {
        let fileManager = FileManager.default
        guard let names = try? fileManager.contentsOfDirectory(atPath: directory.path) else { return }
        for name in residualPlayChainFiles(for: bundleID, in: names) {
            fileManager.delete(at: directory.appendingPathComponent(name))
        }
    }

    private static func isVersionedBackup(_ fileName: String, bundleID: String) -> Bool {
        guard fileName.hasSuffix(".bak") else { return false }
        let stem = fileName.dropLast(".bak".count)
        for prefix in ["\(bundleID).db.v", "\(bundleID).v"] where stem.hasPrefix(prefix) {
            let version = stem.dropFirst(prefix.count)
            if !version.isEmpty && version.allSatisfy({ $0.isASCII && $0.isNumber }) {
                return true
            }
        }
        return false
    }
}
