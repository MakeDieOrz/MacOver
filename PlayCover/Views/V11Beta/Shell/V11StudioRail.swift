//
//  V11StudioRail.swift
//  PlayCover
//
//  Registry-driven glass navigation rail (replaces the 1.0-style sidebar list).
//

import PlayCoverSandbox
import SwiftUI

struct V11StudioRail: View {
    @Environment(PlayCoverDependencies.self) private var dependencies
    @Environment(AppsVM.self) private var appsVM
    @Environment(AppNavigationState.self) private var navState

    @Bindable var shell: V11ShellState
    let registry: MCWorkspaceModuleRegistry

    static func railID(for destination: MCWorkspaceDestination) -> String {
        switch destination {
        case .overview: return "overview"
        case .library: return "library"
        case .store: return "store"
        case .module(let moduleID): return "module:\(moduleID)"
        }
    }

    static func destination(forRailID railID: String) -> MCWorkspaceDestination? {
        switch railID {
        case "overview": return .overview
        case "library": return .library
        case "store": return .store(nil)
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
                id: "overview", titleKey: "v11.rail.overview", systemImage: "gauge.with.dots.needle.67percent",
                badge: attention, badgeTone: .caution
            ),
            MCRailItem(
                id: "library", titleKey: "v11.rail.library", systemImage: "square.grid.2x2",
                badge: running, badgeTone: .positive
            ),
            MCRailItem(id: "store", titleKey: "v11.rail.store", systemImage: "arrow.down.circle")
        ])
        let modules = registry.sidebarModules(in: .modules).map { module in
            MCRailItem(
                id: "module:\(module.id)",
                titleKey: module.railTitleKey,
                systemImage: module.systemImage,
                badge: module.badge?(dependencies)
            )
        }
        return modules.isEmpty
            ? [workspace]
            : [workspace, MCRailGroup(id: "modules", titleKey: MCSidebarSection.modules.titleKey, items: modules)]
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
            V11RailFooter()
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
        let candidate = "v11.rail.\(id.replacingOccurrences(of: ".", with: "_"))"
        let resolved = NSLocalizedString(candidate, comment: "")
        return resolved == candidate ? titleKey : candidate
    }
}

private struct V11RailFooter: View {
    @Environment(PlayCoverDependencies.self) private var dependencies
    @Environment(AppNavigationState.self) private var navState
    @Environment(\.mcRailExpanded) private var isExpanded

    @State private var signing: PrivilegePreFlightStatus?

    private var signingTone: MCTone {
        guard let signing else { return .neutral }
        if signing.sipDisabled && signing.amfiDisabledInRunningOS { return .info }
        if signing.sipDisabled && signing.amfiDisabledInNVRAM { return .caution }
        return .positive
    }

    private var signingKey: String {
        guard let signing else { return "v11.readiness.checking" }
        if signing.sipDisabled && signing.amfiDisabledInRunningOS { return "signing.capsule.native" }
        if signing.sipDisabled && signing.amfiDisabledInNVRAM { return "signing.capsule.reboot" }
        return "signing.capsule.playchain"
    }

    var body: some View {
        let layout = isExpanded
            ? AnyLayout(HStackLayout(spacing: MCSpacing.xSmall))
            : AnyLayout(VStackLayout(spacing: MCSpacing.xSmall))
        layout {
            footerButton("checkmark.shield.fill", titleKey: signingKey, tint: signingTone.color) {
                navState.isSigningSetupShown = true
            }
            footerButton(
                "rectangle.2.swap",
                titleKey: "uiMode.switchToClassic",
                tint: Color.primary.opacity(0.78)
            ) {
                dependencies.uiPreferences.toggleMode()
            }
            SettingsLink {
                V11RailFooterIcon(systemImage: "gearshape", tint: Color.primary.opacity(0.78))
            }
            .buttonStyle(.plain)
            .help("v11.rail.settings")
            .accessibilityLabel(Text("v11.rail.settings"))
        }
        .frame(maxWidth: .infinity)
        .task(id: navState.isSigningSetupShown) {
            guard !ProcessInfo.isRunningUnitTests else { return }
            signing = await Task.detached(priority: .utility) { SystemConfig.preFlightStatus() }.value
        }
    }

    private func footerButton(
        _ systemImage: String,
        titleKey: String,
        tint: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            V11RailFooterIcon(systemImage: systemImage, tint: tint)
        }
        .buttonStyle(.plain)
        .help(Text(LocalizedStringKey(titleKey)))
        .accessibilityLabel(Text(LocalizedStringKey(titleKey)))
    }
}

private struct V11RailFooterIcon: View {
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
