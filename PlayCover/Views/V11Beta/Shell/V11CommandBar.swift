//
//  V11CommandBar.swift
//  PlayCover
//
//  Unified Studio toolbar: breadcrumb, ⌘K palette trigger and global actions.
//

import SwiftUI

struct V11CommandBar: ToolbarContent {
    let shell: V11ShellState
    let registry: MCWorkspaceModuleRegistry

    var body: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            V11Breadcrumb(shell: shell, registry: registry)
        }
        ToolbarItem(placement: .principal) {
            V11PaletteTrigger(shell: shell)
        }
        ToolbarItemGroup(placement: .primaryAction) {
            V11ToolbarActions(shell: shell)
        }
    }
}

private struct V11ToolbarActions: View {
    @Environment(AppsVM.self) private var appsVM
    @Environment(AppNavigationState.self) private var navState
    @Environment(UpdaterViewModel.self) private var updaterViewModel: UpdaterViewModel?

    let shell: V11ShellState

    private var drawerAvailable: Bool {
        V11DrawerSubject.resolve(shell: shell, navState: navState, apps: appsVM.apps) != .none
    }

    var body: some View {
        if let updaterViewModel,
           let release = updaterViewModel.availableGitHubRelease {
            Button {
                updaterViewModel.presentGitHubUpdatePrompt()
            } label: {
                Label(release.tagName, systemImage: "arrow.down.circle.fill")
                    .foregroundStyle(Color.accentColor)
            }
            .help(String(
                format: NSLocalizedString("updates.github.statusAvailable", comment: ""),
                release.tagName
            ))
        }
        Button {
            navState.pendingImportIPATrigger = UUID()
        } label: {
            Label("playapp.add", systemImage: "plus")
        }
        .help("playapp.add")
        Button {
            navState.showInspector.toggle()
        } label: {
            Label("v11.drawer.toggle", systemImage: "sidebar.right")
        }
        .disabled(!drawerAvailable)
        .help("v11.drawer.toggle")
    }
}

struct V11Breadcrumb: View {
    @Environment(AppsVM.self) private var appsVM
    @Environment(StoreVM.self) private var storeVM
    @Environment(AppNavigationState.self) private var navState
    @Environment(\.locale) private var locale

    let shell: V11ShellState
    let registry: MCWorkspaceModuleRegistry

    private var stageApp: PlayApp? {
        guard let targetID = navState.configTargetID else { return nil }
        return appsVM.apps.first(where: { $0.id == targetID })
    }

    var body: some View {
        let title = V11Location.destinationTitle(
            shell.destination,
            storeVM: storeVM,
            registry: registry,
            locale: locale
        )
        HStack(spacing: MCSpacing.xSmall) {
            if let app = stageApp {
                Button {
                    app.settings.flush()
                    navState.closeConfiguration()
                } label: {
                    HStack(spacing: MCSpacing.xxSmall) {
                        Image(systemName: "chevron.left")
                            .font(.caption.weight(.bold))
                        Text(verbatim: title)
                    }
                    .font(.headline)
                    .foregroundStyle(.secondary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("sidebar.backToLibrary")
                .accessibilityLabel(Text("sidebar.backToLibrary"))
                Image(systemName: "chevron.compact.right")
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
                Text(verbatim: app.name)
                    .font(.headline)
                    .lineLimit(1)
            } else {
                Text(verbatim: title)
                    .font(.headline)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, MCSpacing.small)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("studio.breadcrumb")
    }
}

private struct V11PaletteTrigger: View {
    @Bindable var shell: V11ShellState

    var body: some View {
        Button {
            withAnimation(.snappy(duration: 0.18)) { shell.isPaletteShown.toggle() }
        } label: {
            HStack(spacing: MCSpacing.small) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                Text("v11.palette.trigger")
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: MCSpacing.small)
                MCKeycap(keys: "⌘K")
            }
            .font(.callout)
            .padding(.horizontal, MCSpacing.medium)
            .frame(minWidth: 180, idealWidth: 320, maxWidth: 360, minHeight: 26)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .keyboardShortcut("k", modifiers: .command)
        .help("v11.palette.trigger")
        .accessibilityLabel(Text("v11.palette.trigger"))
        .accessibilityIdentifier("studio.paletteTrigger")
    }
}
