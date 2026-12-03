import Foundation
import PlayCoverCore
import SwiftUI
import Testing
@testable import PlayCover

/// Behavioural parity between the 1.1 Studio controllers and the 1.0.x configuration panes.
@MainActor
struct V11ControllerTests {
    // MARK: Display

    @Test
    func displayDimensionUpdateMatchesClassicComputation() {
        var data = AppSettingsData()
        data.strictEmulationMode = false
        data.resolution = 3
        data.aspectRatio = 2
        data.windowWidth = 1
        data.windowHeight = 1
        let expected = AppSettingsData.computedDimensions(
            resolution: 3, aspectRatio: 2, customWidth: 1920, customHeight: 1080
        )
        let update = V11DisplayController.dimensionUpdate(for: data, customWidth: 1920, customHeight: 1080)
        #expect(update?.width == expected.width)
        #expect(update?.height == expected.height)

        data.windowWidth = expected.width
        data.windowHeight = expected.height
        #expect(V11DisplayController.dimensionUpdate(for: data, customWidth: 1920, customHeight: 1080) == nil)

        data.strictEmulationMode = true
        data.windowWidth = 1
        #expect(V11DisplayController.dimensionUpdate(for: data, customWidth: 1920, customHeight: 1080) == nil)
    }

    @Test
    func resizableRatioPresetsAndScalerClamp() {
        let ratios = [(0, 7, 3, 0, 0), (1, 7, 3, 7, 3), (1, 0, -2, 1, 1), (2, 7, 3, 4, 3), (3, 7, 3, 16, 9),
                      (4, 7, 3, 16, 10), (9, 7, 3, 16, 9)]
        for (type, width, height, expectedWidth, expectedHeight) in ratios {
            let pair = V11DisplayController.resizableRatio(type: type, customWidth: width, customHeight: height)
            #expect(pair.width == expectedWidth && pair.height == expectedHeight)
        }

        #expect(V11DisplayController.clampedScaler(10) == 8)
        #expect(V11DisplayController.clampedScaler(0.1) == 0.25)
        #expect(V11DisplayController.clampedScaler(1.234) == 1.23)
        #expect(V11DisplayController.clampedScaler(.nan) == nil)
        #expect(V11DisplayController.clampedScaler(.infinity) == nil)
        #expect(V11DisplayController.frameRateKey(.fixed120) == "display.frameRate.fixed120")
    }

    // MARK: Keymaps

    @Test
    func keymapNameValidationMirrorsClassicRules() {
        let existing: Set<String> = ["default", "racing"]
        let validate = { (name: String) in V11KeymapController.validate(name) { existing.contains($0) } }
        #expect(validate("") == .empty)
        #expect(validate("racing") == .duplicate)
        #expect(validate("drift") == .valid)
        #expect(validate("a/b") == .malformed)
        #expect(validate("../escape") == .malformed)
        #expect(validate(".hidden") == .malformed)
        #expect(validate("racing_v2") == .valid)
        #expect(validate("drift") == (Keymapping.isValidKeymapName("drift") ? .valid : .malformed))
        #expect(V11KeymapController.displayName(for: URL(fileURLWithPath: "/tmp/racing.plist")) == "racing")
    }

    // MARK: Network rules

    @Test
    func ruleListOperationsMatchClassicEditor() {
        let block = "||ads.example.com^"
        let allow = "@@||auth.example.com^"
        let disabled = NetworkRuleParser.disabledPrefix + "||disabled.example.com^"
        var rules = V11RuleListController.adding("\(block)\n\(block)\n\(allow)", to: [])
        #expect(rules == [block, allow])
        rules = V11RuleListController.adding(disabled, to: rules)
        #expect(V11RuleListController.stats(rules) == V11RuleListController.Stats(block: 1, allow: 1, disabled: 1))

        let forced = V11RuleListController.adding("tracker.example.net", forceAllow: true, to: [])
        #expect(forced == [NetworkRuleParser.normalizedAllowRule("tracker.example.net")])

        let toggledOff = V11RuleListController.settingEnabled(false, at: 0, in: rules)
        #expect(toggledOff[0] == NetworkRuleParser.disabledPrefix + NetworkRuleParser.activeBody(block))
        let toggledOn = V11RuleListController.settingEnabled(true, at: 0, in: toggledOff)
        #expect(toggledOn[0] == NetworkRuleParser.activeBody(block))
        #expect(V11RuleListController.settingEnabled(true, at: 99, in: rules) == rules)

        #expect(V11RuleListController.replacing(at: 0, with: "   ", in: rules) == nil)
        #expect(V11RuleListController.replacing(at: 0, with: "||cdn.example.org^", in: rules)?[0] == "||cdn.example.org^")
        #expect(V11RuleListController.moving(from: 0, by: 1, in: rules)[1] == block)
        #expect(V11RuleListController.moving(from: 0, by: -1, in: rules) == rules)
        #expect(V11RuleListController.filtered(rules, query: "auth").map(\.offset) == [1])
        #expect(V11RuleListController.isInvalidInput("") == false)
        #expect(V11RuleListController.exportContent(bundleID: "b", rules: [block]).hasPrefix("# MacOver Network Rules for b\n"))
    }

    // MARK: Maintenance

    @Test
    func residualPlayChainArtifactsMatchClassicCleanup() {
        let names = [
            "app.demo", "app.demo.key", "app.demo.db-wal", "app.demo.v12.bak", "app.demo.db.v3.bak",
            "app.demo.vX.bak", "app.demo.v.bak", "other.app.key", "app.demo.txt"
        ]
        let residual = Set(V11MaintenanceController.residualPlayChainFiles(for: "app.demo", in: names))
        #expect(residual == ["app.demo", "app.demo.key", "app.demo.db-wal", "app.demo.v12.bak", "app.demo.db.v3.bak"])
        #expect(V11MaintenanceController.residualPlayChainFiles(for: "", in: names).isEmpty)
    }

    // MARK: Navigation

    @Test
    func legacyPaneIdentifiersMapOntoStageTabs() {
        let cases: [(String, String, String?)] = [
            ("overview", V11StageTabID.run, nil),
            ("display", V11StageTabID.configure, "display"),
            ("plugins", V11StageTabID.configure, "plugins"),
            ("network", V11StageTabID.network, nil),
            ("info", V11StageTabID.info, nil),
            ("performance", "performance", nil)
        ]
        for (legacy, tab, section) in cases {
            let target = V11ShellState.stageTarget(forLegacyID: legacy)
            #expect(target.tab == tab)
            #expect(target.section == section)
        }
        #expect(V11ShellState.classicPane(tab: V11StageTabID.configure, section: "telemetry") == .advanced)
        #expect(V11ShellState.classicPane(tab: V11StageTabID.run, section: "display") == .overview)
        #expect(V11ShellState.classicPane(tab: V11StageTabID.network, section: "display") == .network)
    }

    // MARK: Palette & layout

    @Test
    func commandRankerOrdersByMatchQuality() {
        let commands = [
            MCCommand(id: "a", title: "Diagnostics Console", group: .modules) {},
            MCCommand(id: "b", title: "Open Nebula Drift", group: .apps, keywords: ["app.nebula"]) {},
            MCCommand(id: "c", title: "Nebula", group: .apps) {},
            MCCommand(id: "d", title: "Copy Logs", group: .actions) {},
            MCCommand(id: "e", title: "Network Workbench", group: .navigation) {}
        ]
        #expect(MCCommandRanker.rank(commands, query: "nebula").map(\.id).prefix(2) == ["c", "b"])
        #expect(MCCommandRanker.rank(commands, query: "app.neb").map(\.id) == ["b"])
        #expect(MCCommandRanker.rank(commands, query: "dgc").map(\.id) == ["a"])
        #expect(MCCommandRanker.rank(commands, query: "zzz").isEmpty)
        #expect(MCCommandRanker.rank(commands, query: "").map(\.id) == ["e", "b", "c", "d", "a"])
        #expect(MCMasonryLayout.columnCount(for: 1000, minColumnWidth: 320, spacing: 12) == 3)
        #expect(MCMasonryLayout.columnCount(for: 200, minColumnWidth: 320, spacing: 12) == 1)
        #expect(MCMasonryLayout.columnCount(for: .infinity, minColumnWidth: 320, spacing: 12) == 1)
        #expect(MCMasonryLayout.columnCount(for: .nan, minColumnWidth: 320, spacing: 12) == 1)
    }
}
