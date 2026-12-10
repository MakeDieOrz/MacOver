//
//  MCWorkspaceModuleRegistry.swift
//  PlayCover
//
//  Descriptor-driven extensibility for the MacOver 1.1 shell. Feature modules
//  (MCP Server, Automation Bridge, Plugin Hub, Network Workbench, Keymap Studio,
//  Diagnostics Console, …) contribute value-type descriptors; the shell renders
//  them into sidebar sections, overview telemetry, workbench tabs, inspector slots
//  and settings without any change to shell chrome.
//

import Observation
import SwiftUI

// MARK: - Destinations

/// Where the 1.1 shell's detail column is pointed.
enum MCWorkspaceDestination: Hashable, Sendable {
    case overview
    case library
    case store(UUID?)
    case module(String)
    case settings
}

/// Sidebar sections a module can contribute to, in display order.
enum MCSidebarSection: String, CaseIterable, Hashable, Sendable {
    case workspace
    case running
    case modules
    case sources

    var titleKey: String { "studio.sidebar.section.\(rawValue)" }
}

/// Lifecycle stage of a module; drives badges and whether it is navigable.
enum MCModuleAvailability: String, CaseIterable, Hashable, Sendable {
    case available
    case preview
    case planned

    var titleKey: String { "studio.module.availability.\(rawValue)" }

    var tone: MCTone {
        switch self {
        case .available: return .positive
        case .preview: return .accent
        case .planned: return .neutral
        }
    }
}

// MARK: - Contexts handed to module builders

/// Everything a workspace module needs to render and navigate, without reaching into the shell.
struct MCWorkspaceModuleContext {
    let dependencies: PlayCoverDependencies
    let navigate: (MCWorkspaceDestination) -> Void
    let openWorkbench: (PlayApp, String) -> Void
}

/// Bindings an App Stage tab needs to inspect and edit one app.
struct MCStageContext {
    let app: PlayApp
    let settings: AppSettings
    let hasPlayTools: Binding<Bool>
    let blockingTask: Binding<StudioBlockingTask>
    /// Configure section currently in focus.
    let currentSection: String
    /// Monotonic jump nonce so repeated links to the same section still scroll.
    var sectionNonce: Int = 0
    let selectTab: (String, String?) -> Void
    let requestReset: () -> Void
}

typealias MCWorkbenchContext = MCStageContext

/// Stage tabs are grouped Live ▸ Health ▸ Setup in the tab strip.
enum MCStageTabGroup: Int, CaseIterable, Sendable {
    case live
    case health
    case setup
}

/// What a drawer slot can see.
struct MCDrawerContext {
    let dependencies: PlayCoverDependencies
    let destination: MCWorkspaceDestination
    let selectedApp: PlayApp?
}

/// What a Live Dock item can see and do.
struct MCDockContext {
    let dependencies: PlayCoverDependencies
    let isCompact: Bool
    let openApp: (PlayApp) -> Void
    let navigate: (MCWorkspaceDestination) -> Void
}

/// What a command source receives when the palette opens.
struct MCCommandContext {
    let dependencies: PlayCoverDependencies
    let navState: AppNavigationState
    let modules: [MCWorkspaceModuleDescriptor]
    var locale: Locale = .current
    let navigate: (MCWorkspaceDestination) -> Void
    let openApp: (PlayApp) -> Void
    let openSettings: () -> Void
}

typealias MCInspectorContext = MCDrawerContext

// MARK: - Descriptors

struct MCWorkspaceModuleDescriptor: Identifiable {
    let id: String
    let titleKey: String
    let subtitleKey: String
    let systemImage: String
    var section: MCSidebarSection = .modules
    var order: Int = 100
    var availability: MCModuleAvailability = .available
    var showsInSidebar = true
    /// Optional rail badge (e.g. live session count).
    var badge: ((PlayCoverDependencies) -> Int?)?
    /// Optional Command Center telemetry card.
    var overviewMetric: ((PlayCoverDependencies) -> MCMetric)?
    let makeDetail: (MCWorkspaceModuleContext) -> AnyView

    var isNavigable: Bool { availability != .planned }
}

struct MCStageTabDescriptor: Identifiable {
    let id: String
    let titleKey: String
    let systemImage: String
    var group: MCStageTabGroup = .setup
    var order: Int = 100
    /// When true the tab content is disabled until PlayTools is injected.
    var requiresPlayTools = false
    var isAvailable: (PlayApp) -> Bool = { _ in true }
    let makeContent: (MCStageContext) -> AnyView
}

typealias MCWorkbenchTabDescriptor = MCStageTabDescriptor

/// A card stacked at the top of the context drawer (activity, live traffic, …).
struct MCDrawerSlotDescriptor: Identifiable {
    let id: String
    var order: Int = 100
    let isVisible: (MCDrawerContext) -> Bool
    let makeContent: (MCDrawerContext) -> AnyView
}

typealias MCInspectorSlotDescriptor = MCDrawerSlotDescriptor

/// A chip (or chip group) in the Live Dock.
struct MCDockItemDescriptor: Identifiable {
    let id: String
    var order: Int = 100
    let isVisible: (PlayCoverDependencies) -> Bool
    let makeContent: (MCDockContext) -> AnyView
}

/// Contributes commands to the ⌘K palette.
struct MCCommandSourceDescriptor: Identifiable {
    let id: String
    var order: Int = 100
    let makeCommands: (MCCommandContext) -> [MCCommand]
}

struct MCSettingsSlot: Identifiable {
    let id: String
    let titleKey: String
    let systemImage: String
    var order: Int = 100
    let makeContent: () -> AnyView
}

// MARK: - Provider protocol

/// A feature module registers its descriptors into a registry. Conform a type per module.
protocol MCWorkspaceModuleProvider {
    static func register(into registry: MCWorkspaceModuleRegistry)
}

// MARK: - Registry

@Observable
final class MCWorkspaceModuleRegistry {
    private(set) var modules: [MCWorkspaceModuleDescriptor] = []
    private(set) var stageTabs: [MCStageTabDescriptor] = []
    private(set) var drawerSlots: [MCDrawerSlotDescriptor] = []
    private(set) var dockItems: [MCDockItemDescriptor] = []
    private(set) var commandSources: [MCCommandSourceDescriptor] = []
    private(set) var settingsSlots: [MCSettingsSlot] = []

    var inspectorSlots: [MCDrawerSlotDescriptor] { drawerSlots }
    var workbenchTabs: [MCStageTabDescriptor] { stageTabs }

    init(providers: [any MCWorkspaceModuleProvider.Type] = []) {
        providers.forEach { $0.register(into: self) }
    }

    /// Registers or replaces (same `id`) a module, keeping deterministic order.
    func register(module: MCWorkspaceModuleDescriptor) {
        modules = Self.upsert(module, into: modules, order: \.order)
    }

    func register(stageTab: MCStageTabDescriptor) {
        stageTabs = Self.upsert(stageTab, into: stageTabs, order: \.order)
    }

    func register(tab: MCStageTabDescriptor) {
        register(stageTab: tab)
    }

    func register(drawerSlot: MCDrawerSlotDescriptor) {
        drawerSlots = Self.upsert(drawerSlot, into: drawerSlots, order: \.order)
    }

    func register(inspectorSlot: MCDrawerSlotDescriptor) {
        register(drawerSlot: inspectorSlot)
    }

    func register(dockItem: MCDockItemDescriptor) {
        dockItems = Self.upsert(dockItem, into: dockItems, order: \.order)
    }

    func register(commandSource: MCCommandSourceDescriptor) {
        commandSources = Self.upsert(commandSource, into: commandSources, order: \.order)
    }

    func register(settingsSlot: MCSettingsSlot) {
        settingsSlots = Self.upsert(settingsSlot, into: settingsSlots, order: \.order)
    }

    func unregister(moduleID: String) {
        modules.removeAll { $0.id == moduleID }
    }

    func module(id: String) -> MCWorkspaceModuleDescriptor? {
        modules.first { $0.id == id }
    }

    func sidebarModules(in section: MCSidebarSection) -> [MCWorkspaceModuleDescriptor] {
        modules.filter { $0.section == section && $0.showsInSidebar && $0.isNavigable }
    }

    func tabs(for app: PlayApp) -> [MCStageTabDescriptor] {
        stageTabs.filter { $0.isAvailable(app) }
    }

    func tab(id: String) -> MCStageTabDescriptor? {
        stageTabs.first { $0.id == id }
    }

    func visibleDrawerSlots(for context: MCDrawerContext) -> [MCDrawerSlotDescriptor] {
        drawerSlots.filter { $0.isVisible(context) }
    }

    func visibleInspectorSlots(for context: MCDrawerContext) -> [MCDrawerSlotDescriptor] {
        visibleDrawerSlots(for: context)
    }

    func visibleDockItems(for dependencies: PlayCoverDependencies) -> [MCDockItemDescriptor] {
        dockItems.filter { $0.isVisible(dependencies) }
    }

    func commands(for context: MCCommandContext) -> [MCCommand] {
        commandSources.flatMap { $0.makeCommands(context) }
    }

    private static func upsert<Item: Identifiable>(
        _ item: Item,
        into items: [Item],
        order: KeyPath<Item, Int>
    ) -> [Item] where Item.ID == String {
        var next = items.filter { $0.id != item.id }
        next.append(item)
        next.sort { ($0[keyPath: order], $0.id) < ($1[keyPath: order], $1.id) }
        return next
    }
}
