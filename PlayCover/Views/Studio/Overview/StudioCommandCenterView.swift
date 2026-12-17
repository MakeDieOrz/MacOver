//
//  StudioCommandCenterView.swift
//  PlayCover
//
//  Command Center: system readiness hero, telemetry, running rack and module tiles.
//

import MacOverVPhone
import PlayCoverTelemetry
import SwiftUI

struct StudioCommandCenterView: View {
    @Environment(PlayCoverDependencies.self) private var dependencies
    @Environment(AppsVM.self) private var appsVM
    @Environment(StoreVM.self) private var storeVM
    @Environment(InstallVM.self) private var installVM
    @Environment(DownloadVM.self) private var downloadVM
    @Environment(AppIntegrity.self) private var integrity
    @Environment(MITMProxyCoordinator.self) private var mitm
    @Environment(AppNavigationState.self) private var navState
    @Environment(\.locale) private var locale

    let shell: StudioShellState
    let registry: MCWorkspaceModuleRegistry

    @AppStorage(StudioWorkspaceSettingsKeys.showPlannedModules) private var showPlannedModules = false
    @State private var playToolsInstalled: Bool?

    private var vphoneReport: MCHostPreflightReport? {
        dependencies.containerRuntime.preflightReport
    }

    private var readinessInput: StudioReadinessInput {
        StudioReadinessInput(
            installedApps: appsVM.apps.count,
            appsMissingPlayTools: appsVM.apps.filter { !$0.hasPlayToolsCached }.count,
            appsOverPixelBudget: appsVM.apps.filter { $0.pixelBudgetRatioCached >= 1 }.count,
            playToolsInstalled: playToolsInstalled,
            appInApplicationsFolder: !integrity.integrityOff,
            runtimePosture: runtimePosture,
            enabledSources: storeVM.sourcesList.filter(\.isEnabled).count,
            invalidSources: storeVM.sourcesList.filter { $0.isEnabled && Self.isInvalid($0.status) }.count,
            activityInProgress: installVM.inProgress || downloadVM.inProgress
        )
    }

    private var runtimePosture: MCRuntimePosture {
        guard let vphoneReport else { return .checking }
        if vphoneReport.isReady { return .catalystAndVPhoneReady }
        if vphoneReport.bundle == nil { return .catalystOnly }
        return .vphoneNeedsSetup
    }

    private static func isInvalid(_ status: SourceValidation) -> Bool {
        switch status {
        case .badjson, .badurl, .duplicate: return true
        case .checking, .valid, .empty: return false
        }
    }

    var body: some View {
        let readiness = StudioReadinessModel(input: readinessInput, locale: locale)
        ScrollView {
            VStack(alignment: .leading, spacing: MCSpacing.section) {
                StudioReadinessHero(readiness: readiness, shell: shell)
                alertsSection
                telemetrySection
                VStack(alignment: .leading, spacing: MCSpacing.medium) {
                    MCSectionHeader(
                        titleKey: "studio.overview.running.title",
                        subtitleKey: "studio.overview.running.subtitle",
                        systemImage: "play.rectangle.on.rectangle"
                    )
                    StudioRunningAppsRack(shell: shell)
                }
                modulesSection
            }
            .padding(MCSpacing.canvas)
            .frame(maxWidth: 1180, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .scrollEdgeEffectStyle(.soft, for: .top)
        .background { MCCanvasBackdrop(tone: readiness.tone == .positive ? .accent : readiness.tone) }
        .task(id: navState.isRuntimeSetupShown) {
            async let preflight: Void = dependencies.containerRuntime.refreshPreflightIfNeeded()
            async let runtime = Task.detached(priority: .utility) { (try? PlayTools.isInstalled()) ?? false }.value
            _ = await preflight
            playToolsInstalled = await runtime
        }
    }

    @ViewBuilder
    private var alertsSection: some View {
        let alerts = dependencies.telemetryStore.alerts
        if !alerts.isEmpty {
            VStack(alignment: .leading, spacing: MCSpacing.xSmall) {
                ForEach(alerts.prefix(3)) { alert in
                    HStack(spacing: MCSpacing.small) {
                        MCStatusPill(alert.code, tone: alertTone(alert.severity), compact: true)
                        Text(verbatim: alert.detail)
                            .font(MCTypography.caption)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, MCSpacing.medium)
                    .padding(.vertical, MCSpacing.xSmall)
                    .mcSurface(.raised, tone: alertTone(alert.severity), cornerRadius: MCRadius.tile)
                }
            }
        }
    }

    private func alertTone(_ severity: TelemetryHealthSeverity) -> MCTone {
        switch severity {
        case .info: return .info
        case .warning: return .caution
        case .critical: return .critical
        }
    }

    private var telemetrySection: some View {
        StudioCommandCenterTelemetrySection(
            apps: appsVM.apps,
            storeVM: storeVM,
            mitm: mitm,
            dependencies: dependencies,
            registry: registry,
            tileAction: tileAction
        ) { moduleID in
            shell.navigate(to: .module(moduleID), navState: navState)
        }
    }

    private func tileAction(for metricID: String) -> (() -> Void)? {
        switch metricID {
        case "installed", "load":
            return { shell.navigate(to: .library, navState: navState) }
        case "running":
            return {
                shell.navigate(to: .library, navState: navState)
                shell.libraryScope = StudioLibraryScope.running.rawValue
            }
        case "attention":
            return {
                shell.navigate(to: .library, navState: navState)
                shell.libraryScope = StudioLibraryScope.attention.rawValue
            }
        case "catalog":
            return { shell.navigate(to: .store(nil), navState: navState) }
        default:
            return nil
        }
    }

    private var modulesSection: some View {
        let visible = registry.modules.filter { showPlannedModules || $0.availability != .planned }
        return VStack(alignment: .leading, spacing: MCSpacing.medium) {
            MCSectionHeader(
                titleKey: "studio.overview.modules.title",
                subtitleKey: "studio.overview.modules.subtitle",
                systemImage: "square.stack.3d.up"
            )
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 220), spacing: MCSpacing.medium)],
                spacing: MCSpacing.medium
            ) {
                ForEach(visible) { module in
                    StudioModuleTile(module: module) {
                        shell.navigate(to: .module(module.id), navState: navState)
                    }
                }
            }
        }
    }
}

private struct StudioCommandCenterTelemetrySection: View {
    let apps: [PlayApp]
    let storeVM: StoreVM
    let mitm: MITMProxyCoordinator
    let dependencies: PlayCoverDependencies
    let registry: MCWorkspaceModuleRegistry
    let tileAction: (String) -> (() -> Void)?
    let openModule: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: MCSpacing.medium) {
            MCSectionHeader(titleKey: "studio.overview.telemetry.title", systemImage: "waveform.path.ecg")
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 168), spacing: MCSpacing.medium)],
                spacing: MCSpacing.medium
            ) {
                ForEach(StudioOverviewMetrics.make(
                    apps: apps,
                    storeVM: storeVM,
                    mitm: mitm,
                    telemetryStore: dependencies.telemetryStore,
                    containerRuntime: dependencies.containerRuntime
                )) { metric in
                    MCTelemetryTile(metric: metric, action: tileAction(metric.id))
                }
                ForEach(registry.modules.filter { $0.overviewMetric != nil && $0.isNavigable }) { module in
                    if let metric = module.overviewMetric?(dependencies) {
                        MCTelemetryTile(metric: metric) {
                            openModule(module.id)
                        }
                    }
                }
            }
        }
    }
}

/// Built-in Command Center metrics, computed from plain inputs.
enum StudioOverviewMetrics {
    static func make(
        apps: [PlayApp],
        storeVM: StoreVM,
        mitm: MITMProxyCoordinator,
        telemetryStore: TelemetryStore? = nil,
        containerRuntime: MCContainerRuntimeCoordinator? = nil
    ) -> [MCMetric] {
        let running = apps.filter(\.isRunning).count
        let containerApps = containerRuntime?.installedApps ?? []
        let runningContainerApps = containerApps.filter { app in
            guard let state = containerRuntime?.container(for: app)?.state else { return false }
            return state == .running || state == .booting
        }.count
        let totalInstalled = apps.count + containerApps.count
        let totalRunning = running + runningContainerApps
        let attention = apps.filter { !$0.hasPlayToolsCached || $0.pixelBudgetRatioCached >= 1 }.count
        let averageLoad = apps.isEmpty ? 0 : apps.map(\.pixelBudgetRatioCached).reduce(0, +) / Double(apps.count)
        let loadTone: MCTone = averageLoad >= 1 ? .critical : (averageLoad >= 0.75 ? .caution : .positive)
        let captured = mitm.capturedEntries.values.reduce(0) { $0 + $1.count }
        let enabledSources = storeVM.sourcesList.filter(\.isEnabled).count
        let agg = telemetryStore?.aggregateSummary() ?? TelemetryStore.AggregateSummary()
        let gpu = telemetryStore?.hostGPU ?? HostGPUMetrics()
        let firstHistory = telemetryStore?.histories.values.first ?? []
        let fpsSeries = firstHistory.map(\.fps).filter { $0 > 0 }
        let cpuSeries = firstHistory.map(\.cpuPercent)
        let fpsText = agg.averageFPS > 0 ? String(format: "%.0f", agg.averageFPS) : "—"
        let netRateText = MCTelemetryFormatter.rate(agg.rxBytesPerSec + agg.txBytesPerSec)
        return [
            MCMetric(
                id: "installed", titleKey: "studio.metric.installed", value: "\(totalInstalled)",
                captionKey: "studio.metric.installed.caption", tone: .accent, systemImage: "square.grid.2x2"
            ),
            MCMetric(
                id: "running", titleKey: "studio.metric.running", value: "\(totalRunning)",
                unit: "/\(totalInstalled)", captionKey: "studio.metric.running.caption",
                tone: totalRunning > 0 ? .positive : .neutral, systemImage: "play.circle",
                progress: totalInstalled == 0 ? 0 : Double(totalRunning) / Double(totalInstalled),
                sparkline: cpuSeries.count >= 2 ? cpuSeries : nil
            ),
            MCMetric(
                id: "fps", titleKey: "studio.metric.fps", value: fpsText,
                unit: agg.averageFPS > 0 ? "FPS" : nil,
                captionKey: "studio.telemetry.hostGPU",
                captionValue: "\(gpu.deviceUtilizationPercent)%",
                tone: agg.averageFPS > 0 ? .positive : .neutral,
                systemImage: "speedometer",
                sparkline: fpsSeries.count >= 2 ? fpsSeries : nil
            ),
            MCMetric(
                id: "shield", titleKey: "studio.metric.shield",
                value: MCTelemetryFormatter.compactCount(agg.totalShieldHits),
                captionKey: "studio.metric.shield.caption",
                captionValue: MCTelemetryFormatter.bytes(agg.totalMemoryBytes),
                tone: agg.totalShieldHits > 0 ? .accent : .neutral,
                systemImage: "shield.lefthalf.filled"
            ),
            MCMetric(
                id: "attention", titleKey: "studio.metric.attention", value: "\(attention)",
                captionKey: attention == 0 ? "studio.metric.attention.clear" : "studio.metric.attention.caption",
                tone: attention == 0 ? .positive : .caution, systemImage: "exclamationmark.triangle"
            ),
            MCMetric(
                id: "load", titleKey: "studio.metric.load", value: String(format: "%.0f", averageLoad * 100),
                unit: "%", captionKey: "studio.metric.load.caption", tone: loadTone,
                systemImage: "gauge.with.needle", progress: averageLoad
            ),
            MCMetric(
                id: "catalog", titleKey: "studio.metric.catalog", value: "\(storeVM.sourcesApps.count)",
                captionKey: "studio.metric.catalog.caption", captionValue: "\(enabledSources)",
                tone: .info, systemImage: "shippingbox"
            ),
            MCMetric(
                id: "mitm", titleKey: "studio.metric.mitm", value: "\(mitm.activePorts.count)",
                captionKey: "studio.metric.mitm.caption",
                captionValue: agg.runningCount > 0 ? netRateText : "\(captured)",
                tone: mitm.activePorts.isEmpty ? .neutral : .accent,
                systemImage: "point.3.connected.trianglepath.dotted"
            )
        ]
    }
}

struct StudioReadinessHero: View {
    @Environment(AppNavigationState.self) private var navState
    @Environment(PlayCoverDependencies.self) private var dependencies
    @Environment(\.locale) private var locale

    let readiness: StudioReadinessModel
    let shell: StudioShellState

    var body: some View {
        MCSurfaceCard(
            elevation: .floating,
            tone: readiness.tone,
            padding: MCSpacing.xLarge,
            cornerRadius: MCRadius.hero
        ) {
            VStack(alignment: .leading, spacing: MCSpacing.large) {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .center, spacing: MCSpacing.xLarge) {
                        HStack(spacing: MCSpacing.xLarge) {
                            MCReadinessRing(score: readiness.score, tone: readiness.tone)
                            headline
                        }
                        Spacer(minLength: MCSpacing.medium)
                        quickActions
                    }
                    VStack(alignment: .leading, spacing: MCSpacing.medium) {
                        HStack(spacing: MCSpacing.xLarge) {
                            MCReadinessRing(score: readiness.score, tone: readiness.tone)
                            headline
                        }
                        quickActions
                    }
                }
                MCStatusMatrix(checks: readiness.checks)
            }
        }
    }

    private var headline: some View {
        VStack(alignment: .leading, spacing: MCSpacing.xSmall) {
            Text("studio.readiness.eyebrow")
                .font(MCTypography.eyebrow)
                .textCase(.uppercase)
                .tracking(0.6)
                .foregroundStyle(.secondary)
            Text(LocalizedStringKey(readiness.headlineKey))
                .font(MCTypography.heroTitle)
                .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: MCLocalizer.format(
                "studio.readiness.summary",
                locale: locale,
                readiness.checks.count - readiness.attentionCount,
                readiness.checks.count
            ))
            .font(MCTypography.body)
            .foregroundStyle(.secondary)
            .monospacedDigit()
        }
    }

    private var quickActions: some View {
        HStack(spacing: MCSpacing.small) {
            Button {
                navState.pendingImportIPATrigger = UUID()
            } label: {
                Label("playapp.importIPA", systemImage: "plus.app")
            }
            .buttonStyle(.borderedProminent)
            if dependencies.containerRuntime.isVPhoneInstalled {
                Button {
                    navState.isInstallContainerIPASheetShown = true
                } label: {
                    Label("studio.library.installToContainer", systemImage: "shippingbox.fill")
                }
                .buttonStyle(.bordered)
            }
            Menu {
                Button("sidebar.ipaLibrary", systemImage: "arrow.down.circle") {
                    shell.navigate(to: .store(nil), navState: navState)
                }
                Button("runtime.preflight.title", systemImage: "checkmark.shield") {
                    navState.isRuntimeSetupShown = true
                }
                Button("menubar.log.copy", systemImage: "document.on.document") {
                    dependencies.log.logdata.copyToClipBoard()
                    dependencies.toastVM.showToast(
                        toastType: .notice,
                        toastDetails: NSLocalizedString("toast.logsCopied", comment: "")
                    )
                }
            } label: {
                Label("action.moreActions", systemImage: "ellipsis")
            }
            .menuIndicator(.hidden)
            .fixedSize()
        }
        .controlSize(.large)
    }
}

struct StudioModuleTile: View {
    let module: MCWorkspaceModuleDescriptor
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: MCSpacing.medium) {
                ZStack {
                    RoundedRectangle(cornerRadius: MCRadius.control, style: .continuous)
                        .fill(module.availability.tone.color.opacity(0.14))
                        .frame(width: 34, height: 34)
                    Image(systemName: module.systemImage)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(module.availability == .planned ? Color.secondary : Color.accentColor)
                }
                .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: MCSpacing.xxSmall) {
                    HStack(spacing: MCSpacing.xSmall) {
                        Text(LocalizedStringKey(module.titleKey))
                            .font(.callout.weight(.semibold))
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        MCStatusPill(module.availability.titleKey, tone: module.availability.tone, compact: true)
                    }
                    Text(LocalizedStringKey(module.subtitleKey))
                        .font(MCTypography.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(MCSpacing.medium)
            .frame(maxWidth: .infinity, minHeight: 78, alignment: .topLeading)
            .mcSurface(isHovered && module.isNavigable ? .floating : .raised, cornerRadius: MCRadius.tile)
            .opacity(module.isNavigable ? 1 : 0.78)
            .contentShape(RoundedRectangle(cornerRadius: MCRadius.tile, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(!module.isNavigable)
        .onHover { hovering in
            withAnimation(.snappy(duration: 0.14)) { isHovered = hovering }
        }
        .accessibilityElement(children: .combine)
    }
}
