//
//  NetworkStudioView.swift
//  PlayCover
//
//  Network Workbench: Surge / Proxyman-style studio with session sources, live traffic,
//  and per-app rules, certificates and proxy configuration in one canvas.
//

import PlayCoverNetwork
import PlayCoverTelemetry
import SwiftUI

enum NetworkStudioPane: String, CaseIterable, Hashable {
    case traffic
    case rules
    case rewrites
    case certificates
    case proxy

    var titleKey: String { "studio.network.pane.\(rawValue)" }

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

struct NetworkStudioAggregate: Sendable {
    let entries: [MITMCaptureEntry]
    let capturedCount: Int
    let mutatedCount: Int
    let nonEmptyBundleIDs: Set<String>
}

actor NetworkStudioAggregator {
    private struct BundleBucket: Sendable {
        let revision: UInt64
        let descendingRows: [MITMCaptureEntry]
        let mutatedCount: Int
    }

    private var cache: [String: BundleBucket] = [:]

    nonisolated static func processSync(
        capturedEntries: [String: [MITMCaptureEntry]],
        revisions: [String: UInt64],
        sourceBundleID: String?
    ) -> NetworkStudioAggregate {
        var buckets: [String: BundleBucket] = [:]
        buckets.reserveCapacity(capturedEntries.count)
        for (bundleID, rows) in capturedEntries {
            buckets[bundleID] = computeBucket(rows: rows, revision: revisions[bundleID] ?? 0)
        }
        return assembleAggregate(buckets: buckets, sourceBundleID: sourceBundleID)
    }

    func process(
        capturedEntries: [String: [MITMCaptureEntry]],
        revisions: [String: UInt64],
        sourceBundleID: String?
    ) -> NetworkStudioAggregate {
        var nextCache: [String: BundleBucket] = [:]
        nextCache.reserveCapacity(capturedEntries.count)

        for (bundleID, rows) in capturedEntries {
            let rev = revisions[bundleID] ?? 0
            if let existing = cache[bundleID],
               rev > 0,
               existing.revision == rev,
               existing.descendingRows.count == rows.count {
                nextCache[bundleID] = existing
            } else {
                nextCache[bundleID] = Self.computeBucket(rows: rows, revision: rev)
            }
        }
        cache = nextCache
        return Self.assembleAggregate(buckets: nextCache, sourceBundleID: sourceBundleID)
    }

    private nonisolated static func computeBucket(rows: [MITMCaptureEntry], revision: UInt64) -> BundleBucket {
        let descending = makeDescending(rows)
        let mutated = rows.reduce(0) { count, entry in
            count + ((!entry.appliedMutations.isEmpty || entry.disposition == .mocked) ? 1 : 0)
        }
        return BundleBucket(revision: revision, descendingRows: descending, mutatedCount: mutated)
    }

    private nonisolated static func assembleAggregate(
        buckets: [String: BundleBucket],
        sourceBundleID: String?
    ) -> NetworkStudioAggregate {
        var totalCaptured = 0
        var totalMutated = 0
        var nonEmptyIDs: Set<String> = []
        for (bundleID, bucket) in buckets {
            totalCaptured += bucket.descendingRows.count
            totalMutated += bucket.mutatedCount
            if !bucket.descendingRows.isEmpty {
                nonEmptyIDs.insert(bundleID)
            }
        }
        let entries: [MITMCaptureEntry]
        if let sourceBundleID {
            entries = buckets[sourceBundleID]?.descendingRows ?? []
        } else {
            let nonEmptyLists = buckets.values.map(\.descendingRows).filter { !$0.isEmpty }
            entries = mergeDescending(nonEmptyLists, totalCount: totalCaptured)
        }
        return NetworkStudioAggregate(
            entries: entries,
            capturedCount: totalCaptured,
            mutatedCount: totalMutated,
            nonEmptyBundleIDs: nonEmptyIDs
        )
    }

    private nonisolated static func makeDescending(_ rows: [MITMCaptureEntry]) -> [MITMCaptureEntry] {
        guard rows.count > 1 else { return rows }
        var isAscending = true
        for idx in 1..<rows.count where rows[idx].timestamp < rows[idx - 1].timestamp {
            isAscending = false
            break
        }
        if isAscending {
            return Array(rows.reversed())
        }
        return rows.sorted { $0.timestamp > $1.timestamp }
    }

    private nonisolated static func mergeDescending(
        _ lists: [[MITMCaptureEntry]],
        totalCount: Int
    ) -> [MITMCaptureEntry] {
        if lists.isEmpty { return [] }
        if lists.count == 1 { return lists[0] }

        var cursors = Array(repeating: 0, count: lists.count)
        var merged: [MITMCaptureEntry] = []
        merged.reserveCapacity(totalCount)

        while true {
            var bestList = -1
            var bestTimestamp = Date.distantPast
            for idx in lists.indices {
                let pos = cursors[idx]
                guard pos < lists[idx].count else { continue }
                let candidateTime = lists[idx][pos].timestamp
                if bestList < 0 || candidateTime > bestTimestamp {
                    bestList = idx
                    bestTimestamp = candidateTime
                }
            }
            guard bestList >= 0 else { break }
            merged.append(lists[bestList][cursors[bestList]])
            cursors[bestList] += 1
        }
        return merged
    }
}

@MainActor
@Observable
final class NetworkStudioFeedModel {
    private(set) var displayedEntries: [MITMCaptureEntry] = []
    private(set) var capturedCount: Int = 0
    private(set) var mutatedCount: Int = 0
    private(set) var nonEmptyCaptureBundleIDs: Set<String> = []
    private(set) var feedRevision: UInt64 = 0

    @ObservationIgnored private let aggregator = NetworkStudioAggregator()
    @ObservationIgnored private var pendingSnapshot: [String: [MITMCaptureEntry]]?
    @ObservationIgnored private var pendingRevisions: [String: UInt64] = [:]
    @ObservationIgnored private var pendingSourceBundleID: String?
    @ObservationIgnored private var throttleTask: Task<Void, Never>?
    @ObservationIgnored private var immediateTask: Task<Void, Never>?
    @ObservationIgnored private var lastDispatchInstant: ContinuousClock.Instant?

    private static let coalesceInterval: Duration = .milliseconds(150)

    func updateImmediately(
        capturedEntries: [String: [MITMCaptureEntry]],
        revisions: [String: UInt64],
        sourceBundleID: String?
    ) {
        throttleTask?.cancel()
        throttleTask = nil
        pendingSnapshot = nil
        immediateTask?.cancel()
        lastDispatchInstant = .now
        apply(NetworkStudioAggregator.processSync(
            capturedEntries: capturedEntries,
            revisions: revisions,
            sourceBundleID: sourceBundleID
        ))
        immediateTask = Task { [weak self] in
            guard let self else { return }
            _ = await aggregator.process(
                capturedEntries: capturedEntries,
                revisions: revisions,
                sourceBundleID: sourceBundleID
            )
        }
    }

    func scheduleCoalescedUpdate(
        capturedEntries: [String: [MITMCaptureEntry]],
        revisions: [String: UInt64],
        sourceBundleID: String?
    ) {
        pendingSnapshot = capturedEntries
        pendingRevisions = revisions
        pendingSourceBundleID = sourceBundleID
        guard throttleTask == nil else { return }

        throttleTask = Task { [weak self] in
            guard let self else { return }
            if let last = lastDispatchInstant {
                let elapsed = last.duration(to: .now)
                if elapsed < Self.coalesceInterval {
                    try? await Task.sleep(for: Self.coalesceInterval - elapsed)
                }
            }
            while !Task.isCancelled, let snapshot = pendingSnapshot {
                pendingSnapshot = nil
                let revs = pendingRevisions
                let targetBundleID = pendingSourceBundleID
                lastDispatchInstant = .now
                let result = await aggregator.process(
                    capturedEntries: snapshot,
                    revisions: revs,
                    sourceBundleID: targetBundleID
                )
                guard !Task.isCancelled else { break }
                apply(result)
                if pendingSnapshot != nil {
                    try? await Task.sleep(for: Self.coalesceInterval)
                }
            }
            throttleTask = nil
        }
    }

    func cancel() {
        throttleTask?.cancel()
        throttleTask = nil
        immediateTask?.cancel()
        immediateTask = nil
        pendingSnapshot = nil
    }

    private func apply(_ result: NetworkStudioAggregate) {
        displayedEntries = result.entries
        capturedCount = result.capturedCount
        mutatedCount = result.mutatedCount
        nonEmptyCaptureBundleIDs = result.nonEmptyBundleIDs
        feedRevision &+= 1
    }
}

struct NetworkStudioView: View {
    @Environment(PlayCoverDependencies.self) private var dependencies
    @Environment(AppsVM.self) private var appsVM
    @Environment(MITMProxyCoordinator.self) private var mitm

    let context: MCWorkspaceModuleContext

    @State private var sourceBundleID: String?
    @State private var pane: NetworkStudioPane = .traffic
    @State private var feedModel = NetworkStudioFeedModel()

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
                || feedModel.nonEmptyCaptureBundleIDs.contains(lhsID)
            let rhsLive = mitm.activePorts[rhsID] != nil
                || dependencies.telemetryStore.snapshots[rhsID] != nil
                || feedModel.nonEmptyCaptureBundleIDs.contains(rhsID)
            if lhsLive != rhsLive { return lhsLive }
            return lhs.sortName < rhs.sortName
        }
    }

    var body: some View {
        GeometryReader { proxy in
            let isCompact = proxy.size.width < 900
            VStack(spacing: 0) {
                NetworkSummaryStripView(
                    mitm: mitm,
                    telemetryStore: dependencies.telemetryStore,
                    capturedCount: feedModel.capturedCount,
                    mutatedCount: feedModel.mutatedCount
                )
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
        .onAppear {
            feedModel.updateImmediately(
                capturedEntries: mitm.capturedEntries,
                revisions: mitm.captureRevisions,
                sourceBundleID: sourceBundleID
            )
        }
        .onChange(of: sourceBundleID) { _, newBundleID in
            feedModel.updateImmediately(
                capturedEntries: mitm.capturedEntries,
                revisions: mitm.captureRevisions,
                sourceBundleID: newBundleID
            )
        }
        .onChange(of: mitm.captureRevisions) { _, newRevisions in
            feedModel.scheduleCoalescedUpdate(
                capturedEntries: mitm.capturedEntries,
                revisions: newRevisions,
                sourceBundleID: sourceBundleID
            )
        }
        .onDisappear {
            feedModel.cancel()
        }
        .accessibilityIdentifier("studio.network")
    }

    private var sourceList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: MCSpacing.xxSmall) {
                sourceRow(title: Text("studio.network.allSessions"), icon: AnyView(Image(systemName: "tray.full")),
                          isSelected: sourceBundleID == nil, badge: nil) {
                    sourceBundleID = nil
                    pane = .traffic
                }
                Divider().padding(.vertical, MCSpacing.xxSmall)
                ForEach(sortedApps) { app in
                    let bundleID = app.info.bundleIdentifier
                    let mitmPort = mitm.activePorts[bundleID]
                    let isDirectLive = dependencies.telemetryStore.snapshots[bundleID] != nil
                        || feedModel.nonEmptyCaptureBundleIDs.contains(bundleID)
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
                Picker("studio.network.source", selection: $sourceBundleID) {
                    Text("studio.network.allSessions").tag(String?.none)
                    ForEach(sortedApps) { app in
                        Text(app.name).tag(Optional(app.info.bundleIdentifier))
                    }
                }
                .labelsHidden()
                .fixedSize()
            }
            if sourceApp != nil {
                Picker("studio.network.pane", selection: $pane) {
                    ForEach(NetworkStudioPane.allCases, id: \.self) { item in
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
                    context.openWorkbench(sourceApp, StudioStageTabID.network)
                } label: {
                    Label("studio.drawer.openStage", systemImage: "rectangle.inset.filled.and.person.filled")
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
                    case .rules: RuleStudio(settings: app.settings)
                    case .rewrites: RewriteStudio(app: app, settings: app.settings)
                    case .certificates: StudioCertificateShelf(app: app, settings: app.settings)
                    case .proxy: StudioProxySettingsCard(app: app, settings: app.settings)
                    case .traffic: EmptyView()
                    }
                }
                .id(sourceBundleID ?? app.info.bundleIdentifier)
                .padding(MCSpacing.xLarge)
                .frame(maxWidth: 760, alignment: .leading)
            }
        } else {
            StudioTrafficBrowser(
                entries: feedModel.displayedEntries,
                captureRevision: feedModel.feedRevision,
                bundleID: sourceBundleID,
                compact: isCompact
            )
            .id(sourceBundleID ?? "all")
        }
    }
}

private struct NetworkSummaryStripView: View {
    let mitm: MITMProxyCoordinator
    let telemetryStore: TelemetryStore
    let capturedCount: Int
    let mutatedCount: Int

    var body: some View {
        let networks = telemetryStore.snapshots.values.compactMap(\.network)
        let rate = networks.reduce(0 as UInt64) { $0 + $1.rxBytesPerSec + $1.txBytesPerSec }
        let connections = networks.reduce(0) { $0 + $1.counters.activeConnections }
        let blocked = networks.reduce(0 as UInt64) {
            $0 + $1.counters.blockedCount + $1.counters.mock200Count + $1.inprocUrlBlocked + $1.inprocDnsBlocked
        }
        let activeSessions = Set(mitm.activePorts.keys)
            .union(telemetryStore.snapshots.keys)
            .count
        return HStack(spacing: MCSpacing.large) {
            StudioMetricCell(titleKey: "studio.network.metric.sessions", value: "\(activeSessions)")
            StudioMetricCell(titleKey: "studio.network.metric.connections", value: "\(connections)")
            StudioMetricCell(titleKey: "studio.network.metric.throughput", value: MCTelemetryFormatter.rate(rate))
            StudioMetricCell(titleKey: "studio.network.metric.captured", value: "\(capturedCount)")
            StudioMetricCell(
                titleKey: "studio.network.metric.blocked",
                value: MCTelemetryFormatter.compactCount(blocked)
            )
            StudioMetricCell(titleKey: "studio.network.metric.rewritten", value: "\(mutatedCount)")
        }
    }
}
