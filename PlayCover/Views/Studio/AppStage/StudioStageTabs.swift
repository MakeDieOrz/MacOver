//
//  StudioStageTabs.swift
//  PlayCover
//
//  Built-in App Stage tabs. Every tab is native 1.1 UI bound to the shared `AppSettings` /
//  `PlayApp` models; nothing here embeds a Classic configuration pane.
//

import SwiftUI

enum StudioCoreStageTabs: MCWorkspaceModuleProvider {
    static func register(into registry: MCWorkspaceModuleRegistry) {
        registry.register(stageTab: MCStageTabDescriptor(
            id: StudioStageTabID.run, titleKey: "studio.stage.tab.run", systemImage: "play.rectangle",
            group: .live, order: 10,
            makeContent: { context in AnyView(StudioRunConsoleTab(context: context)) }
        ))
        registry.register(stageTab: MCStageTabDescriptor(
            id: StudioStageTabID.network, titleKey: "studio.stage.tab.network",
            systemImage: "network.badge.shield.half.filled", group: .live, order: 40,
            makeContent: { context in AnyView(StudioStageNetworkTab(context: context)) }
        ))
        registry.register(stageTab: MCStageTabDescriptor(
            id: StudioStageTabID.performance,
            titleKey: "studio.stage.tab.performance",
            systemImage: "gauge.with.dots.needle.67percent",
            group: .live,
            order: 20,
            makeContent: { context in AnyView(StudioPerformanceView(app: context.app)) }
        ))
        registry.register(stageTab: MCStageTabDescriptor(
            id: StudioStageTabID.shield, titleKey: "studio.stage.tab.shield", systemImage: "checkmark.shield",
            group: .live, order: 30,
            makeContent: { context in AnyView(StudioShieldMatrixView(app: context.app)) }
        ))
        registry.register(stageTab: MCStageTabDescriptor(
            id: StudioStageTabID.storage, titleKey: "studio.stage.tab.storage", systemImage: "internaldrive",
            group: .health, order: 50,
            makeContent: { context in AnyView(StudioStorageView(app: context.app)) }
        ))
        registry.register(stageTab: MCStageTabDescriptor(
            id: StudioStageTabID.crashes, titleKey: "studio.stage.tab.crashes", systemImage: "exclamationmark.octagon",
            group: .health, order: 60,
            makeContent: { context in
                AnyView(StudioCrashAttributionView(bundleID: context.app.info.bundleIdentifier))
            }
        ))
        registry.register(stageTab: MCStageTabDescriptor(
            id: StudioStageTabID.configure, titleKey: "studio.stage.tab.configure", systemImage: "slider.horizontal.3",
            group: .setup, order: 70,
            makeContent: { context in AnyView(StudioConfigureTab(context: context)) }
        ))
        registry.register(stageTab: MCStageTabDescriptor(
            id: StudioStageTabID.info, titleKey: "studio.stage.tab.info", systemImage: "info.circle",
            group: .setup, order: 80,
            makeContent: { context in AnyView(StudioInfoTab(context: context)) }
        ))
    }
}
