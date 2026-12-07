import CryptoKit
import Foundation
import PlayCoverKeymapping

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

    public static func template(withID id: String) -> LumineGamePromptTemplate {
        builtInTemplates.first(where: { $0.id == id }) ?? builtInTemplates[2]
    }

    public static func recommendedTemplate(forBundleID bundleID: String) -> LumineGamePromptTemplate {
        let lower = bundleID.lowercased()
        if let matched = builtInTemplates.first(where: { tmpl in
            tmpl.bundleIDPrefixes.contains { lower.hasPrefix($0.lowercased()) }
        }) {
            return matched
        }
        return builtInTemplates[2]
    }

    public static func extractKeymapSemantics(from keymap: Keymap) -> [String] {
        var lines: [String] = []
        for button in keymap.buttonModels {
            if let desc = button.semanticDescription?.trimmingCharacters(in: .whitespacesAndNewlines),
               !desc.isEmpty {
                lines.append("- \(button.keyName): \(desc)")
            }
        }
        for button in keymap.draggableButtonModels {
            if let desc = button.semanticDescription?.trimmingCharacters(in: .whitespacesAndNewlines),
               !desc.isEmpty {
                lines.append("- \(button.keyName) (draggable): \(desc)")
            }
        }
        for joystick in keymap.joystickModel {
            if let desc = joystick.semanticDescription?.trimmingCharacters(in: .whitespacesAndNewlines),
               !desc.isEmpty {
                lines.append("- \(joystick.keyName) (joystick): \(desc)")
            }
        }
        for mouse in keymap.mouseAreaModel {
            if let desc = mouse.semanticDescription?.trimmingCharacters(in: .whitespacesAndNewlines),
               !desc.isEmpty {
                lines.append("- \(mouse.keyName) (camera/mouse): \(desc)")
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
        let cleanInstruction = instruction
            .replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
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
