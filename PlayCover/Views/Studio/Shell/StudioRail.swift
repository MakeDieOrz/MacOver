//
//  StudioRail.swift
//  PlayCover
//
//  Registry-driven glass navigation rail (replaces the 1.0-style sidebar list).
//

import MacOverVPhone
import SwiftUI

struct StudioRail: View {
    @Environment(PlayCoverDependencies.self) private var dependencies
    @Environment(AppsVM.self) private var appsVM
    @Environment(AppNavigationState.self) private var navState
    @Environment(UpdaterViewModel.self) private var updaterViewModel: UpdaterViewModel?

    @Bindable var shell: StudioShellState
    let registry: MCWorkspaceModuleRegistry

    static func railID(for destination: MCWorkspaceDestination) -> String {
        switch destination {
        case .overview: return "overview"
        case .library: return "library"
        case .store: return "store"
        case .module(let moduleID): return "module:\(moduleID)"
        case .settings: return "settings"
        }
    }

    static func destination(forRailID railID: String) -> MCWorkspaceDestination? {
        switch railID {
        case "overview": return .overview
        case "library": return .library
        case "store": return .store(nil)
        case "settings": return .settings
        default:
            guard railID.hasPrefix("module:") else { return nil }
            return .module(String(railID.dropFirst("module:".count)))
        }
    }

    private var groups: [MCRailGroup] {
        let attention = appsVM.apps.filter { !$0.hasPlayToolsCached }.count
        let running = appsVM.apps.filter { $0.isRunning || $0.isBusy }.count
        let workspace = MCRailGroup(id: "workspace", titleKey: MCSidebarSection.workspace.titleKey, items: [
            MCRailItem(
                id: "overview", titleKey: "studio.rail.overview", systemImage: "gauge.with.dots.needle.67percent",
                badge: attention, badgeTone: .caution
            ),
            MCRailItem(
                id: "library", titleKey: "studio.rail.library", systemImage: "square.grid.2x2",
                badge: running, badgeTone: .positive
            ),
            MCRailItem(id: "store", titleKey: "studio.rail.store", systemImage: "arrow.down.circle")
        ])
        let modules = registry.sidebarModules(in: .modules).map { module in
            MCRailItem(
                id: "module:\(module.id)",
                titleKey: module.railTitleKey,
                systemImage: module.systemImage,
                badge: module.badge?(dependencies)
            )
        }
        let settingsBadge = updaterViewModel?.availableGitHubRelease != nil ? 1 : nil
        let settingsGroup = MCRailGroup(id: "settings", titleKey: nil, items: [
            MCRailItem(
                id: "settings",
                titleKey: "studio.rail.settings",
                systemImage: "gearshape",
                badge: settingsBadge,
                badgeTone: .accent
            )
        ])
        var result = [workspace]
        if !modules.isEmpty {
            result.append(MCRailGroup(id: "modules", titleKey: MCSidebarSection.modules.titleKey, items: modules))
        }
        result.append(settingsGroup)
        return result
    }

    private var selection: Binding<String?> {
        Binding(
            get: { Self.railID(for: shell.destination) },
            set: { newValue in
                guard let newValue, let destination = Self.destination(forRailID: newValue) else { return }
                shell.navigate(to: destination, navState: navState)
            }
        )
    }

    var body: some View {
        MCGlassRail(groups: groups, selection: selection) {
            StudioRailFooter()
        }
        .background(railShortcuts)
    }

    /// ⌘⌥1…9 jump straight to rail destinations.
    private var railShortcuts: some View {
        let items = groups.flatMap(\.items).prefix(9)
        return ZStack {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                if let key = "\(index + 1)".first {
                    Button(LocalizedStringKey(item.titleKey)) { selection.wrappedValue = item.id }
                        .keyboardShortcut(KeyEquivalent(key), modifiers: [.command, .option])
                }
            }
        }
        .opacity(0)
        .accessibilityHidden(true)
    }
}

extension MCWorkspaceModuleDescriptor {
    /// Short label for the rail (falls back to the full title).
    var railTitleKey: String {
        let candidate = "studio.rail.\(id.replacingOccurrences(of: ".", with: "_"))"
        let resolved = NSLocalizedString(candidate, comment: "")
        return resolved == candidate ? titleKey : candidate
    }
}

private struct StudioRailFooter: View {
    @Environment(PlayCoverDependencies.self) private var dependencies
    @Environment(AppNavigationState.self) private var navState
    @Environment(\.mcRailExpanded) private var isExpanded

    @State private var hadShownSetupSheet = false

    private var vphoneReport: MCHostPreflightReport? {
        dependencies.containerRuntime.preflightReport
    }

    private var runtimeTone: MCTone {
        guard let vphoneReport else { return .neutral }
        if vphoneReport.isReady { return .positive }
        if vphoneReport.bundle == nil { return .positive }
        return .info
    }

    private var runtimeKey: String {
        guard let vphoneReport else { return "studio.readiness.checking" }
        if vphoneReport.isReady { return "runtime.capsule.dualReady" }
        if vphoneReport.bundle == nil { return "runtime.capsule.catalystReady" }
        return "runtime.capsule.vphoneSetup"
    }

    var body: some View {
        let layout = isExpanded
            ? AnyLayout(HStackLayout(spacing: MCSpacing.xSmall))
            : AnyLayout(VStackLayout(spacing: MCSpacing.xSmall))
        layout {
            footerButton("checkmark.shield.fill", titleKey: runtimeKey, tint: runtimeTone.color) {
                navState.isRuntimeSetupShown = true
            }
        }
        .frame(maxWidth: .infinity)
        .task(id: navState.isRuntimeSetupShown) {
            guard !ProcessInfo.isRunningUnitTests else { return }
            let shouldForce = hadShownSetupSheet && !navState.isRuntimeSetupShown
            hadShownSetupSheet = navState.isRuntimeSetupShown
            await dependencies.containerRuntime.refreshPreflightIfNeeded(force: shouldForce)
        }
    }

    private func footerButton(
        _ systemImage: String,
        titleKey: String,
        tint: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            StudioRailFooterIcon(systemImage: systemImage, tint: tint)
        }
        .buttonStyle(.plain)
        .help(Text(LocalizedStringKey(titleKey)))
        .accessibilityLabel(Text(LocalizedStringKey(titleKey)))
    }
}

private struct StudioRailFooterIcon: View {
    let systemImage: String
    let tint: Color

    @State private var isHovered = false

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(tint)
            .frame(width: 34, height: 28)
            .background(Capsule().fill(Color.primary.opacity(isHovered ? 0.13 : 0.06)))
            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
            .contentShape(Capsule())
            .onHover { isHovered = $0 }
    }
}
