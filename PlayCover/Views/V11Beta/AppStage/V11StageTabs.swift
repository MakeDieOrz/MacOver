//
//  V11StageTabs.swift
//  PlayCover
//
//  Built-in App Stage tabs. Every tab is native 1.1 UI bound to the shared `AppSettings` /
//  `PlayApp` models; nothing here embeds a Classic configuration pane.
//

import SwiftUI

enum V11CoreStageTabs: MCWorkspaceModuleProvider {
    static func register(into registry: MCWorkspaceModuleRegistry) {
        registry.register(stageTab: MCStageTabDescriptor(
            id: V11StageTabID.run, titleKey: "v11.stage.tab.run", systemImage: "play.rectangle",
            group: .live, order: 10,
            makeContent: { context in AnyView(V11RunConsoleTab(context: context)) }
        ))
        registry.register(stageTab: MCStageTabDescriptor(
            id: V11StageTabID.network, titleKey: "v11.stage.tab.network",
            systemImage: "network.badge.shield.half.filled", group: .live, order: 40,
            makeContent: { context in AnyView(V11StageNetworkTab(context: context)) }
        ))
        registry.register(stageTab: MCStageTabDescriptor(
            id: V11StageTabID.performance,
            titleKey: "v11.stage.tab.performance",
            systemImage: "gauge.with.dots.needle.67percent",
            group: .live,
            order: 20,
            makeContent: { context in AnyView(V11PerformanceView(app: context.app)) }
        ))
        registry.register(stageTab: MCStageTabDescriptor(
            id: V11StageTabID.shield, titleKey: "v11.stage.tab.shield", systemImage: "checkmark.shield",
            group: .live, order: 30,
            makeContent: { context in AnyView(V11ShieldMatrixView(app: context.app)) }
        ))
        registry.register(stageTab: MCStageTabDescriptor(
            id: V11StageTabID.storage, titleKey: "v11.stage.tab.storage", systemImage: "internaldrive",
            group: .health, order: 50,
            makeContent: { context in AnyView(V11StorageView(app: context.app)) }
        ))
        registry.register(stageTab: MCStageTabDescriptor(
            id: V11StageTabID.crashes, titleKey: "v11.stage.tab.crashes", systemImage: "exclamationmark.octagon",
            group: .health, order: 60,
            makeContent: { context in
                AnyView(V11CrashAttributionView(bundleID: context.app.info.bundleIdentifier))
            }
        ))
        registry.register(stageTab: MCStageTabDescriptor(
            id: V11StageTabID.configure, titleKey: "v11.stage.tab.configure", systemImage: "slider.horizontal.3",
            group: .setup, order: 70,
            makeContent: { context in AnyView(V11ConfigureTab(context: context)) }
        ))
        registry.register(stageTab: MCStageTabDescriptor(
            id: V11StageTabID.info, titleKey: "v11.stage.tab.info", systemImage: "info.circle",
            group: .setup, order: 80,
            makeContent: { context in AnyView(V11InfoTab(context: context)) }
        ))
    }
}
