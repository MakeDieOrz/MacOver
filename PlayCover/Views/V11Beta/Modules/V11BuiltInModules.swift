//
//  V11BuiltInModules.swift
//  PlayCover
//
//  The standard 1.1 registry: core workbench tabs, drawer slots, dock items, commands,
//  the 1.1 roadmap modules (planned) and the Beta settings slot.
//

import SwiftUI

extension MCWorkspaceModuleRegistry {
    /// Registry used by the live app. Tests build their own instances.
    static let shared = MCWorkspaceModuleRegistry.standard()

    static let standardProviders: [any MCWorkspaceModuleProvider.Type] = [
        V11CoreStageTabs.self,
        V11CoreDrawerSlots.self,
        V11CoreDockItems.self,
        V11CoreCommands.self,
        V11TelemetryMonitorModule.self,
        V11NetworkWorkbenchModule.self,
        V11DiagnosticsConsoleModule.self,
        V11MCPServerModule.self,
        V11RoadmapModules.self,
        V11BetaSettingsSlot.self
    ]

    static func standard() -> MCWorkspaceModuleRegistry {
        MCWorkspaceModuleRegistry(providers: standardProviders)
    }
}

enum V11NetworkWorkbenchModule: MCWorkspaceModuleProvider {
    static let moduleID = "network.workbench"

    static func register(into registry: MCWorkspaceModuleRegistry) {
        registry.register(module: MCWorkspaceModuleDescriptor(
            id: moduleID,
            titleKey: "v11.module.network.title",
            subtitleKey: "v11.module.network.subtitle",
            systemImage: "network.badge.shield.half.filled",
            order: 10,
            availability: .preview,
            badge: { dependencies in
                let count = dependencies.mitmCoordinator.activePorts.count
                return count > 0 ? count : nil
            },
            makeDetail: { context in AnyView(V11NetworkStudioView(context: context)) }
        ))
    }
}

enum V11DiagnosticsConsoleModule: MCWorkspaceModuleProvider {
    static let moduleID = "diagnostics.console"

    static func register(into registry: MCWorkspaceModuleRegistry) {
        registry.register(module: MCWorkspaceModuleDescriptor(
            id: moduleID,
            titleKey: "v11.module.diagnostics.title",
            subtitleKey: "v11.module.diagnostics.subtitle",
            systemImage: "stethoscope",
            order: 20,
            availability: .preview,
            makeDetail: { context in AnyView(V11DiagnosticsConsoleView(context: context)) }
        ))
    }
}

enum V11MCPServerModule: MCWorkspaceModuleProvider {
    static let moduleID = "mcp.server"

    static func register(into registry: MCWorkspaceModuleRegistry) {
        registry.register(module: MCWorkspaceModuleDescriptor(
            id: moduleID,
            titleKey: "v11.module.mcp_server.title",
            subtitleKey: "v11.module.mcp_server.subtitle",
            systemImage: "server.rack",
            order: 30,
            availability: .available,
            badge: { dependencies in
                guard dependencies.mcpCoordinator.isRunning else { return nil }
                return max(1, dependencies.mcpCoordinator.connectedBridgeBundleIDs.count)
            },
            makeDetail: { context in AnyView(V11MCPConsoleView(context: context)) }
        ))
    }
}

/// 1.1 roadmap modules. They appear on the Command Center as "Planned" so the shell's
/// extension points are visible; registering a real descriptor with the same id replaces them.
enum V11RoadmapModules: MCWorkspaceModuleProvider {
    static let plannedIDs = ["automation.bridge", "plugin.hub", "keymap.studio"]

    static func register(into registry: MCWorkspaceModuleRegistry) {
        let symbols = [
            "automation.bridge": "point.3.filled.connected.trianglepath.dotted",
            "plugin.hub": "puzzlepiece.extension",
            "keymap.studio": "keyboard.badge.ellipsis"
        ]
        for (index, moduleID) in plannedIDs.enumerated() {
            let keyStem = moduleID.replacingOccurrences(of: ".", with: "_")
            registry.register(module: MCWorkspaceModuleDescriptor(
                id: moduleID,
                titleKey: "v11.module.\(keyStem).title",
                subtitleKey: "v11.module.\(keyStem).subtitle",
                systemImage: symbols[moduleID] ?? "puzzlepiece",
                order: 100 + index * 10,
                availability: .planned,
                showsInSidebar: false,
                makeDetail: { _ in
                    AnyView(MCEmptyState(
                        systemImage: symbols[moduleID] ?? "puzzlepiece",
                        titleKey: "v11.module.unavailable.title",
                        messageKey: "v11.module.unavailable.message",
                        tone: .neutral
                    ))
                }
            ))
        }
    }
}

enum V11BetaSettingsSlot: MCWorkspaceModuleProvider {
    static func register(into registry: MCWorkspaceModuleRegistry) {
        registry.register(settingsSlot: MCSettingsSlot(
            id: "v11.beta",
            titleKey: "v11.settings.slot.title",
            systemImage: "sparkles",
            order: 10,
            makeContent: { AnyView(V11BetaSettingsContent()) }
        ))
    }
}

private struct V11BetaSettingsContent: View {
    @AppStorage(V11BetaSettingsKeys.showPlannedModules) private var showPlannedModules = true
    @AppStorage(V11BetaSettingsKeys.hideDockWhenIdle) private var hideDockWhenIdle = false

    var body: some View {
        Toggle("v11.settings.showPlanned", isOn: $showPlannedModules)
        Toggle("v11.settings.hideDockWhenIdle", isOn: $hideDockWhenIdle)
    }
}
