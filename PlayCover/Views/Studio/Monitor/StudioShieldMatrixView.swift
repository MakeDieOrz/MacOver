//
//  StudioShieldMatrixView.swift
//  PlayCover
//
//  Emulation shield studio: 11-domain heat matrix, 36-probe drill-down, SVC / sysctl
//  leaderboards and the in-process event ring.
//

import PlayCoverTelemetry
import SwiftUI

struct StudioShieldMatrixView: View {
    @Environment(PlayCoverDependencies.self) private var dependencies
    @Environment(\.locale) private var locale

    var app: PlayApp

    @State private var selectedDomain: Int?

    private var bundleID: String { app.info.bundleIdentifier }

    var body: some View {
        let store = dependencies.telemetryStore
        let channel = store.channel(for: bundleID)
        let snapshot = channel.snapshot
        Group {
            if let snapshot, snapshot.pid != nil {
                ScrollView {
                    VStack(alignment: .leading, spacing: MCSpacing.large) {
                        summaryCard(snapshot, history: channel.history)
                        matrixCard(snapshot)
                        MCMasonryLayout(minColumnWidth: 340) {
                            leaderboard("studio.shield.topSvc", entries: snapshot.tier1?.topSvc ?? [])
                            leaderboard("studio.shield.topSysctl", entries: snapshot.tier1?.topSysctl ?? [])
                            eventsCard(snapshot.tier1)
                        }
                    }
                    .padding(MCSpacing.xLarge)
                }
                .scrollEdgeEffectStyle(.soft, for: .top)
            } else {
                MCEmptyState(
                    systemImage: "shield.lefthalf.filled",
                    titleKey: "studio.shield.idle.title",
                    messageKey: "studio.shield.idle.message",
                    tone: .neutral
                )
            }
        }
        .accessibilityIdentifier("stage.shield")
    }

    private func summaryCard(_ snapshot: AppTelemetrySnapshot, history: [TelemetryHistoryPoint]) -> some View {
        let band = snapshot.probeIntensity
        return MCSettingCard(
            titleKey: "studio.inspector.shield.title",
            subtitleKey: "studio.shield.explain.\(band.rawValue)",
            systemImage: "shield.lefthalf.filled",
            tone: StudioLiveStrip.intensityTone(band)
        ) {
            HStack(alignment: .top, spacing: MCSpacing.large) {
                VStack(alignment: .leading, spacing: MCSpacing.xSmall) {
                    MCStatusPill(StudioLiveStrip.intensityKey(band), tone: StudioLiveStrip.intensityTone(band))
                    Text(verbatim: MCTelemetryFormatter.compactCount(snapshot.totalShieldHits))
                        .font(MCTypography.metricHero)
                    Text(verbatim: MCLocalizer.format(
                        "studio.shield.securityRate",
                        locale: locale,
                        snapshot.securityProbesPerSec
                    ))
                        .font(MCTypography.captionMono)
                        .foregroundStyle(.secondary)
                }
                MCLineChart(
                    values: history.suffix(80).map(\.securityProbesPerSec),
                    tone: StudioLiveStrip.intensityTone(band) == .neutral ? .info : StudioLiveStrip.intensityTone(band),
                    height: 90
                )
            }
            if let tier1 = snapshot.tier1 {
                HStack(spacing: MCSpacing.large) {
                    StudioMetricCell(titleKey: "studio.shield.svcSites", value: "\(tier1.svcPatchedSitesCount)")
                    StudioMetricCell(titleKey: "studio.shield.svcTraps", value: "\(tier1.svcTrapsPerSec)/s")
                    StudioMetricCell(
                        titleKey: "studio.shield.svcTotal",
                        value: MCTelemetryFormatter.compactCount(tier1.svcTrapsTotal)
                    )
                    StudioMetricCell(
                        titleKey: "studio.shield.blockedSyscalls",
                        value: MCTelemetryFormatter.compactCount(tier1.svcBlockedSyscallCount)
                    )
                }
                .padding(.top, MCSpacing.small)
            }
        }
    }

    private func matrixCard(_ snapshot: AppTelemetrySnapshot) -> some View {
        let domains = snapshot.shieldDomains
        let peak = max(Double(domains.map(\.totalHits).max() ?? 1), 1)
        return MCSettingCard(
            titleKey: "studio.shield.matrix",
            subtitleKey: "studio.shield.matrix.subtitle",
            systemImage: "square.grid.3x3"
        ) {
            VStack(alignment: .leading, spacing: 0) {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 150), spacing: MCSpacing.small)],
                    spacing: MCSpacing.small
                ) {
                    ForEach(domains) { domain in
                        Button {
                            withAnimation(.snappy(duration: 0.18)) {
                                selectedDomain = selectedDomain == domain.domainID ? nil : domain.domainID
                            }
                        } label: {
                            MCHeatCell(
                                title: MCLocalizer.localized("studio.shield.domain.\(domain.code)", locale: locale),
                                code: domain.code,
                                total: domain.totalHits,
                                routine: domain.routineHits,
                                security: domain.securityHits,
                                ratePerSecond: domain.deltaPerSec,
                                intensity: Double(domain.totalHits) / peak,
                                isSelected: selectedDomain == domain.domainID
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                HStack(spacing: MCSpacing.medium) {
                    legend(tone: .info, key: "studio.shield.routine")
                    legend(tone: .caution, key: "studio.shield.security")
                    Spacer(minLength: 0)
                }
                .padding(.top, MCSpacing.small)
            }
            if let selectedDomain {
                probeDetail(domainID: selectedDomain, probes: snapshot.tier1?.shieldProbes ?? [])
            }
        }
    }

    private func legend(tone: MCTone, key: String) -> some View {
        HStack(spacing: MCSpacing.xxSmall) {
            Capsule().fill(tone.color).frame(width: 12, height: 4)
            Text(LocalizedStringKey(key)).font(.caption2).foregroundStyle(.secondary)
        }
    }

    private func probeDetail(domainID: Int, probes: [UInt64]) -> some View {
        VStack(alignment: .leading, spacing: MCSpacing.xxSmall) {
            ForEach(ShieldProbeCatalog.probes.filter { $0.domainID == domainID }, id: \.id) { probe in
                HStack(spacing: MCSpacing.small) {
                    Text(verbatim: "#\(probe.id)")
                        .font(MCTypography.captionMono)
                        .foregroundStyle(.secondary)
                        .frame(width: 30, alignment: .leading)
                    Text(verbatim: probe.name)
                        .font(MCTypography.captionMono)
                        .lineLimit(1)
                    if probe.isSecurityProbe {
                        MCStatusPill("studio.shield.security", tone: .caution, compact: true)
                    }
                    Spacer(minLength: 0)
                    Text(verbatim: probe.id < probes.count ? MCTelemetryFormatter.compactCount(probes[probe.id]) : "—")
                        .font(MCTypography.tabularStrong)
                }
                .padding(.vertical, 2)
            }
        }
        .padding(.top, MCSpacing.small)
    }

    private func leaderboard(_ titleKey: String, entries: [TelemetryHotEntry]) -> some View {
        let sorted = entries.sorted { $0.hits > $1.hits }.prefix(8)
        let peak = max(Double(sorted.first?.hits ?? 1), 1)
        return MCSettingCard(titleKey: titleKey, systemImage: "list.number", showsDividers: false) {
            if sorted.isEmpty {
                MCNoteRow("studio.shield.noEntries")
            } else {
                ForEach(Array(sorted)) { entry in
                    HStack(spacing: MCSpacing.small) {
                        Text(verbatim: entry.name)
                            .font(MCTypography.captionMono)
                            .lineLimit(1)
                            .frame(width: 140, alignment: .leading)
                        MCMeterBar(value: Double(entry.hits) / peak, tone: .accent, height: 4)
                        Text(verbatim: MCTelemetryFormatter.compactCount(entry.hits))
                            .font(MCTypography.tabularStrong)
                            .frame(width: 52, alignment: .trailing)
                    }
                    .padding(.vertical, 2)
                }
            }
        }
    }

    private func eventsCard(_ tier1: Tier1ShmSnapshot?) -> some View {
        let events = Array((tier1?.recentEvents ?? []).suffix(10).reversed())
        let newest = events.first?.timestampNs ?? 0
        return MCSettingCard(
            titleKey: "studio.shield.events",
            systemImage: "clock.arrow.circlepath",
            showsDividers: false
        ) {
            if events.isEmpty {
                MCNoteRow("studio.shield.noEntries")
            } else {
                ForEach(Array(events.enumerated()), id: \.offset) { _, event in
                    HStack(spacing: MCSpacing.small) {
                        Text(verbatim: String(format: "-%.0f ms", Double(newest &- event.timestampNs) / 1_000_000))
                            .font(MCTypography.captionMono)
                            .foregroundStyle(.secondary)
                            .frame(width: 70, alignment: .leading)
                        Text(verbatim: "K\(event.kind) · #\(event.probeOrID)")
                            .font(MCTypography.captionMono)
                        Spacer(minLength: 0)
                        Text(verbatim: "\(event.durationUs) µs")
                            .font(MCTypography.captionMono)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            if let dropped = tier1?.droppedEvents, dropped > 0 {
                MCNoteRow(
                    verbatim: MCLocalizer.format("studio.shield.dropped", locale: locale, Int(dropped)),
                    tone: .caution
                )
            }
        }
    }
}
