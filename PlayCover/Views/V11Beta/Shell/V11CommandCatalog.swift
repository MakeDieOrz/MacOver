//
//  V11CommandCatalog.swift
//  PlayCover
//
//  Built-in ⌘K command sources: destinations, apps and global actions.
//

import SwiftUI

enum V11CoreCommands: MCWorkspaceModuleProvider {
    static func register(into registry: MCWorkspaceModuleRegistry) {
        registry.register(commandSource: MCCommandSourceDescriptor(id: "core.navigation", order: 10) { context in
            navigationCommands(context)
        })
        registry.register(commandSource: MCCommandSourceDescriptor(id: "core.apps", order: 20) { context in
            appCommands(context)
        })
        registry.register(commandSource: MCCommandSourceDescriptor(id: "core.actions", order: 30) { context in
            actionCommands(context)
        })
    }

    private static func localized(_ key: String, locale: Locale) -> String {
        MCLocalizer.localized(key, locale: locale)
    }

    static func navigationCommands(_ context: MCCommandContext) -> [MCCommand] {
        let locale = context.locale
        let goTo = localized("v11.command.goTo", locale: locale)
        var commands = [
            MCCommand(
                id: "nav.overview", title: String(format: goTo, localized("v11.sidebar.overview", locale: locale)),
                systemImage: "gauge.with.dots.needle.67percent", group: .navigation,
                keywords: ["overview", "dashboard", "home"], shortcut: "⌘⌥1"
            ) { context.navigate(.overview) },
            MCCommand(
                id: "nav.library", title: String(format: goTo, localized("sidebar.appLibrary", locale: locale)),
                systemImage: "square.grid.2x2", group: .navigation, keywords: ["apps", "library"], shortcut: "⌘⌥2"
            ) { context.navigate(.library) },
            MCCommand(
                id: "nav.store", title: String(format: goTo, localized("sidebar.ipaLibrary", locale: locale)),
                systemImage: "arrow.down.circle", group: .navigation, keywords: ["store", "ipa", "sources"],
                shortcut: "⌘⌥3"
            ) { context.navigate(.store(nil)) }
        ]
        commands += context.modules.map { module in
            MCCommand(
                id: "nav.module.\(module.id)",
                title: String(format: goTo, localized(module.titleKey, locale: locale)),
                subtitle: localized(module.subtitleKey, locale: locale),
                systemImage: module.systemImage,
                group: .modules,
                keywords: [module.id]
            ) { context.navigate(.module(module.id)) }
        }
        return commands
    }

    static func appCommands(_ context: MCCommandContext) -> [MCCommand] {
        let locale = context.locale
        return context.dependencies.appsVM.apps.flatMap { app -> [MCCommand] in
            let bundleID = app.info.bundleIdentifier
            let toggleKey = app.isRunning ? "v11.command.quitApp" : "v11.command.launchApp"
            return [
                MCCommand(
                    id: "app.open.\(bundleID)",
                    title: MCLocalizer.format("v11.command.openApp", locale: locale, app.name),
                    subtitle: bundleID, systemImage: "slider.horizontal.3", group: .apps,
                    keywords: [bundleID, "configure", "stage"]
                ) { context.openApp(app) },
                MCCommand(
                    id: "app.run.\(bundleID)",
                    title: MCLocalizer.format(toggleKey, locale: locale, app.name),
                    subtitle: bundleID, systemImage: app.isRunning ? "stop.fill" : "play.fill", group: .apps,
                    keywords: [bundleID, "run", "start", "stop"]
                ) {
                    Task {
                        if app.isRunning {
                            await app.terminate()
                        } else if !app.isBusy {
                            await app.launch()
                        }
                    }
                },
                MCCommand(
                    id: "app.safe.\(bundleID)",
                    title: MCLocalizer.format("v11.command.safeMode", locale: locale, app.name),
                    subtitle: bundleID, systemImage: "shield.lefthalf.filled", group: .apps,
                    keywords: [bundleID, "safe"]
                ) {
                    Task {
                        if app.isRunning {
                            await app.restart(safeModeOneShot: true)
                        } else if !app.isBusy {
                            await app.launch(safeModeOneShot: true)
                        }
                    }
                }
            ]
        }
    }

    static func actionCommands(_ context: MCCommandContext) -> [MCCommand] {
        let deps = context.dependencies
        let navState = context.navState
        let locale = context.locale
        let paused = deps.telemetryStore.isStreamingPaused
        var commands: [MCCommand] = [
            MCCommand(
                id: "action.import", title: localized("playapp.importIPA", locale: locale), systemImage: "plus.app",
                keywords: ["install", "ipa", "add"], shortcut: "⌘O"
            ) { navState.pendingImportIPATrigger = UUID() }
        ]
        if navState.isDrawerAvailable {
            commands.append(
                MCCommand(
                    id: "action.drawer", title: localized("v11.drawer.toggle", locale: locale),
                    systemImage: "sidebar.right",
                    keywords: ["inspector", "drawer"], shortcut: "⌘I"
                ) { navState.showInspector.toggle() }
            )
        }
        commands.append(contentsOf: [
            MCCommand(
                id: "action.signing", title: localized("menubar.configSigning", locale: locale),
                systemImage: "signature",
                keywords: ["sip", "amfi", "signing"]
            ) { navState.isSigningSetupShown = true },
            MCCommand(
                id: "action.mcp",
                title: localized(
                    deps.mcpCoordinator.isRunning ? "v11.command.mcpStop" : "v11.command.mcpStart",
                    locale: locale
                ),
                systemImage: "server.rack", keywords: ["mcp", "agent", "ai"]
            ) { deps.mcpCoordinator.setEnabled(!deps.mcpCoordinator.isRunning) },
            MCCommand(
                id: "action.clearAllMITM",
                title: localized("v11.command.clearCaptures", locale: locale),
                systemImage: "trash.slash", keywords: ["mitm", "network", "traffic", "clear"]
            ) {
                for bundleID in Array(deps.mitmCoordinator.capturedEntries.keys) {
                    deps.mitmCoordinator.clearCaptures(for: bundleID)
                }
            },
            MCCommand(
                id: "action.clearMCPAudit",
                title: localized("v11.command.clearMCPAudit", locale: locale),
                systemImage: "eraser", keywords: ["mcp", "audit", "clear"]
            ) { deps.mcpCoordinator.clearRecentToolCalls() },
            MCCommand(
                id: "action.telemetry",
                title: localized(
                    paused ? "v11.command.telemetryResume" : "v11.command.telemetryPause",
                    locale: locale
                ),
                systemImage: paused ? "play.circle" : "pause.circle", keywords: ["telemetry", "stream", "monitor"]
            ) { deps.telemetryStore.isStreamingPaused.toggle() },
            MCCommand(
                id: "action.logs", title: localized("menubar.log.copy", locale: locale),
                systemImage: "document.on.document",
                keywords: ["log", "diagnostics"], shortcut: "⌘⌥L"
            ) {
                deps.log.logdata.copyToClipBoard()
                deps.toastVM.showToast(toastType: .notice, toastDetails: localized("toast.logsCopied", locale: locale))
            },
            MCCommand(
                id: "action.classic", title: localized("uiMode.switchToClassic", locale: locale),
                systemImage: "rectangle.2.swap",
                keywords: ["classic", "interface", "1.0"], shortcut: "⌃⌘U"
            ) { deps.uiPreferences.toggleMode() },
            MCCommand(
                id: "action.settings", title: localized("v11.rail.settings", locale: locale), systemImage: "gearshape",
                keywords: ["preferences", "settings"], shortcut: "⌘,"
            ) { context.openSettings() }
        ])
        return commands
    }
}
