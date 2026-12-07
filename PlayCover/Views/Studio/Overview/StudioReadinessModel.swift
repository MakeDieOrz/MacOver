//
//  StudioReadinessModel.swift
//  PlayCover
//
//  Pure, testable system-readiness scoring for the Command Center.
//

import Foundation

/// Dual-engine runtime posture reduced to what readiness cares about.
enum MCRuntimePosture: Equatable {
    case checking
    case catalystAndVPhoneReady
    case catalystOnly
    case vphoneNeedsSetup
}

/// Inputs captured from live dependencies; kept as plain values so scoring is unit-testable.
struct StudioReadinessInput: Equatable {
    var installedApps = 0
    var appsMissingPlayTools = 0
    var appsOverPixelBudget = 0
    var playToolsInstalled: Bool?
    var appInApplicationsFolder = true
    var runtimePosture: MCRuntimePosture = .checking
    var enabledSources = 0
    var invalidSources = 0
    var activityInProgress = false
}

struct StudioReadinessModel: Equatable {
    let checks: [MCStatusCheck]
    let score: Double
    let tone: MCTone
    let attentionCount: Int

    init(input: StudioReadinessInput, locale: Locale = .current) {
        let checks = Self.makeChecks(input, locale: locale)
        self.checks = checks
        let total = checks.reduce(0) { $0 + $1.tone.healthWeight }
        score = checks.isEmpty ? 1 : total / Double(checks.count)
        tone = MCTone.worst(of: checks.map(\.tone))
        attentionCount = checks.filter { $0.tone == .caution || $0.tone == .critical }.count
    }

    var headlineKey: String {
        switch tone {
        case .critical: return "studio.readiness.headline.critical"
        case .caution: return "studio.readiness.headline.attention"
        default: return "studio.readiness.headline.ready"
        }
    }

    private static func localized(_ key: String, locale: Locale) -> String {
        MCLocalizer.localized(key, locale: locale)
    }

    private static func makeChecks(_ input: StudioReadinessInput, locale: Locale) -> [MCStatusCheck] {
        [
            runtimeCheck(input, locale: locale),
            locationCheck(input, locale: locale),
            runtimePostureCheck(input, locale: locale),
            compatibilityCheck(input, locale: locale),
            sourcesCheck(input, locale: locale),
            activityCheck(input, locale: locale)
        ]
    }

    private static func runtimeCheck(_ input: StudioReadinessInput, locale: Locale) -> MCStatusCheck {
        let tone: MCTone
        let detailKey: String
        switch input.playToolsInstalled {
        case .none:
            tone = .neutral
            detailKey = "studio.readiness.checking"
        case .some(true):
            tone = .positive
            detailKey = "studio.readiness.runtime.installed"
        case .some(false):
            tone = .critical
            detailKey = "studio.readiness.runtime.missing"
        }
        return MCStatusCheck(
            id: "runtime", titleKey: "studio.readiness.runtime", detail: localized(detailKey, locale: locale),
            tone: tone, systemImage: "cpu"
        )
    }

    private static func locationCheck(_ input: StudioReadinessInput, locale: Locale) -> MCStatusCheck {
        MCStatusCheck(
            id: "location",
            titleKey: "studio.readiness.location",
            detail: localized(
                input.appInApplicationsFolder ? "studio.readiness.location.ok" : "studio.readiness.location.move",
                locale: locale
            ),
            tone: input.appInApplicationsFolder ? .positive : .caution,
            systemImage: "folder"
        )
    }

    private static func runtimePostureCheck(_ input: StudioReadinessInput, locale: Locale) -> MCStatusCheck {
        let tone: MCTone
        let detailKey: String
        switch input.runtimePosture {
        case .checking:
            tone = .neutral
            detailKey = "studio.readiness.checking"
        case .catalystAndVPhoneReady:
            tone = .positive
            detailKey = "runtime.capsule.dualReady"
        case .catalystOnly:
            tone = .positive
            detailKey = "runtime.capsule.catalystReady"
        case .vphoneNeedsSetup:
            tone = .info
            detailKey = "runtime.capsule.vphoneSetup"
        }
        return MCStatusCheck(
            id: "signing", titleKey: "studio.readiness.signing", detail: localized(detailKey, locale: locale),
            tone: tone, systemImage: "checkmark.shield"
        )
    }

    private static func compatibilityCheck(_ input: StudioReadinessInput, locale: Locale) -> MCStatusCheck {
        let flagged = input.appsMissingPlayTools + input.appsOverPixelBudget
        let detail: String
        if input.installedApps == 0 {
            detail = localized("studio.readiness.compat.empty", locale: locale)
        } else if flagged == 0 {
            detail = MCLocalizer.format("studio.readiness.compat.ok", locale: locale, input.installedApps)
        } else {
            detail = MCLocalizer.format("studio.readiness.compat.flagged", locale: locale, flagged)
        }
        return MCStatusCheck(
            id: "compatibility",
            titleKey: "studio.readiness.compat",
            detail: detail,
            tone: input.installedApps == 0 ? .neutral : (flagged == 0 ? .positive : .caution),
            systemImage: "app.badge.checkmark"
        )
    }

    private static func sourcesCheck(_ input: StudioReadinessInput, locale: Locale) -> MCStatusCheck {
        let tone: MCTone
        let detail: String
        if input.invalidSources > 0 {
            tone = .caution
            detail = MCLocalizer.format("studio.readiness.sources.invalid", locale: locale, input.invalidSources)
        } else if input.enabledSources == 0 {
            tone = .neutral
            detail = localized("studio.readiness.sources.none", locale: locale)
        } else {
            tone = .positive
            detail = MCLocalizer.format("studio.readiness.sources.ok", locale: locale, input.enabledSources)
        }
        return MCStatusCheck(
            id: "sources", titleKey: "studio.readiness.sources", detail: detail,
            tone: tone, systemImage: "shippingbox"
        )
    }

    private static func activityCheck(_ input: StudioReadinessInput, locale: Locale) -> MCStatusCheck {
        MCStatusCheck(
            id: "activity",
            titleKey: "activity.title",
            detail: localized(
                input.activityInProgress ? "studio.readiness.activity.busy" : "activity.idle",
                locale: locale
            ),
            tone: input.activityInProgress ? .info : .positive,
            systemImage: "tray.full"
        )
    }
}
