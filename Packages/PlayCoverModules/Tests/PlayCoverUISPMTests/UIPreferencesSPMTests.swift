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
    func defaultsToExpectedStudioWorkspacePreferences() throws {
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let preferences = UIPreferences(userDefaults: defaults)
        #expect(preferences.showPlannedModules)
        #expect(!preferences.hideDockWhenIdle)
        #expect(defaults.object(forKey: UIPreferences.showPlannedModulesKey) == nil)
        #expect(defaults.object(forKey: UIPreferences.hideDockWhenIdleKey) == nil)
    }

    @Test
    func persistsAndRestoresStudioWorkspacePreferences() throws {
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let preferences = UIPreferences(userDefaults: defaults)
        preferences.showPlannedModules = false
        preferences.hideDockWhenIdle = true
        #expect(!UIPreferences(userDefaults: defaults).showPlannedModules)
        #expect(UIPreferences(userDefaults: defaults).hideDockWhenIdle)
    }
}
