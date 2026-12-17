//
//  StudioBuiltInModules.swift
//  PlayCover
//
//  The standard 1.1 registry: core workbench tabs, drawer slots, dock items, commands,
//  the 1.1 roadmap modules (planned) and the Workspace settings slot.
//

import SwiftUI

extension MCWorkspaceModuleRegistry {
    /// Registry used by the live app. Tests build their own instances.
    static let shared = MCWorkspaceModuleRegistry.standard()

    static let standardProviders: [any MCWorkspaceModuleProvider.Type] = [
        StudioCoreStageTabs.self,
        StudioCoreDrawerSlots.self,
        StudioCoreDockItems.self,
        StudioCoreCommands.self,
        MCContainerRuntimeModule.self,
        StudioTelemetryMonitorModule.self,
        StudioNetworkWorkbenchModule.self,
        StudioDiagnosticsConsoleModule.self,
        StudioMCPServerModule.self,
        StudioLumineAgentModule.self,
        StudioRoadmapModules.self,
        StudioWorkspaceSettingsSlot.self
    ]

    static func standard() -> MCWorkspaceModuleRegistry {
        MCWorkspaceModuleRegistry(providers: standardProviders)
    }
}

enum MCContainerRuntimeModule: MCWorkspaceModuleProvider {
    static let moduleID = "containers.runtime"

    static func register(into registry: MCWorkspaceModuleRegistry) {
        registry.register(module: MCWorkspaceModuleDescriptor(
            id: moduleID,
            titleKey: "studio.module.containers_runtime.title",
            subtitleKey: "studio.module.containers_runtime.subtitle",
            systemImage: "shippingbox.fill",
            order: 2,
            availability: .available,
            badge: { dependencies in
                let running = dependencies.containerRuntime.runningContainerCount
                return running > 0 ? running : nil
            },
            overviewMetric: { dependencies in
                let runtime = dependencies.containerRuntime
                let total = runtime.containers.count
                let running = runtime.runningContainerCount
                let imagesCount = runtime.images.count
                return MCMetric(
                    id: "containers.runtime",
                    titleKey: "studio.module.containers_runtime.title",
                    value: "\(running)/\(total)",
                    captionKey: "studio.module.containers_runtime.imagesCount",
                    captionValue: "\(imagesCount)",
                    tone: running > 0 ? .positive : .neutral,
                    systemImage: "shippingbox.fill"
                )
            },
            makeDetail: { context in AnyView(MCContainerWorkspaceView(context: context)) }
        ))
    }
}

enum StudioNetworkWorkbenchModule: MCWorkspaceModuleProvider {
    static let moduleID = "network.workbench"

    static func register(into registry: MCWorkspaceModuleRegistry) {
        registry.register(module: MCWorkspaceModuleDescriptor(
            id: moduleID,
            titleKey: "studio.module.network.title",
            subtitleKey: "studio.module.network.subtitle",
            systemImage: "network.badge.shield.half.filled",
            order: 10,
            availability: .available,
            badge: { dependencies in
                let count = dependencies.mitmCoordinator.activePorts.count
                return count > 0 ? count : nil
            },
            makeDetail: { context in AnyView(NetworkStudioView(context: context)) }
        ))
    }
}

enum StudioDiagnosticsConsoleModule: MCWorkspaceModuleProvider {
    static let moduleID = "diagnostics.console"

    static func register(into registry: MCWorkspaceModuleRegistry) {
        registry.register(module: MCWorkspaceModuleDescriptor(
            id: moduleID,
            titleKey: "studio.module.diagnostics.title",
            subtitleKey: "studio.module.diagnostics.subtitle",
            systemImage: "stethoscope",
            order: 20,
            availability: .available,
            makeDetail: { context in AnyView(StudioDiagnosticsConsoleView(context: context)) }
        ))
    }
}

enum StudioMCPServerModule: MCWorkspaceModuleProvider {
    static let moduleID = "mcp.server"

    static func register(into registry: MCWorkspaceModuleRegistry) {
        registry.register(module: MCWorkspaceModuleDescriptor(
            id: moduleID,
            titleKey: "studio.module.mcp_server.title",
            subtitleKey: "studio.module.mcp_server.subtitle",
            systemImage: "server.rack",
            order: 30,
            availability: .available,
            badge: { dependencies in
                guard dependencies.mcpCoordinator.isRunning else { return nil }
                return max(1, dependencies.mcpCoordinator.connectedBridgeBundleIDs.count)
            },
            makeDetail: { context in AnyView(StudioMCPConsoleView(context: context)) }
        ))
    }
}

enum StudioLumineAgentModule: MCWorkspaceModuleProvider {
    static let moduleID = "agent.lumine"

    static func register(into registry: MCWorkspaceModuleRegistry) {
        registry.register(module: MCWorkspaceModuleDescriptor(
            id: moduleID,
            titleKey: "studio.module.agent_lumine.title",
            subtitleKey: "studio.module.agent_lumine.subtitle",
            systemImage: "sparkles.rectangle.stack",
            order: 35,
            availability: .available,
            badge: { dependencies in
                dependencies.lumineCoordinator.isRunning ? 1 : nil
            },
            makeDetail: { context in AnyView(StudioLumineAgentView(context: context)) }
        ))
    }
}

/// 1.1 roadmap modules. They appear on the Command Center as "Planned" so the shell's
/// extension points are visible; registering a real descriptor with the same id replaces them.
enum StudioRoadmapModules: MCWorkspaceModuleProvider {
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
                titleKey: "studio.module.\(keyStem).title",
                subtitleKey: "studio.module.\(keyStem).subtitle",
                systemImage: symbols[moduleID] ?? "puzzlepiece",
                order: 100 + index * 10,
                availability: .planned,
                showsInSidebar: false,
                makeDetail: { _ in
                    AnyView(MCEmptyState(
                        systemImage: symbols[moduleID] ?? "puzzlepiece",
                        titleKey: "studio.module.unavailable.title",
                        messageKey: "studio.module.unavailable.message",
                        tone: .neutral
                    ))
                }
            ))
        }
    }
}

enum StudioWorkspaceSettingsSlot: MCWorkspaceModuleProvider {
    static func register(into registry: MCWorkspaceModuleRegistry) {
        registry.register(settingsSlot: MCSettingsSlot(
            id: "studio.workspace",
            titleKey: "studio.settings.slot.title",
            systemImage: "sparkles",
            order: 10,
            makeContent: { AnyView(StudioWorkspaceSettingsContent()) }
        ))
    }
}

private struct StudioWorkspaceSettingsContent: View {
    @AppStorage(StudioWorkspaceSettingsKeys.showPlannedModules) private var showPlannedModules = false
    @AppStorage(StudioWorkspaceSettingsKeys.hideDockWhenIdle) private var hideDockWhenIdle = false

    var body: some View {
        MCDividedColumn {
            MCToggleRow(titleKey: "studio.settings.showPlanned", isOn: $showPlannedModules)
            MCToggleRow(titleKey: "studio.settings.hideDockWhenIdle", isOn: $hideDockWhenIdle)
        }
    }
}
