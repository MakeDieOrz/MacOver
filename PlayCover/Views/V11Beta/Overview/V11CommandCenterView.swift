//
//  V11CommandCenterView.swift
//  PlayCover
//
//  Command Center: system readiness hero, telemetry, running rack and module tiles.
//

import PlayCoverSandbox
import PlayCoverTelemetry
import SwiftUI

struct V11CommandCenterView: View {
    @Environment(PlayCoverDependencies.self) private var dependencies
    @Environment(AppsVM.self) private var appsVM
    @Environment(StoreVM.self) private var storeVM
    @Environment(InstallVM.self) private var installVM
    @Environment(DownloadVM.self) private var downloadVM
    @Environment(AppIntegrity.self) private var integrity
    @Environment(MITMProxyCoordinator.self) private var mitm
    @Environment(AppNavigationState.self) private var navState
    @Environment(\.locale) private var locale

    let shell: V11ShellState
    let registry: MCWorkspaceModuleRegistry

    @AppStorage(V11BetaSettingsKeys.showPlannedModules) private var showPlannedModules = true
    @State private var signingStatus: PrivilegePreFlightStatus?
    @State private var playToolsInstalled: Bool?

    private var readinessInput: V11ReadinessInput {
        V11ReadinessInput(
            installedApps: appsVM.apps.count,
            appsMissingPlayTools: appsVM.apps.filter { !$0.hasPlayToolsCached }.count,
            appsOverPixelBudget: appsVM.apps.filter { $0.pixelBudgetRatioCached >= 1 }.count,
            playToolsInstalled: playToolsInstalled,
            appInApplicationsFolder: !integrity.integrityOff,
            signing: signingPosture,
            enabledSources: storeVM.sourcesList.filter(\.isEnabled).count,
            invalidSources: storeVM.sourcesList.filter { $0.isEnabled && Self.isInvalid($0.status) }.count,
            activityInProgress: installVM.inProgress || downloadVM.inProgress
        )
    }

    private var signingPosture: V11SigningPosture {
        guard let signingStatus else { return .checking }
        if signingStatus.sipDisabled && signingStatus.amfiDisabledInRunningOS { return .native }
        if signingStatus.sipDisabled && signingStatus.amfiDisabledInNVRAM { return .rebootPending }
        return .playChain
    }

    private static func isInvalid(_ status: SourceValidation) -> Bool {
        switch status {
        case .badjson, .badurl, .duplicate: return true
        case .checking, .valid, .empty: return false
        }
    }

    var body: some View {
        let readiness = V11ReadinessModel(input: readinessInput, locale: locale)
        ScrollView {
            VStack(alignment: .leading, spacing: MCSpacing.section) {
                V11ReadinessHero(readiness: readiness, shell: shell)
                alertsSection
                telemetrySection
                VStack(alignment: .leading, spacing: MCSpacing.medium) {
                    MCSectionHeader(
                        titleKey: "v11.overview.running.title",
                        subtitleKey: "v11.overview.running.subtitle",
                        systemImage: "play.rectangle.on.rectangle"
                    )
                    V11RunningAppsRack(shell: shell)
                }
                modulesSection
            }
            .padding(MCSpacing.canvas)
            .frame(maxWidth: 1180, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .scrollEdgeEffectStyle(.soft, for: .top)
        .background { MCCanvasBackdrop(tone: readiness.tone == .positive ? .accent : readiness.tone) }
        .task(id: navState.isSigningSetupShown) {
            async let signing = Task.detached(priority: .utility) { SystemConfig.preFlightStatus() }.value
            async let runtime = Task.detached(priority: .utility) { (try? PlayTools.isInstalled()) ?? false }.value
            signingStatus = await signing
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
        VStack(alignment: .leading, spacing: MCSpacing.medium) {
            MCSectionHeader(titleKey: "v11.overview.telemetry.title", systemImage: "waveform.path.ecg")
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 168), spacing: MCSpacing.medium)],
                spacing: MCSpacing.medium
            ) {
                ForEach(V11OverviewMetrics.make(
                    apps: appsVM.apps,
                    storeVM: storeVM,
                    mitm: mitm,
                    telemetryStore: dependencies.telemetryStore
                )) { metric in
                    MCTelemetryTile(metric: metric, action: tileAction(for: metric.id))
                }
                ForEach(registry.modules.filter { $0.overviewMetric != nil && $0.isNavigable }) { module in
                    if let metric = module.overviewMetric?(dependencies) {
                        MCTelemetryTile(metric: metric) {
                            shell.navigate(to: .module(module.id), navState: navState)
                        }
                    }
                }
            }
        }
    }

    private func tileAction(for metricID: String) -> (() -> Void)? {
        switch metricID {
        case "installed", "load":
            return { shell.navigate(to: .library, navState: navState) }
        case "running":
            return {
                shell.navigate(to: .library, navState: navState)
                shell.libraryScope = V11LibraryScope.running.rawValue
            }
        case "attention":
            return {
                shell.navigate(to: .library, navState: navState)
                shell.libraryScope = V11LibraryScope.attention.rawValue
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
                titleKey: "v11.overview.modules.title",
                subtitleKey: "v11.overview.modules.subtitle",
                systemImage: "square.stack.3d.up"
            )
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 220), spacing: MCSpacing.medium)],
                spacing: MCSpacing.medium
            ) {
                ForEach(visible) { module in
                    V11ModuleTile(module: module) {
                        shell.navigate(to: .module(module.id), navState: navState)
                    }
                }
            }
        }
    }
}

/// Built-in Command Center metrics, computed from plain inputs.
enum V11OverviewMetrics {
    static func make(
        apps: [PlayApp],
        storeVM: StoreVM,
        mitm: MITMProxyCoordinator,
        telemetryStore: TelemetryStore? = nil
    ) -> [MCMetric] {
        let running = apps.filter(\.isRunning).count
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
                id: "installed", titleKey: "v11.metric.installed", value: "\(apps.count)",
                captionKey: "v11.metric.installed.caption", tone: .accent, systemImage: "square.grid.2x2"
            ),
            MCMetric(
                id: "running", titleKey: "v11.metric.running", value: "\(running)",
                unit: "/\(apps.count)", captionKey: "v11.metric.running.caption",
                tone: running > 0 ? .positive : .neutral, systemImage: "play.circle",
                progress: apps.isEmpty ? 0 : Double(running) / Double(apps.count),
                sparkline: cpuSeries.count >= 2 ? cpuSeries : nil
            ),
            MCMetric(
                id: "fps", titleKey: "v11.metric.fps", value: fpsText,
                unit: agg.averageFPS > 0 ? "FPS" : nil,
                captionKey: "v11.telemetry.hostGPU",
                captionValue: "\(gpu.deviceUtilizationPercent)%",
                tone: agg.averageFPS > 0 ? .positive : .neutral,
                systemImage: "speedometer",
                sparkline: fpsSeries.count >= 2 ? fpsSeries : nil
            ),
            MCMetric(
                id: "shield", titleKey: "v11.metric.shield",
                value: MCTelemetryFormatter.compactCount(agg.totalShieldHits),
                captionKey: "v11.metric.shield.caption",
                captionValue: MCTelemetryFormatter.bytes(agg.totalMemoryBytes),
                tone: agg.totalShieldHits > 0 ? .accent : .neutral,
                systemImage: "shield.lefthalf.filled"
            ),
            MCMetric(
                id: "attention", titleKey: "v11.metric.attention", value: "\(attention)",
                captionKey: attention == 0 ? "v11.metric.attention.clear" : "v11.metric.attention.caption",
                tone: attention == 0 ? .positive : .caution, systemImage: "exclamationmark.triangle"
            ),
            MCMetric(
                id: "load", titleKey: "v11.metric.load", value: String(format: "%.0f", averageLoad * 100),
                unit: "%", captionKey: "v11.metric.load.caption", tone: loadTone,
                systemImage: "gauge.with.needle", progress: averageLoad
            ),
            MCMetric(
                id: "catalog", titleKey: "v11.metric.catalog", value: "\(storeVM.sourcesApps.count)",
                captionKey: "v11.metric.catalog.caption", captionValue: "\(enabledSources)",
                tone: .info, systemImage: "shippingbox"
            ),
            MCMetric(
                id: "mitm", titleKey: "v11.metric.mitm", value: "\(mitm.activePorts.count)",
                captionKey: "v11.metric.mitm.caption",
                captionValue: agg.runningCount > 0 ? netRateText : "\(captured)",
                tone: mitm.activePorts.isEmpty ? .neutral : .accent,
                systemImage: "point.3.connected.trianglepath.dotted"
            )
        ]
    }
}

struct V11ReadinessHero: View {
    @Environment(AppNavigationState.self) private var navState
    @Environment(PlayCoverDependencies.self) private var dependencies
    @Environment(\.locale) private var locale

    let readiness: V11ReadinessModel
    let shell: V11ShellState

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
            Text("v11.readiness.eyebrow")
                .font(MCTypography.eyebrow)
                .textCase(.uppercase)
                .tracking(0.6)
                .foregroundStyle(.secondary)
            Text(LocalizedStringKey(readiness.headlineKey))
                .font(MCTypography.heroTitle)
                .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: MCLocalizer.format(
                "v11.readiness.summary",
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
            Menu {
                Button("sidebar.ipaLibrary", systemImage: "arrow.down.circle") {
                    shell.navigate(to: .store(nil), navState: navState)
                }
                Button("menubar.configSigning", systemImage: "signature") {
                    navState.isSigningSetupShown = true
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

struct V11ModuleTile: View {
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
