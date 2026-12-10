//
//  StudioShellState.swift
//  PlayCover
//
//  Navigation state owned by the 1.1 Beta shell. Shared app/selection state stays in
//  `AppNavigationState` so Classic and 1.1 stay in sync across live switches.
//

import Foundation
import MacOverVPhone
import Observation
import SwiftUI

/// Stable identifiers for the built-in App Stage tabs.
enum StudioStageTabID {
    static let run = "run"
    static let performance = "performance"
    static let shield = "shield"
    static let network = "network"
    static let storage = "storage"
    static let crashes = "crashes"
    static let configure = "configure"
    static let info = "info"
}

/// The Configure sections of the App Stage.
enum StudioConfigureSection: String, CaseIterable, Hashable {
    case display
    case device
    case location
    case camera
    case input
    case plugins
    case mcpExtensions
    case advanced
    case telemetry

    var titleKey: String { "studio.configure.section.\(rawValue)" }

    var systemImage: String {
        switch self {
        case .display: return "display"
        case .device: return "ipad.landscape"
        case .location: return "location.fill.viewfinder"
        case .camera: return "camera.viewfinder"
        case .input: return "keyboard"
        case .plugins: return "puzzlepiece.extension"
        case .mcpExtensions: return "sparkles.rectangle.stack"
        case .advanced: return "wrench.and.screwdriver"
        case .telemetry: return "waveform.path.ecg"
        }
    }

    var classicPane: ConfigPane {
        switch self {
        case .display: return .display
        case .device: return .device
        case .location: return .location
        case .camera: return .camera
        case .input: return .input
        case .plugins: return .plugins
        case .mcpExtensions: return .mcpExtensions
        case .advanced, .telemetry: return .advanced
        }
    }
}

enum StudioSettingsCategory: String, CaseIterable, Identifiable, Hashable, Sendable {
    case general
    case apps
    case sources
    case runtime
    case security
    case mcp
    case updates

    var id: String { rawValue }

    var titleKey: String {
        switch self {
        case .general: return "settings.tab.general"
        case .apps: return "settings.section.apps"
        case .sources: return "preferences.tab.ipasource"
        case .runtime: return "settings.section.runtime"
        case .security: return "settings.section.security"
        case .mcp: return "settings.tab.mcp"
        case .updates: return "preferences.tab.updates"
        }
    }

    var systemImage: String {
        switch self {
        case .general: return "gearshape"
        case .apps: return "square.stack.3d.up"
        case .sources: return "list.bullet.rectangle"
        case .runtime: return "shippingbox.fill"
        case .security: return "key.fill"
        case .mcp: return "server.rack"
        case .updates: return "arrow.down.circle"
        }
    }
}

enum StudioLibraryLayout: String, CaseIterable, Hashable {
    case cards
    case telemetry
}

enum StudioLibraryScope: String, CaseIterable, Hashable {
    case all
    case native
    case container
    case running
    case attention
    case strict

    var titleKey: String { "studio.library.scope.\(rawValue)" }

    var systemImage: String {
        switch self {
        case .all: return "square.grid.2x2"
        case .native: return "macwindow"
        case .container: return "shippingbox.fill"
        case .running: return "play.circle"
        case .attention: return "exclamationmark.triangle"
        case .strict: return "lock.shield"
        }
    }

    func includes(_ app: PlayApp) -> Bool {
        switch self {
        case .all, .native: return true
        case .container: return false
        case .running: return app.isRunning || app.isBusy
        case .attention: return !app.hasPlayToolsCached || app.pixelBudgetRatioCached >= 1
        case .strict: return app.strictEmulationModeCached
        }
    }

    func includesContainerApp(
        _ app: MCInstalledContainerAppRecord,
        container: MCContainerRecord?
    ) -> Bool {
        switch self {
        case .all, .container:
            return true
        case .native:
            return false
        case .running:
            guard let state = container?.state else { return false }
            return state == .running || state == .booting || state == .paused
        case .attention:
            return container == nil || container?.state == .failed
        case .strict:
            return app.isDedicatedContainer
        }
    }
}

@Observable
final class StudioShellState {
    private static let layoutKey = "StudioLibraryLayout"
    private static let drawerPinnedKey = "StudioDrawerPinned"

    var destination: MCWorkspaceDestination = .overview
    var settingsCategory: StudioSettingsCategory = .general
    var libraryScope: String = StudioLibraryScope.all.rawValue
    /// Selected App Stage tab (see `StudioStageTabID`).
    var stageTabID: String = StudioStageTabID.run
    /// Section scrolled to inside the Configure tab.
    var configureSection: String = StudioConfigureSection.display.rawValue
    /// Monotonic trigger incremented whenever a caller explicitly jumps to a Configure section.
    var configureSectionNonce: Int = 0
    /// ⌘K command palette visibility.
    var isPaletteShown = false
    /// Live Dock mini-console expansion.
    var isDockExpanded = false
    var libraryLayout: StudioLibraryLayout {
        didSet {
            guard oldValue != libraryLayout else { return }
            userDefaults.set(libraryLayout.rawValue, forKey: Self.layoutKey)
        }
    }
    /// Wide windows may pin the context drawer into a push column.
    var isDrawerPinned: Bool {
        didSet {
            guard oldValue != isDrawerPinned else { return }
            userDefaults.set(isDrawerPinned, forKey: Self.drawerPinnedKey)
        }
    }

    @ObservationIgnored private let userDefaults: UserDefaults

    init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
        if let raw = userDefaults.string(forKey: Self.layoutKey),
           let stored = StudioLibraryLayout(rawValue: raw) {
            libraryLayout = stored
        } else {
            libraryLayout = .cards
        }
        isDrawerPinned = userDefaults.bool(forKey: Self.drawerPinnedKey)
    }

    var resolvedScope: StudioLibraryScope {
        StudioLibraryScope(rawValue: libraryScope) ?? .all
    }

    /// Points the shell at `destination`, keeping the shared navigation state consistent so
    /// the inspector and the Classic UI agree on what is selected.
    func navigate(to destination: MCWorkspaceDestination, navState: AppNavigationState) {
        if navState.configTargetID != nil {
            navState.closeConfiguration()
        }
        self.destination = destination
        switch destination {
        case .library:
            navState.sidebarDestination = .library
        case .store(let sourceID):
            navState.sidebarDestination = sourceID.map { .storeSource($0) } ?? .storeAll
        case .overview, .module, .settings:
            break
        }
    }

    /// Adopts whatever the Classic UI was showing when switching into 1.1.
    func adopt(from navState: AppNavigationState) {
        switch navState.sidebarDestination ?? .library {
        case .library:
            if case .store = destination {
                destination = .library
            }
        case .storeAll:
            destination = .store(nil)
        case .storeSource(let sourceID):
            destination = .store(sourceID)
        }
    }

    /// Opens the App Stage on `tab` (and optionally a Configure section), keeping the shared
    /// navigation state in sync so a live switch to Classic lands on the matching pane.
    func openStage(for app: PlayApp, tab: String, section: String? = nil, navState: AppNavigationState) {
        stageTabID = tab
        if let section {
            configureSection = section
            configureSectionNonce &+= 1
        }
        navState.openConfiguration(for: app, pane: Self.classicPane(tab: tab, section: configureSection))
    }

    /// Selects a tab inside the already-open stage.
    func selectStageTab(_ tab: String, section: String? = nil, navState: AppNavigationState) {
        stageTabID = tab
        if let section {
            configureSection = section
            configureSectionNonce &+= 1
        }
        navState.activeConfigPane = Self.classicPane(tab: tab, section: configureSection)
    }

    /// Entry point used across the shell; accepts stage tab IDs or legacy `ConfigPane` raw values.
    func openWorkbench(for app: PlayApp, tabID: String, navState: AppNavigationState) {
        let target = Self.stageTarget(forLegacyID: tabID)
        openStage(for: app, tab: target.tab, section: target.section, navState: navState)
    }

    static func stageTarget(forLegacyID identifier: String) -> (tab: String, section: String?) {
        switch identifier {
        case ConfigPane.overview.rawValue:
            return (StudioStageTabID.run, nil)
        case ConfigPane.network.rawValue:
            return (StudioStageTabID.network, nil)
        case ConfigPane.info.rawValue:
            return (StudioStageTabID.info, nil)
        default:
            if let section = StudioConfigureSection(rawValue: identifier) {
                return (StudioStageTabID.configure, section.rawValue)
            }
            return (identifier, nil)
        }
    }

    static func classicPane(tab: String, section: String) -> ConfigPane {
        switch tab {
        case StudioStageTabID.configure:
            return StudioConfigureSection(rawValue: section)?.classicPane ?? .display
        case StudioStageTabID.network:
            return .network
        case StudioStageTabID.info, StudioStageTabID.storage, StudioStageTabID.crashes:
            return .info
        default:
            return .overview
        }
    }
}
