//
//  V11ShellState.swift
//  PlayCover
//
//  Navigation state owned by the 1.1 Beta shell. Shared app/selection state stays in
//  `AppNavigationState` so Classic and 1.1 stay in sync across live switches.
//

import Foundation
import Observation
import SwiftUI

/// Stable identifiers for the built-in App Stage tabs.
enum V11StageTabID {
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
enum V11ConfigureSection: String, CaseIterable, Hashable {
    case display
    case device
    case location
    case camera
    case input
    case plugins
    case mcpExtensions
    case advanced
    case telemetry

    var titleKey: String { "v11.configure.section.\(rawValue)" }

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

enum V11LibraryLayout: String, CaseIterable, Hashable {
    case cards
    case telemetry
}

enum V11LibraryScope: String, CaseIterable, Hashable {
    case all
    case running
    case attention
    case strict

    var titleKey: String { "v11.library.scope.\(rawValue)" }

    var systemImage: String {
        switch self {
        case .all: return "square.grid.2x2"
        case .running: return "play.circle"
        case .attention: return "exclamationmark.triangle"
        case .strict: return "lock.shield"
        }
    }

    func includes(_ app: PlayApp) -> Bool {
        switch self {
        case .all: return true
        case .running: return app.isRunning || app.isBusy
        case .attention: return !app.hasPlayToolsCached || app.pixelBudgetRatioCached >= 1
        case .strict: return app.strictEmulationModeCached
        }
    }
}

@Observable
final class V11ShellState {
    private static let layoutKey = "V11LibraryLayout"
    private static let drawerPinnedKey = "V11DrawerPinned"

    var destination: MCWorkspaceDestination = .overview
    var libraryScope: String = V11LibraryScope.all.rawValue
    /// Selected App Stage tab (see `V11StageTabID`).
    var stageTabID: String = V11StageTabID.run
    /// Section scrolled to inside the Configure tab.
    var configureSection: String = V11ConfigureSection.display.rawValue
    /// Monotonic trigger incremented whenever a caller explicitly jumps to a Configure section.
    var configureSectionNonce: Int = 0
    /// ⌘K command palette visibility.
    var isPaletteShown = false
    /// Live Dock mini-console expansion.
    var isDockExpanded = false
    var libraryLayout: V11LibraryLayout {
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
           let stored = V11LibraryLayout(rawValue: raw) {
            libraryLayout = stored
        } else {
            libraryLayout = .cards
        }
        isDrawerPinned = userDefaults.bool(forKey: Self.drawerPinnedKey)
    }

    var resolvedScope: V11LibraryScope {
        V11LibraryScope(rawValue: libraryScope) ?? .all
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
        case .overview, .module:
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
            return (V11StageTabID.run, nil)
        case ConfigPane.network.rawValue:
            return (V11StageTabID.network, nil)
        case ConfigPane.info.rawValue:
            return (V11StageTabID.info, nil)
        default:
            if let section = V11ConfigureSection(rawValue: identifier) {
                return (V11StageTabID.configure, section.rawValue)
            }
            return (identifier, nil)
        }
    }

    static func classicPane(tab: String, section: String) -> ConfigPane {
        switch tab {
        case V11StageTabID.configure:
            return V11ConfigureSection(rawValue: section)?.classicPane ?? .display
        case V11StageTabID.network:
            return .network
        case V11StageTabID.info, V11StageTabID.storage, V11StageTabID.crashes:
            return .info
        default:
            return .overview
        }
    }
}
