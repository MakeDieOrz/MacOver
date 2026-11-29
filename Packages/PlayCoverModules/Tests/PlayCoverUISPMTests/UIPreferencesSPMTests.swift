import Foundation
import Testing
@testable import PlayCoverUI

@Suite(.serialized)
@MainActor
struct UIPreferencesSPMTests {
    private func makeIsolatedDefaults() throws -> (UserDefaults, String) {
        let suiteName = "app.makedie.MacOverUISPMTests.UIPreferences.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return (defaults, suiteName)
    }

    @Test
    func defaultsToClassicInterface() throws {
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let preferences = UIPreferences(userDefaults: defaults)
        #expect(preferences.uiMode == .classic10x)
        #expect(AppUIMode.defaultMode == .classic10x)
        #expect(defaults.string(forKey: UIPreferences.uiModeKey) == nil)
    }

    @Test
    func persistsAndRestoresSelectedInterface() throws {
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let preferences = UIPreferences(userDefaults: defaults)
        preferences.uiMode = .nextGen11Beta
        #expect(defaults.string(forKey: UIPreferences.uiModeKey) == AppUIMode.nextGen11Beta.rawValue)
        #expect(UIPreferences(userDefaults: defaults).uiMode == .nextGen11Beta)
        preferences.toggleMode()
        #expect(preferences.uiMode == .classic10x)
        #expect(UIPreferences(userDefaults: defaults).uiMode == .classic10x)
    }

    @Test
    func unknownStoredValueFallsBackToClassic() throws {
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set("holographic-2030", forKey: UIPreferences.uiModeKey)
        #expect(UIPreferences(userDefaults: defaults).uiMode == .classic10x)
    }

    @Test
    func modeMetadataIsStable() {
        #expect(AppUIMode.allCases == [.classic10x, .nextGen11Beta])
        #expect(AppUIMode.classic10x.toggled == .nextGen11Beta)
        #expect(AppUIMode.nextGen11Beta.toggled == .classic10x)
        #expect(AppUIMode.nextGen11Beta.isNextGen)
        #expect(!AppUIMode.classic10x.isNextGen)
        #expect(AppUIMode.classic10x.titleKey == "uiMode.classic10x.title")
        #expect(AppUIMode.nextGen11Beta.subtitleKey == "uiMode.nextGen11Beta.subtitle")
    }
}
