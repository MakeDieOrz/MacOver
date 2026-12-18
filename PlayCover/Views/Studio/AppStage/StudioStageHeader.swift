//
//  StudioStageHeader.swift
//  PlayCover
//
//  App Stage hero header and grouped tab strip.
//

import PlayCoverTelemetry
import SwiftUI

struct StudioStageHeader: View {
    @Environment(PlayCoverDependencies.self) private var dependencies

    var app: PlayApp
    var settings: AppSettings

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: MCSpacing.large) {
                identity
                Spacer(minLength: MCSpacing.medium)
                liveMetrics
                StudioLaunchControl(app: app, isProminent: false)
                    .frame(width: 190)
            }
            HStack(spacing: MCSpacing.medium) {
                identity
                Spacer(minLength: MCSpacing.small)
                StudioLaunchControl(app: app, isProminent: false)
                    .frame(width: 170)
            }
            VStack(alignment: .leading, spacing: MCSpacing.small) {
                identity
                StudioLaunchControl(app: app)
            }
        }
    }

    private var identity: some View {
        HStack(spacing: MCSpacing.medium) {
            AppIconView(app: app, size: 52, cornerRadius: 13)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: MCSpacing.xSmall) {
                    Text(app.name)
                        .font(MCTypography.title)
                        .lineLimit(1)
                    StudioAppStatusPills(app: app, settings: settings)
                }
                HStack(spacing: MCSpacing.small) {
                    Text(verbatim: app.info.bundleIdentifier)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(verbatim: "v\(app.info.bundleVersion)")
                    Text(verbatim: String(format: "%.0f%%", app.pixelBudgetRatioCached * 100))
                        .foregroundStyle(StudioAppStatus.loadTone(app.pixelBudgetRatioCached).color)
                        .help("library.table.pixelLoad")
                }
                .font(MCTypography.captionMono)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            }
        }
    }

    @ViewBuilder
    private var liveMetrics: some View {
        let channel = dependencies.telemetryStore.channel(for: app.info.bundleIdentifier)
        if let snapshot = channel.snapshot, snapshot.pid != nil {
            HStack(spacing: MCSpacing.large) {
                metric(
                    "studio.telemetry.fps",
                    value: snapshot.tier1.flatMap {
                        $0.presentedFps > 0 ? String(format: "%.0f", $0.presentedFps) : nil
                    }
                )
                metric(
                    "studio.telemetry.frameP95",
                    value: snapshot.tier1.flatMap {
                        $0.frameTimeP95Us > 0
                            ? MCTelemetryFormatter.milliseconds(fromMicroseconds: $0.frameTimeP95Us)
                            : nil
                    }
                )
                metric("studio.telemetry.cpu", value: snapshot.tier0.map { String(format: "%.0f%%", $0.cpuPercent) })
                metric(
                    "studio.telemetry.memory",
                    value: snapshot.tier0.map { MCTelemetryFormatter.bytes($0.physFootprintBytes) }
                )
            }
            .padding(.horizontal, MCSpacing.medium)
            .padding(.vertical, MCSpacing.xSmall)
            .mcSurface(.sunken, cornerRadius: MCRadius.tile)
        }
    }

    private func metric(_ titleKey: String, value: String?) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(LocalizedStringKey(titleKey))
                .font(MCTypography.eyebrow)
                .textCase(.uppercase)
                .foregroundStyle(.secondary)
            Text(verbatim: value ?? "—")
                .font(MCTypography.metricInline)
        }
        .fixedSize()
    }
}

struct StudioStageTabStrip: View {
    let tabs: [MCStageTabDescriptor]
    let selectedID: String?
    let onSelect: (String) -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            row(compact: false)
            row(compact: true)
            ScrollView(.horizontal) { row(compact: true) }
                .scrollIndicators(.never)
        }
    }

    private func row(compact: Bool) -> some View {
        HStack(spacing: MCSpacing.xxSmall) {
            ForEach(Array(tabs.enumerated()), id: \.element.id) { index, tab in
                if index > 0, tabs[index - 1].group != tab.group {
                    Divider()
                        .frame(height: 16)
                        .padding(.horizontal, MCSpacing.xxSmall)
                }
                StudioStageTabButton(
                    tab: tab,
                    isSelected: tab.id == selectedID,
                    isCompact: compact && tab.id != selectedID,
                    shortcutIndex: index < 9 ? index + 1 : nil
                ) {
                    onSelect(tab.id)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, MCSpacing.hairline)
    }
}

private struct StudioStageTabButton: View {
    let tab: MCStageTabDescriptor
    let isSelected: Bool
    var isCompact = false
    let shortcutIndex: Int?
    let action: () -> Void

    var body: some View {
        let button = Button(action: action) {
            tabLabel
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(LocalizedStringKey(tab.titleKey)))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("stage.tab.\(tab.id)")
        if let shortcutIndex, let key = "\(shortcutIndex)".first {
            button
                .keyboardShortcut(KeyEquivalent(key), modifiers: .command)
                .help(Text("\(Text(LocalizedStringKey(tab.titleKey)))  ⌘\(shortcutIndex)"))
        } else {
            button.help(Text(LocalizedStringKey(tab.titleKey)))
        }
    }

    @ViewBuilder
    private var tabLabel: some View {
        let content = HStack(spacing: MCSpacing.xSmall) {
            Image(systemName: tab.systemImage)
                .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
            if !isCompact {
                Text(LocalizedStringKey(tab.titleKey))
                    .foregroundStyle(.primary)
            }
        }
        .font(.callout.weight(isSelected ? .semibold : .regular))
        .lineLimit(1)
        .fixedSize()
        .padding(.horizontal, isCompact ? MCSpacing.small : MCSpacing.medium)
        .padding(.vertical, MCSpacing.xSmall)

        if isSelected {
            content
                .mcInteractiveGlass(
                    in: Capsule(),
                    tint: Color.accentColor.opacity(0.16),
                    fallbackFill: Color.accentColor.opacity(0.20)
                )
                .contentShape(Capsule())
        } else {
            content
                .contentShape(Capsule())
        }
    }
}
