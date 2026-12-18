//
//  StudioLiveDockContent.swift
//  PlayCover
//
//  Live Dock host, built-in dock items (running sessions, activity, MCP, MITM) and the
//  expandable mini console.
//

import PlayCoverTelemetry
import SwiftUI

enum StudioWorkspaceSettingsKeys {
    static let showPlannedModules = "StudioShowPlannedModules"
    static let hideDockWhenIdle = "StudioDockHideWhenIdle"
}

struct StudioLiveDockHost: View {
    @Environment(PlayCoverDependencies.self) private var dependencies
    @Environment(AppNavigationState.self) private var navState

    @Bindable var shell: StudioShellState
    let items: [MCDockItemDescriptor]
    let isCompact: Bool

    @AppStorage(StudioWorkspaceSettingsKeys.hideDockWhenIdle) private var hideWhenIdle = false

    var body: some View {
        if items.isEmpty && hideWhenIdle {
            EmptyView()
        } else {
            MCLiveDock(
                isIdle: items.isEmpty,
                idleMessageKey: "studio.dock.idle",
                isExpanded: $shell.isDockExpanded
            ) {
                ForEach(items) { item in
                    item.makeContent(context)
                }
            } console: {
                StudioDockConsole()
            }
        }
    }

    private var context: MCDockContext {
        let shell = shell
        let navState = navState
        return MCDockContext(
            dependencies: dependencies,
            isCompact: isCompact,
            openApp: { shell.openWorkbench(for: $0, tabID: ConfigPane.overview.rawValue, navState: navState) },
            navigate: { shell.navigate(to: $0, navState: navState) }
        )
    }
}

enum StudioCoreDockItems: MCWorkspaceModuleProvider {
    static func register(into registry: MCWorkspaceModuleRegistry) {
        registry.register(dockItem: MCDockItemDescriptor(
            id: "core.running",
            order: 10,
            isVisible: { deps in deps.appsVM.apps.contains { $0.isRunning || $0.isBusy } },
            makeContent: { context in AnyView(StudioRunningDockChips(context: context)) }
        ))
        registry.register(dockItem: MCDockItemDescriptor(
            id: "core.containers",
            order: 15,
            isVisible: { deps in deps.containerRuntime.runningContainerCount > 0 },
            makeContent: { context in
                AnyView(Button {
                    context.navigate(.module(MCContainerRuntimeModule.moduleID))
                } label: {
                    MCDockChip(tone: .positive) {
                        Image(systemName: "shippingbox.fill")
                        Text(verbatim: "\(context.dependencies.containerRuntime.runningContainerCount)")
                            .font(MCTypography.captionMono)
                        if !context.isCompact {
                            Text("studio.dock.containers")
                        }
                    }
                }
                .buttonStyle(.plain))
            }
        ))
        registry.register(dockItem: MCDockItemDescriptor(
            id: "core.activity",
            order: 20,
            isVisible: { deps in deps.installVM.inProgress || deps.downloadVM.inProgress },
            makeContent: { context in AnyView(StudioActivityDockChip(isCompact: context.isCompact)) }
        ))
        registry.register(dockItem: MCDockItemDescriptor(
            id: "core.mcp",
            order: 30,
            isVisible: { deps in deps.mcpCoordinator.isRunning },
            makeContent: { context in AnyView(StudioMCPDockChip(context: context)) }
        ))
        registry.register(dockItem: MCDockItemDescriptor(
            id: "core.mitm",
            order: 40,
            isVisible: { deps in !deps.mitmCoordinator.activePorts.isEmpty },
            makeContent: { context in
                AnyView(Button {
                    context.navigate(.module("network.workbench"))
                } label: {
                    MCDockChip(tone: .accent) {
                        Image(systemName: "point.3.connected.trianglepath.dotted")
                        Text(verbatim: "\(context.dependencies.mitmCoordinator.activePorts.count)")
                            .font(MCTypography.captionMono)
                        if !context.isCompact {
                            Text("studio.dock.mitm")
                        }
                    }
                }
                .buttonStyle(.plain))
            }
        ))
    }
}

private struct StudioRunningDockChips: View {
    let context: MCDockContext

    private var runningApps: [PlayApp] {
        context.dependencies.appsVM.apps.filter { $0.isRunning || $0.isBusy }
    }

    var body: some View {
        ForEach(runningApps) { app in
            StudioRunningDockChip(app: app, context: context)
        }
    }
}

private struct StudioRunningDockChip: View {
    var app: PlayApp
    let context: MCDockContext

    private var snapshot: AppTelemetrySnapshot? {
        context.dependencies.telemetryStore.channel(for: app.info.bundleIdentifier).snapshot
    }

    private var metricText: String? {
        guard let snapshot else { return nil }
        if let fps = snapshot.tier1?.presentedFps, fps > 0 {
            return String(format: "%.0f fps", fps)
        }
        if let cpu = snapshot.tier0?.cpuPercent {
            return String(format: "%.0f%%", cpu)
        }
        return nil
    }

    var body: some View {
        MCDockChip(tone: app.isRunning ? .positive : .accent) {
            Button {
                context.openApp(app)
            } label: {
                HStack(spacing: MCSpacing.xSmall) {
                    AppIconView(app: app, size: 18, cornerRadius: 4)
                    if !context.isCompact {
                        Text(app.name)
                            .frame(maxWidth: 110, alignment: .leading)
                    }
                    if app.isBusy {
                        ProgressView().controlSize(.mini)
                    } else if let metricText {
                        Text(verbatim: metricText)
                            .font(MCTypography.captionMono)
                            .foregroundStyle(.secondary)
                    }
                    sparkline
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(app.name))
            Button {
                Task { await app.terminate() }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .disabled(app.isTerminating)
            .help("action.quit")
            .accessibilityLabel(Text("action.quit"))
        }
        .contextMenu { menu }
    }

    @ViewBuilder
    private var sparkline: some View {
        if !context.isCompact {
            let history = context.dependencies.telemetryStore.channel(for: app.info.bundleIdentifier).history
            let series = history.suffix(16).map { $0.fps > 0 ? $0.fps : $0.cpuPercent }
            if series.count >= 2 {
                MCSparkline(values: Array(series), tone: .positive)
                    .frame(width: 34, height: 14)
            }
        }
    }

    @ViewBuilder
    private var menu: some View {
        if app.isRunning {
            Button("action.bringToFront", systemImage: "arrow.up.forward.app") {
                _ = app.activateRunningApplication()
            }
            Button("action.restart", systemImage: "arrow.clockwise") {
                Task { await app.restart() }
            }
        }
        Button("action.configure", systemImage: "slider.horizontal.3") { context.openApp(app) }
        Divider()
        Button("action.quit", systemImage: "stop.fill", role: .destructive) {
            Task { await app.terminate() }
        }
    }
}

private struct StudioActivityDockChip: View {
    @Environment(InstallVM.self) private var installVM
    @Environment(DownloadVM.self) private var downloadVM
    @Environment(\.locale) private var locale

    let isCompact: Bool

    var body: some View {
        let progress = installVM.inProgress ? installVM.progress : downloadVM.progress
        let label = installVM.inProgress
            ? MCLocalizer.localized(installVM.status.rawValue, locale: locale)
            : MCLocalizer.localized(downloadVM.status.rawValue, locale: locale)
        MCDockChip(tone: .accent) {
            ProgressView(value: min(max(progress, 0), 1))
                .progressViewStyle(.circular)
                .controlSize(.mini)
            if !isCompact {
                Text(verbatim: label)
                    .frame(maxWidth: 140, alignment: .leading)
            }
            Text(verbatim: "\(Int((min(max(progress, 0), 1) * 100).rounded()))%")
                .font(MCTypography.captionMono)
        }
        .accessibilityLabel(Text("activity.title"))
    }
}

private struct StudioMCPDockChip: View {
    let context: MCDockContext

    var body: some View {
        let coordinator = context.dependencies.mcpCoordinator
        Button {
            context.navigate(.module("mcp.server"))
        } label: {
            MCDockChip(tone: .info) {
                chipContent(coordinator)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("studio.module.mcp_server.title"))
    }

    @ViewBuilder
    private func chipContent(_ coordinator: MCPHostCoordinator) -> some View {
        Image(systemName: "server.rack")
        if !context.isCompact {
            Text(verbatim: "MCP")
        }
        if let port = coordinator.daemonPort {
            Text(verbatim: ":\(port)")
                .font(MCTypography.captionMono)
                .foregroundStyle(.secondary)
        }
        if !coordinator.connectedBridgeBundleIDs.isEmpty {
            Text(verbatim: "·\(coordinator.connectedBridgeBundleIDs.count)")
                .font(MCTypography.captionMono)
        }
    }
}

/// Expanded dock: fleet-level live telemetry tiles.
struct StudioDockConsole: View {
    @Environment(PlayCoverDependencies.self) private var dependencies

    var body: some View {
        let store = dependencies.telemetryStore
        let summary = store.aggregateSummary()
        let history = store.histories.values.max(by: { $0.count < $1.count }) ?? []
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: MCSpacing.small)], spacing: MCSpacing.small) {
            MCTelemetryTile(metric: MCMetric(
                id: "dock.fps", titleKey: "studio.metric.fps",
                value: summary.averageFPS > 0 ? String(format: "%.0f", summary.averageFPS) : "—",
                unit: summary.averageFPS > 0 ? "FPS" : nil, tone: .positive, systemImage: "speedometer",
                sparkline: history.map(\.fps).filter { $0 > 0 }.suffix(40).map { $0 }
            ))
            MCTelemetryTile(metric: MCMetric(
                id: "dock.cpu", titleKey: "studio.telemetry.cpu",
                value: String(format: "%.0f", summary.totalGuestCPUPercent), unit: "%",
                tone: .accent, systemImage: "cpu", sparkline: history.map(\.cpuPercent).suffix(40).map { $0 }
            ))
            MCTelemetryTile(metric: MCMetric(
                id: "dock.memory", titleKey: "studio.telemetry.memory",
                value: MCTelemetryFormatter.bytes(summary.totalMemoryBytes), tone: .info, systemImage: "memorychip",
                sparkline: history.map(\.memoryMB).suffix(40).map { $0 }
            ))
            MCTelemetryTile(metric: MCMetric(
                id: "dock.net", titleKey: "studio.network.metric.throughput",
                value: MCTelemetryFormatter.rate(summary.rxBytesPerSec + summary.txBytesPerSec),
                tone: .info, systemImage: "arrow.up.arrow.down.circle",
                sparkline: history.map { Double($0.rxBytesPerSec + $0.txBytesPerSec) }.suffix(40).map { $0 }
            ))
        }
        .frame(maxHeight: 130)
    }
}
