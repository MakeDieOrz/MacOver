//
//  V11ReadinessModel.swift
//  PlayCover
//
//  Pure, testable system-readiness scoring for the Command Center.
//

import Foundation

/// Signing posture reduced to what readiness cares about.
enum V11SigningPosture: Equatable {
    case checking
    case playChain
    case native
    case rebootPending
}

/// Inputs captured from live dependencies; kept as plain values so scoring is unit-testable.
struct V11ReadinessInput: Equatable {
    var installedApps = 0
    var appsMissingPlayTools = 0
    var appsOverPixelBudget = 0
    var playToolsInstalled: Bool?
    var appInApplicationsFolder = true
    var signing: V11SigningPosture = .checking
    var enabledSources = 0
    var invalidSources = 0
    var activityInProgress = false
}

struct V11ReadinessModel: Equatable {
    let checks: [MCStatusCheck]
    let score: Double
    let tone: MCTone
    let attentionCount: Int

    init(input: V11ReadinessInput, locale: Locale = .current) {
        let checks = Self.makeChecks(input, locale: locale)
        self.checks = checks
        let total = checks.reduce(0) { $0 + $1.tone.healthWeight }
        score = checks.isEmpty ? 1 : total / Double(checks.count)
        tone = MCTone.worst(of: checks.map(\.tone))
        attentionCount = checks.filter { $0.tone == .caution || $0.tone == .critical }.count
    }

    var headlineKey: String {
        switch tone {
        case .critical: return "v11.readiness.headline.critical"
        case .caution: return "v11.readiness.headline.attention"
        default: return "v11.readiness.headline.ready"
        }
    }

    private static func localized(_ key: String, locale: Locale) -> String {
        MCLocalizer.localized(key, locale: locale)
    }

    private static func makeChecks(_ input: V11ReadinessInput, locale: Locale) -> [MCStatusCheck] {
        [
            runtimeCheck(input, locale: locale),
            locationCheck(input, locale: locale),
            signingCheck(input, locale: locale),
            compatibilityCheck(input, locale: locale),
            sourcesCheck(input, locale: locale),
            activityCheck(input, locale: locale)
        ]
    }

    private static func runtimeCheck(_ input: V11ReadinessInput, locale: Locale) -> MCStatusCheck {
        let tone: MCTone
        let detailKey: String
        switch input.playToolsInstalled {
        case .none:
            tone = .neutral
            detailKey = "v11.readiness.checking"
        case .some(true):
            tone = .positive
            detailKey = "v11.readiness.runtime.installed"
        case .some(false):
            tone = .critical
            detailKey = "v11.readiness.runtime.missing"
        }
        return MCStatusCheck(
            id: "runtime", titleKey: "v11.readiness.runtime", detail: localized(detailKey, locale: locale),
            tone: tone, systemImage: "cpu"
        )
    }

    private static func locationCheck(_ input: V11ReadinessInput, locale: Locale) -> MCStatusCheck {
        MCStatusCheck(
            id: "location",
            titleKey: "v11.readiness.location",
            detail: localized(
                input.appInApplicationsFolder ? "v11.readiness.location.ok" : "v11.readiness.location.move",
                locale: locale
            ),
            tone: input.appInApplicationsFolder ? .positive : .caution,
            systemImage: "folder"
        )
    }

    private static func signingCheck(_ input: V11ReadinessInput, locale: Locale) -> MCStatusCheck {
        let tone: MCTone
        let detailKey: String
        switch input.signing {
        case .checking:
            tone = .neutral
            detailKey = "v11.readiness.checking"
        case .playChain:
            tone = .positive
            detailKey = "signing.capsule.playchain"
        case .native:
            tone = .info
            detailKey = "signing.capsule.native"
        case .rebootPending:
            tone = .caution
            detailKey = "signing.capsule.reboot"
        }
        return MCStatusCheck(
            id: "signing", titleKey: "v11.readiness.signing", detail: localized(detailKey, locale: locale),
            tone: tone, systemImage: "signature"
        )
    }

    private static func compatibilityCheck(_ input: V11ReadinessInput, locale: Locale) -> MCStatusCheck {
        let flagged = input.appsMissingPlayTools + input.appsOverPixelBudget
        let detail: String
        if input.installedApps == 0 {
            detail = localized("v11.readiness.compat.empty", locale: locale)
        } else if flagged == 0 {
            detail = MCLocalizer.format("v11.readiness.compat.ok", locale: locale, input.installedApps)
        } else {
            detail = MCLocalizer.format("v11.readiness.compat.flagged", locale: locale, flagged)
        }
        return MCStatusCheck(
            id: "compatibility",
            titleKey: "v11.readiness.compat",
            detail: detail,
            tone: input.installedApps == 0 ? .neutral : (flagged == 0 ? .positive : .caution),
            systemImage: "app.badge.checkmark"
        )
    }

    private static func sourcesCheck(_ input: V11ReadinessInput, locale: Locale) -> MCStatusCheck {
        let tone: MCTone
        let detail: String
        if input.invalidSources > 0 {
            tone = .caution
            detail = MCLocalizer.format("v11.readiness.sources.invalid", locale: locale, input.invalidSources)
        } else if input.enabledSources == 0 {
            tone = .neutral
            detail = localized("v11.readiness.sources.none", locale: locale)
        } else {
            tone = .positive
            detail = MCLocalizer.format("v11.readiness.sources.ok", locale: locale, input.enabledSources)
        }
        return MCStatusCheck(
            id: "sources", titleKey: "v11.readiness.sources", detail: detail,
            tone: tone, systemImage: "shippingbox"
        )
    }

    private static func activityCheck(_ input: V11ReadinessInput, locale: Locale) -> MCStatusCheck {
        MCStatusCheck(
            id: "activity",
            titleKey: "activity.title",
            detail: localized(
                input.activityInProgress ? "v11.readiness.activity.busy" : "activity.idle",
                locale: locale
            ),
            tone: input.activityInProgress ? .info : .positive,
            systemImage: "tray.full"
        )
    }
}
