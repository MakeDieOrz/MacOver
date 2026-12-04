import Foundation
import PlayCoverCore
import SwiftUI
import Testing
@testable import PlayCover

/// Behavioural parity between the 1.1 Studio controllers and the 1.0.x configuration panes.
@MainActor
struct StudioControllerTests {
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
        let update = StudioDisplayController.dimensionUpdate(for: data, customWidth: 1920, customHeight: 1080)
        #expect(update?.width == expected.width)
        #expect(update?.height == expected.height)

        data.windowWidth = expected.width
        data.windowHeight = expected.height
        #expect(StudioDisplayController.dimensionUpdate(for: data, customWidth: 1920, customHeight: 1080) == nil)

        data.strictEmulationMode = true
        data.windowWidth = 1
        #expect(StudioDisplayController.dimensionUpdate(for: data, customWidth: 1920, customHeight: 1080) == nil)
    }

    @Test
    func resizableRatioPresetsAndScalerClamp() {
        let ratios = [(0, 7, 3, 0, 0), (1, 7, 3, 7, 3), (1, 0, -2, 1, 1), (2, 7, 3, 4, 3), (3, 7, 3, 16, 9),
                      (4, 7, 3, 16, 10), (9, 7, 3, 16, 9)]
        for (type, width, height, expectedWidth, expectedHeight) in ratios {
            let pair = StudioDisplayController.resizableRatio(type: type, customWidth: width, customHeight: height)
            #expect(pair.width == expectedWidth && pair.height == expectedHeight)
        }

        #expect(StudioDisplayController.clampedScaler(10) == 8)
        #expect(StudioDisplayController.clampedScaler(0.1) == 0.25)
        #expect(StudioDisplayController.clampedScaler(1.234) == 1.23)
        #expect(StudioDisplayController.clampedScaler(.nan) == nil)
        #expect(StudioDisplayController.clampedScaler(.infinity) == nil)
        #expect(StudioDisplayController.frameRateKey(.fixed120) == "display.frameRate.fixed120")
    }

    // MARK: Keymaps

    @Test
    func keymapNameValidationMirrorsClassicRules() {
        let existing: Set<String> = ["default", "racing"]
        let validate = { (name: String) in StudioKeymapController.validate(name) { existing.contains($0) } }
        #expect(validate("") == .empty)
        #expect(validate("racing") == .duplicate)
        #expect(validate("drift") == .valid)
        #expect(validate("a/b") == .malformed)
        #expect(validate("../escape") == .malformed)
        #expect(validate(".hidden") == .malformed)
        #expect(validate("racing_v2") == .valid)
        #expect(validate("drift") == (Keymapping.isValidKeymapName("drift") ? .valid : .malformed))
        #expect(StudioKeymapController.displayName(for: URL(fileURLWithPath: "/tmp/racing.plist")) == "racing")
    }

    // MARK: Network rules

    @Test
    func ruleListOperationsMatchClassicEditor() {
        let block = "||ads.example.com^"
        let allow = "@@||auth.example.com^"
        let disabled = NetworkRuleParser.disabledPrefix + "||disabled.example.com^"
        var rules = StudioRuleListController.adding("\(block)\n\(block)\n\(allow)", to: [])
        #expect(rules == [block, allow])
        rules = StudioRuleListController.adding(disabled, to: rules)
        #expect(StudioRuleListController.stats(rules) == StudioRuleListController.Stats(block: 1, allow: 1, disabled: 1))

        let forced = StudioRuleListController.adding("tracker.example.net", forceAllow: true, to: [])
        #expect(forced == [NetworkRuleParser.normalizedAllowRule("tracker.example.net")])

        let toggledOff = StudioRuleListController.settingEnabled(false, at: 0, in: rules)
        #expect(toggledOff[0] == NetworkRuleParser.disabledPrefix + NetworkRuleParser.activeBody(block))
        let toggledOn = StudioRuleListController.settingEnabled(true, at: 0, in: toggledOff)
        #expect(toggledOn[0] == NetworkRuleParser.activeBody(block))
        #expect(StudioRuleListController.settingEnabled(true, at: 99, in: rules) == rules)

        #expect(StudioRuleListController.replacing(at: 0, with: "   ", in: rules) == nil)
        #expect(StudioRuleListController.replacing(at: 0, with: "||cdn.example.org^", in: rules)?[0] == "||cdn.example.org^")
        #expect(StudioRuleListController.moving(from: 0, by: 1, in: rules)[1] == block)
        #expect(StudioRuleListController.moving(from: 0, by: -1, in: rules) == rules)
        #expect(StudioRuleListController.filtered(rules, query: "auth").map(\.offset) == [1])
        #expect(StudioRuleListController.isInvalidInput("") == false)
        #expect(StudioRuleListController.exportContent(bundleID: "b", rules: [block]).hasPrefix("# MacOver Network Rules for b\n"))
    }

    // MARK: Maintenance

    @Test
    func residualPlayChainArtifactsMatchClassicCleanup() {
        let names = [
            "app.demo", "app.demo.key", "app.demo.db-wal", "app.demo.v12.bak", "app.demo.db.v3.bak",
            "app.demo.vX.bak", "app.demo.v.bak", "other.app.key", "app.demo.txt"
        ]
        let residual = Set(StudioMaintenanceController.residualPlayChainFiles(for: "app.demo", in: names))
        #expect(residual == ["app.demo", "app.demo.key", "app.demo.db-wal", "app.demo.v12.bak", "app.demo.db.v3.bak"])
        #expect(StudioMaintenanceController.residualPlayChainFiles(for: "", in: names).isEmpty)
    }

    // MARK: Navigation

    @Test
    func legacyPaneIdentifiersMapOntoStageTabs() {
        let cases: [(String, String, String?)] = [
            ("overview", StudioStageTabID.run, nil),
            ("display", StudioStageTabID.configure, "display"),
            ("plugins", StudioStageTabID.configure, "plugins"),
            ("network", StudioStageTabID.network, nil),
            ("info", StudioStageTabID.info, nil),
            ("performance", "performance", nil)
        ]
        for (legacy, tab, section) in cases {
            let target = StudioShellState.stageTarget(forLegacyID: legacy)
            #expect(target.tab == tab)
            #expect(target.section == section)
        }
        #expect(StudioShellState.classicPane(tab: StudioStageTabID.configure, section: "telemetry") == .advanced)
        #expect(StudioShellState.classicPane(tab: StudioStageTabID.run, section: "display") == .overview)
        #expect(StudioShellState.classicPane(tab: StudioStageTabID.network, section: "display") == .network)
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
