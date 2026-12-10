//
//  StudioContextDrawerContent.swift
//  PlayCover
//
//  What the context drawer shows: registry slots above a Quick Look for the selection.
//

import PlayCoverNetwork
import SwiftUI

enum StudioDrawerSubject: Equatable {
    case none
    case app(PlayApp.ID)
    case store(SourceAppsData)

    var titleKey: String {
        switch self {
        case .none, .app: return "studio.drawer.title.app"
        case .store: return "studio.drawer.title.store"
        }
    }

    static func resolve(shell: StudioShellState, navState: AppNavigationState, apps: [PlayApp]) -> StudioDrawerSubject {
        // The App Stage already presents everything about its app, so the drawer stays out of the way.
        if navState.configTargetID != nil || shell.destination == .settings {
            return .none
        }
        if case .store = shell.destination {
            return navState.selectedStoreApp.map { .store($0) } ?? .none
        }
        if let selectedID = navState.selectedAppID, apps.contains(where: { $0.id == selectedID }) {
            return .app(selectedID)
        }
        return .none
    }
}

struct StudioContextDrawerContent: View {
    @Environment(PlayCoverDependencies.self) private var dependencies
    @Environment(AppsVM.self) private var appsVM

    let shell: StudioShellState
    let registry: MCWorkspaceModuleRegistry
    let subject: StudioDrawerSubject

    private var subjectApp: PlayApp? {
        guard case .app(let appID) = subject else { return nil }
        return appsVM.apps.first(where: { $0.id == appID })
    }

    var body: some View {
        let context = MCDrawerContext(
            dependencies: dependencies,
            destination: shell.destination,
            selectedApp: subjectApp
        )
        VStack(alignment: .leading, spacing: MCSpacing.medium) {
            ForEach(registry.visibleDrawerSlots(for: context)) { slot in
                slot.makeContent(context)
            }
            switch subject {
            case .app:
                if let app = subjectApp {
                    StudioAppQuickLook(app: app, settings: app.settings, shell: shell)
                        .id(app.id)
                }
            case .store(let entry):
                StudioStoreItemQuickLook(entry: entry)
                    .id(entry)
            case .none:
                EmptyView()
            }
        }
    }
}

/// Built-in drawer slots: background activity and live MITM traffic for the selection.
enum StudioCoreDrawerSlots: MCWorkspaceModuleProvider {
    static func register(into registry: MCWorkspaceModuleRegistry) {
        registry.register(drawerSlot: MCDrawerSlotDescriptor(
            id: "core.activity",
            order: 10,
            isVisible: { $0.dependencies.installVM.inProgress || $0.dependencies.downloadVM.inProgress },
            makeContent: { _ in AnyView(StudioActivitySlot()) }
        ))
        registry.register(drawerSlot: MCDrawerSlotDescriptor(
            id: "core.traffic",
            order: 20,
            isVisible: { context in
                guard let bundleID = context.selectedApp?.info.bundleIdentifier else { return false }
                return context.dependencies.mitmCoordinator.activePorts[bundleID] != nil
            },
            makeContent: { context in
                AnyView(StudioTrafficSlot(bundleID: context.selectedApp?.info.bundleIdentifier ?? ""))
            }
        ))
    }
}

private struct StudioActivitySlot: View {
    @Environment(InstallVM.self) private var installVM
    @Environment(DownloadVM.self) private var downloadVM
    @Environment(\.locale) private var locale

    var body: some View {
        let progress = installVM.inProgress ? installVM.progress : downloadVM.progress
        let label = installVM.inProgress
            ? MCLocalizer.localized(installVM.status.rawValue, locale: locale)
            : MCLocalizer.localized(downloadVM.status.rawValue, locale: locale)
        VStack(alignment: .leading, spacing: MCSpacing.xSmall) {
            HStack {
                Label("activity.title", systemImage: "tray.and.arrow.down")
                    .font(.caption.weight(.semibold))
                Spacer()
                Text(verbatim: "\(Int((min(max(progress, 0), 1) * 100).rounded()))%")
                    .font(MCTypography.tabularStrong)
            }
            MCMeterBar(value: progress, tone: .accent)
            Text(verbatim: label)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(MCSpacing.medium)
        .mcSurface(.raised, tone: .accent, cornerRadius: MCRadius.tile)
    }
}

private struct StudioTrafficSlot: View {
    @Environment(MITMProxyCoordinator.self) private var mitm

    let bundleID: String

    var body: some View {
        let entries = mitm.entries(for: bundleID)
        VStack(alignment: .leading, spacing: MCSpacing.small) {
            HStack {
                Label("studio.inspector.traffic.title", systemImage: "point.3.connected.trianglepath.dotted")
                    .font(.caption.weight(.semibold))
                Spacer()
                MCStatusPill("studio.inspector.traffic.live", tone: .positive, compact: true)
            }
            HStack(spacing: MCSpacing.large) {
                metric("studio.inspector.traffic.port", value: mitm.activePorts[bundleID].map { "\($0)" } ?? "—")
                metric("studio.inspector.traffic.captured", value: "\(entries.count)")
            }
            ForEach(entries.suffix(3).reversed()) { entry in
                HStack(spacing: MCSpacing.xSmall) {
                    Text(verbatim: entry.method)
                        .font(MCTypography.tabularStrong)
                    Text(verbatim: entry.host)
                        .font(MCTypography.captionMono)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 0)
                    Text(verbatim: entry.statusCode.map { "\($0)" } ?? entry.disposition.rawValue)
                        .font(MCTypography.captionMono)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(MCSpacing.medium)
        .mcSurface(.raised, tone: .positive, cornerRadius: MCRadius.tile)
    }

    private func metric(_ titleKey: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(LocalizedStringKey(titleKey))
                .font(MCTypography.eyebrow)
                .textCase(.uppercase)
                .foregroundStyle(.secondary)
            Text(verbatim: value)
                .font(MCTypography.metricInline)
        }
    }
}
