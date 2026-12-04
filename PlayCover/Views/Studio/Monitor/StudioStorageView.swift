//
//  StudioStorageView.swift
//  PlayCover
//
//  Five-bucket disk analysis with a stacked bar, legend and cleanup actions.
//

import PlayCoverTelemetry
import SwiftUI

enum StudioStorageModel {
    struct Bucket: Identifiable, Hashable {
        let id: String
        let titleKey: String
        let bytes: UInt64
        let tone: MCTone
    }

    static func buckets(_ breakdown: AppStorageBreakdown) -> [Bucket] {
        [
            Bucket(id: "bundle", titleKey: "studio.storage.appBundle", bytes: breakdown.appBundleBytes, tone: .accent),
            Bucket(id: "data", titleKey: "studio.storage.guestData", bytes: breakdown.guestDataBytes, tone: .info),
            Bucket(id: "caches", titleKey: "studio.storage.caches", bytes: breakdown.guestCachesBytes, tone: .caution),
            Bucket(id: "backups", titleKey: "studio.storage.backups", bytes: breakdown.backupsBytes, tone: .positive),
            Bucket(id: "metadata", titleKey: "studio.storage.metadata", bytes: breakdown.metadataBytes, tone: .neutral)
        ]
    }

    static func fraction(_ bytes: UInt64, of total: UInt64) -> Double {
        guard total > 0 else { return 0 }
        return Double(bytes) / Double(total)
    }
}

struct StudioStorageView: View {
    @Environment(PlayCoverDependencies.self) private var dependencies

    var app: PlayApp

    @State private var isRefreshing = false

    private var bundleID: String { app.info.bundleIdentifier }

    private var targets: AppStorageAnalyzer.Targets {
        AppStorageAnalyzer.Targets(
            appBundleURL: app.url,
            containerURL: app.container.containerUrl,
            backupsURL: BaseApp.appBackupsRoot.appendingEscapedPathComponent(bundleID),
            metadataURL: PlayTools.playCoverContainer.appendingPathComponent("App Settings/\(bundleID).plist")
        )
    }

    var body: some View {
        ScrollView {
            if let breakdown = dependencies.telemetryStore.storage(for: bundleID) {
                MCMasonryLayout(minColumnWidth: 360) {
                    overviewCard(breakdown)
                    detailCard(breakdown)
                    actionsCard
                }
                .padding(MCSpacing.xLarge)
            } else {
                MCEmptyState(
                    systemImage: "internaldrive",
                    titleKey: "studio.storage.empty.title",
                    messageKey: "studio.storage.empty.message",
                    tone: .neutral
                ) {
                    refreshButton
                }
                .frame(minHeight: 320)
            }
        }
        .scrollEdgeEffectStyle(.soft, for: .top)
        .task(id: bundleID) { await refresh(force: false) }
        .accessibilityIdentifier("stage.storage")
    }

    private func overviewCard(_ breakdown: AppStorageBreakdown) -> some View {
        let buckets = StudioStorageModel.buckets(breakdown)
        return MCSettingCard(titleKey: "studio.inspector.storage.title", systemImage: "internaldrive", tone: .info) {
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: MCTelemetryFormatter.fileBytes(breakdown.totalBytes))
                    .font(MCTypography.metricHero)
                Spacer(minLength: 0)
                refreshButton
            }
            GeometryReader { proxy in
                HStack(spacing: 2) {
                    ForEach(buckets) { bucket in
                        Rectangle()
                            .fill(bucket.tone.color.gradient)
                            .frame(width: max(
                                0,
                                proxy.size.width * StudioStorageModel.fraction(
                                    bucket.bytes, of: breakdown.totalBytes
                                ) - 2
                            ))
                    }
                }
                .clipShape(Capsule())
            }
            .frame(height: 12)
            .padding(.vertical, MCSpacing.small)
            .accessibilityHidden(true)
            Text(verbatim: breakdown.sampledAt.formatted(date: .abbreviated, time: .shortened))
                .font(MCTypography.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func detailCard(_ breakdown: AppStorageBreakdown) -> some View {
        let buckets = StudioStorageModel.buckets(breakdown)
        return MCSettingCard(titleKey: "studio.storage.buckets", systemImage: "chart.pie") {
            ForEach(Array(buckets.enumerated()), id: \.element.id) { index, bucket in
                if index > 0 { MCRowDivider() }
                MCSettingRow(bucket.titleKey) {
                    HStack(spacing: MCSpacing.small) {
                        Text(verbatim: String(
                            format: "%.0f%%",
                            StudioStorageModel.fraction(bucket.bytes, of: breakdown.totalBytes) * 100
                        ))
                            .font(MCTypography.captionMono)
                            .foregroundStyle(.secondary)
                        Text(verbatim: MCTelemetryFormatter.fileBytes(bucket.bytes))
                            .font(MCTypography.tabularStrong)
                        Circle().fill(bucket.tone.color).frame(width: 8, height: 8)
                    }
                }
            }
            MCRowDivider()
            MCSettingRow("studio.storage.metalCache") {
                Text(verbatim: MCTelemetryFormatter.fileBytes(breakdown.metalShaderCacheBytes))
                    .font(MCTypography.tabularStrong)
            }
        }
    }

    private var actionsCard: some View {
        MCSettingCard(titleKey: "studio.info.maintenance", systemImage: "wrench.adjustable") {
            HStack(spacing: MCSpacing.small) {
                Button { app.openAppCache() } label: { Label("playapp.openCache", systemImage: "folder") }
                Button("playapp.clearCache") {
                    Task {
                        await Uninstaller.clearCachePopup(app, dependencies: dependencies)
                        await refresh(force: true)
                    }
                }
                .disabled(app.isRunning || app.isBusy)
            }
            .buttonStyle(.mcSecondary)
        }
    }

    private var refreshButton: some View {
        Button {
            Task { await refresh(force: true) }
        } label: {
            if isRefreshing {
                ProgressView().controlSize(.small)
            } else {
                Label("studio.diagnostics.refresh", systemImage: "arrow.clockwise")
            }
        }
        .buttonStyle(.mcSecondary)
        .disabled(isRefreshing)
    }

    private func refresh(force: Bool) async {
        guard !ProcessInfo.isRunningUnitTests else { return }
        isRefreshing = true
        _ = await dependencies.telemetryEngine.refreshStorage(for: bundleID, targets: targets, forceRefresh: force)
        isRefreshing = false
    }
}
