//
//  V11NetworkStudioView.swift
//  PlayCover
//
//  Network Workbench: Surge / Proxyman-style studio with session sources, live traffic,
//  and per-app rules, certificates and proxy configuration in one canvas.
//

import PlayCoverNetwork
import PlayCoverTelemetry
import SwiftUI

enum V11NetworkStudioPane: String, CaseIterable, Hashable {
    case traffic
    case rules
    case rewrites
    case certificates
    case proxy

    var titleKey: String { "v11.network.pane.\(rawValue)" }

    var systemImage: String {
        switch self {
        case .traffic: return "list.bullet.rectangle"
        case .rules: return "line.3.horizontal.decrease.circle"
        case .rewrites: return "wand.and.stars"
        case .certificates: return "checkmark.seal"
        case .proxy: return "arrow.triangle.branch"
        }
    }
}

struct V11NetworkStudioView: View {
    @Environment(PlayCoverDependencies.self) private var dependencies
    @Environment(AppsVM.self) private var appsVM
    @Environment(MITMProxyCoordinator.self) private var mitm

    let context: MCWorkspaceModuleContext

    @State private var sourceBundleID: String?
    @State private var pane: V11NetworkStudioPane = .traffic

    private var sourceApp: PlayApp? {
        guard let sourceBundleID else { return nil }
        return appsVM.apps.first { $0.info.bundleIdentifier == sourceBundleID }
    }

    private var sortedApps: [PlayApp] {
        appsVM.apps.sorted { lhs, rhs in
            let lhsID = lhs.info.bundleIdentifier
            let rhsID = rhs.info.bundleIdentifier
            let lhsLive = mitm.activePorts[lhsID] != nil
                || dependencies.telemetryStore.snapshots[lhsID] != nil
                || !mitm.entries(for: lhsID).isEmpty
            let rhsLive = mitm.activePorts[rhsID] != nil
                || dependencies.telemetryStore.snapshots[rhsID] != nil
                || !mitm.entries(for: rhsID).isEmpty
            if lhsLive != rhsLive { return lhsLive }
            return lhs.sortName < rhs.sortName
        }
    }

    private var entries: [MITMCaptureEntry] {
        if let sourceBundleID { return mitm.entries(for: sourceBundleID).reversed() }
        return mitm.capturedEntries.values.flatMap { $0 }.sorted { $0.timestamp > $1.timestamp }
    }

    var body: some View {
        GeometryReader { proxy in
            let isCompact = proxy.size.width < 900
            VStack(spacing: 0) {
                summaryStrip
                    .padding(.horizontal, MCSpacing.large)
                    .padding(.vertical, MCSpacing.small)
                Divider().opacity(0.5)
                HStack(spacing: 0) {
                    if !isCompact {
                        sourceList.frame(width: 210)
                        Divider().opacity(0.5)
                    }
                    VStack(spacing: 0) {
                        paneBar(isCompact: isCompact)
                        Divider().opacity(0.5)
                        paneContent(isCompact: isCompact)
                    }
                }
            }
        }
        .background { MCCanvasBackdrop(tone: .positive) }
        .accessibilityIdentifier("studio.network")
    }

    private var summaryStrip: some View {
        let networks = dependencies.telemetryStore.snapshots.values.compactMap(\.network)
        let rate = networks.reduce(0 as UInt64) { $0 + $1.rxBytesPerSec + $1.txBytesPerSec }
        let connections = networks.reduce(0) { $0 + $1.counters.activeConnections }
        let blocked = networks.reduce(0 as UInt64) {
            $0 + $1.counters.blockedCount + $1.counters.mock200Count + $1.inprocUrlBlocked + $1.inprocDnsBlocked
        }
        let captured = mitm.capturedEntries.values.reduce(0) { $0 + $1.count }
        let mutated = mitm.capturedEntries.values.reduce(0) { total, rows in
            total + rows.filter { !$0.appliedMutations.isEmpty || $0.disposition == .mocked }.count
        }
        let activeSessions = Set(mitm.activePorts.keys)
            .union(dependencies.telemetryStore.snapshots.keys)
            .count
        return HStack(spacing: MCSpacing.large) {
            V11MetricCell(titleKey: "v11.network.metric.sessions", value: "\(activeSessions)")
            V11MetricCell(titleKey: "v11.network.metric.connections", value: "\(connections)")
            V11MetricCell(titleKey: "v11.network.metric.throughput", value: MCTelemetryFormatter.rate(rate))
            V11MetricCell(titleKey: "v11.network.metric.captured", value: "\(captured)")
            V11MetricCell(titleKey: "v11.network.metric.blocked", value: MCTelemetryFormatter.compactCount(blocked))
            V11MetricCell(titleKey: "v11.network.metric.rewritten", value: "\(mutated)")
        }
    }

    private var sourceList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: MCSpacing.xxSmall) {
                sourceRow(title: Text("v11.network.allSessions"), icon: AnyView(Image(systemName: "tray.full")),
                          isSelected: sourceBundleID == nil, badge: nil) {
                    sourceBundleID = nil
                    pane = .traffic
                }
                Divider().padding(.vertical, MCSpacing.xxSmall)
                ForEach(sortedApps) { app in
                    let bundleID = app.info.bundleIdentifier
                    let mitmPort = mitm.activePorts[bundleID]
                    let isDirectLive = dependencies.telemetryStore.snapshots[bundleID] != nil
                        || !mitm.entries(for: bundleID).isEmpty
                    let badge = mitmPort.map { ":\($0)" } ?? (isDirectLive ? "DIRECT" : nil)
                    let badgeTone: MCTone = mitmPort != nil ? .positive : .info
                    sourceRow(
                        title: Text(app.name),
                        icon: AnyView(AppIconView(app: app, size: 18, cornerRadius: 4)),
                        isSelected: sourceBundleID == bundleID,
                        badge: badge,
                        badgeTone: badgeTone
                    ) {
                        sourceBundleID = bundleID
                    }
                }
            }
            .padding(MCSpacing.small)
        }
    }

    private func sourceRow(
        title: Text,
        icon: AnyView,
        isSelected: Bool,
        badge: String?,
        badgeTone: MCTone = .positive,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: MCSpacing.small) {
                icon
                title.font(.callout).lineLimit(1)
                Spacer(minLength: 0)
                if let badge {
                    Text(verbatim: badge)
                        .font(MCTypography.captionMono)
                        .foregroundStyle(badgeTone.color)
                }
            }
            .padding(.horizontal, MCSpacing.small)
            .padding(.vertical, MCSpacing.xSmall)
            .background(
                RoundedRectangle(cornerRadius: MCRadius.control, style: .continuous)
                    .fill(isSelected ? Color.accentColor.opacity(0.14) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }

    private func paneBar(isCompact: Bool) -> some View {
        HStack(spacing: MCSpacing.small) {
            if isCompact {
                Picker("v11.network.source", selection: $sourceBundleID) {
                    Text("v11.network.allSessions").tag(String?.none)
                    ForEach(sortedApps) { app in
                        Text(app.name).tag(Optional(app.info.bundleIdentifier))
                    }
                }
                .labelsHidden()
                .fixedSize()
            }
            if sourceApp != nil {
                Picker("v11.network.pane", selection: $pane) {
                    ForEach(V11NetworkStudioPane.allCases, id: \.self) { item in
                        Label(LocalizedStringKey(item.titleKey), systemImage: item.systemImage).tag(item)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
            }
            Spacer(minLength: 0)
            if let sourceApp {
                Button {
                    context.openWorkbench(sourceApp, V11StageTabID.network)
                } label: {
                    Label("v11.drawer.openStage", systemImage: "rectangle.inset.filled.and.person.filled")
                }
                .buttonStyle(.mcSecondary)
            }
        }
        .padding(.horizontal, MCSpacing.medium)
        .padding(.vertical, MCSpacing.small)
    }

    @ViewBuilder
    private func paneContent(isCompact: Bool) -> some View {
        if let app = sourceApp, pane != .traffic {
            ScrollView {
                Group {
                    switch pane {
                    case .rules: V11RuleStudio(settings: app.settings)
                    case .rewrites: V11RewriteStudio(app: app, settings: app.settings)
                    case .certificates: V11CertificateShelf(app: app, settings: app.settings)
                    case .proxy: V11ProxySettingsCard(app: app, settings: app.settings)
                    case .traffic: EmptyView()
                    }
                }
                .id(sourceBundleID ?? app.info.bundleIdentifier)
                .padding(MCSpacing.xLarge)
                .frame(maxWidth: 760, alignment: .leading)
            }
        } else {
            V11TrafficBrowser(entries: entries, bundleID: sourceBundleID, compact: isCompact)
                .id(sourceBundleID ?? "all")
        }
    }
}
