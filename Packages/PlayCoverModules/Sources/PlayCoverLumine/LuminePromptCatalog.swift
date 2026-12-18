import CryptoKit
import Foundation
import PlayCoverCore
import PlayCoverKeymapping

public enum LuminePromptTemplateError: Error, LocalizedError, Equatable, Sendable {
    case unsupportedSchemaVersion(String)
    case sha256Mismatch(expected: String, actual: String)
    case forbiddenContent(String)
    case invalidTemplate(String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedSchemaVersion(let ver):
            return "Unsupported Lumine prompt schema version '\(ver)' (expected 1.0)."
        case .sha256Mismatch(let expected, let actual):
            return "Prompt template SHA-256 mismatch (expected \(expected), got \(actual))."
        case .forbiddenContent(let detail):
            return "Rejected prompt template with forbidden content: \(detail)."
        case .invalidTemplate(let detail):
            return "Invalid Lumine prompt template: \(detail)."
        }
    }
}

public struct LumineSchemaPromptImmutability: Codable, Sendable, Equatable {
    public let canonicalSystemPromptSha256: String
    public let encoding: String
    public let newlineNormalization: String
    public let sessionFreezePolicy: String
    public let mutationConsequence: String
    public let forbiddenDynamicInjections: [String]
}

public struct LumineSchemaPromptKeymapSlot: Codable, Sendable, Equatable {
    public let slot: String
    public let placeholder: String
    public let semanticRole: String
    public let defaultKey: String
    public let allowEmpty: Bool?
}

public struct LumineSchemaPromptInstructionFooter: Codable, Sendable, Equatable {
    public let placeholder: String
    public let tagName: String
    public let placement: String
    public let format: String
    public let exampleInstruction: String
    public let forbidInUserMessage: Bool
}

public struct LumineSchemaPromptTemplate: Codable, Sendable, Equatable {
    public let schemaVersion: String
    public let id: String
    public let name: String
    public let genre: String
    public let description: String?
    public let license: String
    public let canonicalSystemPrompt: String
    public let immutability: LumineSchemaPromptImmutability
    public let keymapSlots: [LumineSchemaPromptKeymapSlot]
    public let instructionFooter: LumineSchemaPromptInstructionFooter
}

public struct LumineGamePromptTemplate: Identifiable, Codable, Sendable, Equatable {
    public let id: String
    public let displayName: String
    public let bundleIDPrefixes: [String]
    public let canonicalBody: String

    public init(
        id: String,
        displayName: String,
        bundleIDPrefixes: [String],
        canonicalBody: String
    ) {
        self.id = id
        self.displayName = displayName
        self.bundleIDPrefixes = bundleIDPrefixes
        self.canonicalBody = canonicalBody
    }
}

public enum LuminePromptCatalog {
    public static let builtInTemplates: [LumineGamePromptTemplate] = [
        LumineGamePromptTemplate(
            id: "genshin-impact",
            displayName: "原神 / Genshin Impact",
            bundleIDPrefixes: ["com.miHoYo.Yuanshen", "com.miHoYo.GenshinImpact"],
            canonicalBody: """
            You are an autonomous visual agent controlling Genshin Impact at 5 Hz with 30 Hz slices.

            Core control conventions:
            - Move forward/back/strafe: W / S / A / D | Sprint: Shift | Jump: Space
            - Normal attack: LB | Elemental Skill: E | Elemental Burst: Q | Aimed Shot: R
            - Interact / pick up / talk: F
            - Party swap slots: 1, 2, 3, 4 (hold Alt+1..4 for instant burst switch)
            - Hold Alt alone to switch into cursor mode for menus, map, or dialogue options.

            Observation & action rules:
            - Each user turn provides exactly one video frame with zero accompanying text.
            - Infer whether the camera is locked or a pointer cursor is active purely from screen visuals.
            - Output one action block containing mouse deltas (dx dy wheel) and six 33.3 ms slices.
            """
        ),
        LumineGamePromptTemplate(
            id: "honkai-star-rail",
            displayName: "崩坏：星穹铁道 / Honkai: Star Rail",
            bundleIDPrefixes: ["com.miHoYo.hkrpg", "com.HoYoverse.hkrpg"],
            canonicalBody: """
            You are an autonomous visual agent controlling Honkai: Star Rail at 5 Hz with 30 Hz slices.

            Core control conventions:
            - Overworld movement: W / A / S / D | Sprint: Shift
            - Basic Attack / Confirm: LB or Q | Skill / Technique: E | Interact: F | Ultimate: 1..4
            - Map / Menu navigation: M / Esc | Hold Alt to expose pointer cursor for UI selection.

            Observation & action rules:
            - Each user turn provides exactly one video frame with zero accompanying text.
            - Infer pointer vs locked-camera mode strictly from screen pixels.
            - Output one action block containing mouse movement (dx dy wheel) and six 33.3 ms slices.
            """
        ),
        LumineGamePromptTemplate(
            id: "wuthering-waves",
            displayName: "鸣潮 / Wuthering Waves",
            bundleIDPrefixes: ["com.kurogame.mingchao", "com.kurogame.wutheringwaves.global"],
            canonicalBody: """
            You are an autonomous visual agent controlling Wuthering Waves at 5 Hz with 30 Hz slices.

            Core control conventions:
            - Move forward/back/strafe: W / S / A / D | Sprint or Perfect Dodge: Shift / RB
            - Jump / Wall-run: Space | Normal or Heavy Attack: LB | Lock-on Target: MMB
            - Resonance Skill: E | Echo Skill: Q | Resonance Liberation (Ultimate): R
            - Utility / Grapple: T | Utility Wheel: Tab | Aim Mode: G
            - Interact / Absorb Echo / Collect: F | Map: M | Resonator swap slots: 1, 2, 3
            - Hold Alt alone to switch into cursor mode for menus, map, or UI confirmation.

            Observation & action rules:
            - Each user turn provides exactly one video frame with zero accompanying text.
            - Infer camera-lock vs pointer mode and Concerto/Forte gauges strictly from screen pixels.
            - Output one action block containing mouse movement (dx dy wheel) and six 33.3 ms slices.
            """
        ),
        LumineGamePromptTemplate(
            id: "arknights-endfield",
            displayName: "明日方舟：终末地 / Arknights: Endfield",
            bundleIDPrefixes: ["com.hypergryph.endfield", "com.gryphline.endfield"],
            canonicalBody: """
            You are an autonomous visual agent controlling Arknights: Endfield at 5 Hz with 30 Hz slices.

            Core control conventions (Exploration, 4-Operator Combat & AIC):
            - Movement & Exploration: W / A / S / D | Jump: Space
            - Dodge / Perfect Dodge (evade red attack flashes to restore Skill Points): Shift or RB
            - Basic Attack & Final Strike (builds enemy Stagger & recovers SP): LB
            - Squad Battle Skills (1 shared SP bar, no cooldown): 1, 2, 3, 4
            - Combo Skill (0-cost QTE synergy icon on stagger or elemental infliction): E
            - Ultimate Skill (when operator portrait ring is charged): Long Press 1, 2, 3, or 4
            - Cycle active operator: ` | Lock-on Target: MMB | Switch Target: Mouse Wheel
            - Interact / Gather / Dialogue: F | Map: M | Mission Journal: J | Track Objective: V
            - Operator Screen: C | Inventory: B | Pause / Settings: Esc
            - AIC Factory Mode: Toggle building menu Tab | Top View Caps Lock | Facilities Z | Stash X
            - Hold Alt alone to switch into cursor mode for menus, squad UI, or factory placement.

            Observation & action rules:
            - Each user turn provides exactly one video frame with zero accompanying text.
            - Read shared 3-bar SP, Combo Skill QTE prompts, charged Ultimates, and cursor state from pixels.
            - Output one action block containing mouse movement (dx dy wheel) and six 33.3 ms slices.
            """
        ),
        LumineGamePromptTemplate(
            id: "generic-action-rpg",
            displayName: "Generic 3D Action-RPG",
            bundleIDPrefixes: [],
            canonicalBody: """
            You are an autonomous visual agent observing a real-time 3D action-RPG at 5 Hz with 30 Hz slices.

            Default control bindings:
            - Move forward/backward/left/right: W / S / A / D
            - Sprint / dodge: Shift | Jump: Space
            - Primary attack / confirm: LB | Secondary skill / aim: RB / E / Q
            - Interact: F | Open menu / map: M | Hold Alt for cursor mode.

            Observation & action rules:
            - Each user turn provides exactly one video frame with zero accompanying text.
            - Infer camera-lock vs active cursor strictly from visual cues on screen.
            - Output one action block containing mouse delta (dx dy wheel) and six 33.3 ms slices.
            """
        )
    ]

    private static let fallbackTemplate = LumineGamePromptTemplate(
        id: "generic-action-rpg",
        displayName: "Generic 3D Action-RPG",
        bundleIDPrefixes: [],
        canonicalBody: "You are an autonomous visual agent observing a game at 5 Hz with 30 Hz slices."
    )

    public static func template(
        withID id: String,
        customTemplates: [LumineGamePromptTemplate] = []
    ) -> LumineGamePromptTemplate {
        let all = builtInTemplates + customTemplates
        return all.first(where: { $0.id == id })
            ?? builtInTemplates.first(where: { $0.id == "generic-action-rpg" })
            ?? fallbackTemplate
    }

    public static func recommendedTemplate(
        forBundleID bundleID: String,
        customTemplates: [LumineGamePromptTemplate] = []
    ) -> LumineGamePromptTemplate {
        let lower = bundleID.lowercased()
        let all = builtInTemplates + customTemplates
        if let matched = all.first(where: { tmpl in
            tmpl.bundleIDPrefixes.contains { lower.hasPrefix($0.lowercased()) }
        }) {
            return matched
        }
        return builtInTemplates.first(where: { $0.id == "generic-action-rpg" })
            ?? fallbackTemplate
    }

    public static let maxTemplateFileBytes = 256 * 1024
    public static let maxPromptFragmentLength = 4096

    private static let controlTagRegex: NSRegularExpression? = {
        try? NSRegularExpression(
            pattern: #"(?i)<\s*/?\s*(?:instruction|think)\b[^>]*>|<\|[^|>\n]*\|>"#,
            options: []
        )
    }()

    private static func sanitizePromptFragment(_ raw: String, maxLength: Int = maxPromptFragmentLength) -> String {
        var normalized = raw.replacingOccurrences(of: "\r\n", with: "\n")
        if let regex = controlTagRegex {
            let nsRange = NSRange(normalized.startIndex..<normalized.endIndex, in: normalized)
            normalized = regex.stringByReplacingMatches(in: normalized, range: nsRange, withTemplate: "")
        }
        let trimmed = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count <= maxLength {
            return trimmed
        }
        return String(trimmed.prefix(maxLength)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func loadSchemaTemplate(at url: URL) throws -> LumineGamePromptTemplate {
        let data = try POSIXFileIO.readRegularFileNoFollow(at: url, maxBytes: maxTemplateFileBytes)
        return try loadSchemaTemplate(from: data)
    }

    public static func loadSchemaTemplate(from data: Data) throws -> LumineGamePromptTemplate {
        guard data.count <= maxTemplateFileBytes else {
            throw LuminePromptTemplateError.invalidTemplate("Prompt template exceeds 256 KB maximum size")
        }
        let decoded: LumineSchemaPromptTemplate
        do {
            decoded = try JSONDecoder().decode(LumineSchemaPromptTemplate.self, from: data)
        } catch {
            throw LuminePromptTemplateError.invalidTemplate(error.localizedDescription)
        }
        guard decoded.schemaVersion == "1.0" else {
            throw LuminePromptTemplateError.unsupportedSchemaVersion(decoded.schemaVersion)
        }
        guard !decoded.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !decoded.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw LuminePromptTemplateError.invalidTemplate("Template id and name must not be empty")
        }
        guard decoded.instructionFooter.forbidInUserMessage else {
            throw LuminePromptTemplateError.forbiddenContent("instructionFooter.forbidInUserMessage must be true")
        }

        let normalizedRaw = decoded.canonicalSystemPrompt.replacingOccurrences(of: "\r\n", with: "\n")
        let actualSHA = LumineSystemPromptSession.sha256Hex(normalizedRaw)
        let expectedSHA = decoded.immutability.canonicalSystemPromptSha256.lowercased()
        guard actualSHA == expectedSHA else {
            throw LuminePromptTemplateError.sha256Mismatch(expected: expectedSHA, actual: actualSHA)
        }
        var body = normalizedRaw
        for slot in decoded.keymapSlots {
            body = body.replacingOccurrences(of: slot.placeholder, with: slot.defaultKey)
        }
        body = body.replacingOccurrences(of: decoded.instructionFooter.placeholder, with: "")
        body = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else {
            throw LuminePromptTemplateError.invalidTemplate("Resolved canonical body is empty")
        }
        let lowerBody = body.lowercased()
        if lowerBody.contains("<think>") || lowerBody.contains("</think>") {
            throw LuminePromptTemplateError.forbiddenContent("Native <think> tag is prohibited in SASH templates")
        }
        for token in decoded.immutability.forbiddenDynamicInjections {
            let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !cleanToken.isEmpty, lowerBody.contains(cleanToken) {
                throw LuminePromptTemplateError.forbiddenContent(
                    "Forbidden token '\(token)' present in resolved prompt template"
                )
            }
        }

        return LumineGamePromptTemplate(
            id: decoded.id,
            displayName: decoded.name,
            bundleIDPrefixes: [],
            canonicalBody: body
        )
    }

    public static func extractKeymapSemantics(from keymap: Keymap) -> [String] {
        var lines: [String] = []
        for button in keymap.buttonModels {
            if let raw = button.semanticDescription {
                let desc = sanitizePromptFragment(raw)
                if !desc.isEmpty {
                    let key = sanitizePromptFragment(button.keyName, maxLength: 64)
                    lines.append("- \(key): \(desc)")
                }
            }
        }
        for button in keymap.draggableButtonModels {
            if let raw = button.semanticDescription {
                let desc = sanitizePromptFragment(raw)
                if !desc.isEmpty {
                    let key = sanitizePromptFragment(button.keyName, maxLength: 64)
                    lines.append("- \(key) (draggable): \(desc)")
                }
            }
        }
        for joystick in keymap.joystickModel {
            if let raw = joystick.semanticDescription {
                let desc = sanitizePromptFragment(raw)
                if !desc.isEmpty {
                    let key = sanitizePromptFragment(joystick.keyName, maxLength: 64)
                    lines.append("- \(key) (joystick): \(desc)")
                }
            }
        }
        for mouse in keymap.mouseAreaModel {
            if let raw = mouse.semanticDescription {
                let desc = sanitizePromptFragment(raw)
                if !desc.isEmpty {
                    let key = sanitizePromptFragment(mouse.keyName, maxLength: 64)
                    lines.append("- \(key) (camera/mouse): \(desc)")
                }
            }
        }
        return lines
    }

    public static func renderSystemPrompt(
        template: LumineGamePromptTemplate,
        keymap: Keymap? = nil,
        instruction: String
    ) -> String {
        var sections: [String] = [template.canonicalBody.trimmingCharacters(in: .whitespacesAndNewlines)]
        if let keymap {
            let semanticLines = extractKeymapSemantics(from: keymap)
            if !semanticLines.isEmpty {
                sections.append("Annotated keymap actions:\n" + semanticLines.joined(separator: "\n"))
            }
        }
        let cleanInstruction = sanitizePromptFragment(instruction)
        let effectiveInstruction = cleanInstruction.isEmpty
            ? "Explore safely and interact with visible objectives."
            : cleanInstruction
        sections.append("<instruction>\(effectiveInstruction)</instruction>")
        return sections.joined(separator: "\n\n").replacingOccurrences(of: "\r\n", with: "\n")
    }
}

public final class LumineSystemPromptSession: @unchecked Sendable {
    private let lock = NSLock()
    public private(set) var activePrompt: String?
    public private(set) var activeSHA256: String?

    public init() {}

    @discardableResult
    public func startOrVerifySession(renderedPrompt: String) -> Bool {
        let normalized = renderedPrompt.replacingOccurrences(of: "\r\n", with: "\n")
        let digest = Self.sha256Hex(normalized)
        return lock.withLock {
            if let existing = activeSHA256 {
                return existing == digest
            }
            activePrompt = normalized
            activeSHA256 = digest
            return true
        }
    }

    public func requiresReset(for candidatePrompt: String) -> Bool {
        let normalized = candidatePrompt.replacingOccurrences(of: "\r\n", with: "\n")
        let digest = Self.sha256Hex(normalized)
        return lock.withLock {
            guard let existing = activeSHA256 else { return false }
            return existing != digest
        }
    }

    public func reset() {
        lock.withLock {
            activePrompt = nil
            activeSHA256 = nil
        }
    }

    public static func sha256Hex(_ text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
