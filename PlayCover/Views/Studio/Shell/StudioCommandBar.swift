//
//  StudioCommandBar.swift
//  PlayCover
//
//  Unified Studio toolbar: breadcrumb, ⌘K palette trigger and global actions.
//

import SwiftUI

struct StudioCommandBar: ToolbarContent {
    let shell: StudioShellState
    let registry: MCWorkspaceModuleRegistry

    var body: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            StudioBreadcrumb(shell: shell, registry: registry)
        }
        ToolbarItem(placement: .principal) {
            StudioPaletteTrigger(shell: shell)
        }
        ToolbarItemGroup(placement: .primaryAction) {
            StudioToolbarActions(shell: shell)
        }
    }
}

private struct StudioToolbarActions: View {
    @Environment(AppsVM.self) private var appsVM
    @Environment(AppNavigationState.self) private var navState
    @Environment(MCContainerRuntimeCoordinator.self) private var containerRuntime: MCContainerRuntimeCoordinator?
    @Environment(UpdaterViewModel.self) private var updaterViewModel: UpdaterViewModel?

    let shell: StudioShellState

    private var drawerAvailable: Bool {
        StudioDrawerSubject.resolve(shell: shell, navState: navState, apps: appsVM.apps) != .none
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
        if containerRuntime?.isVPhoneInstalled == true {
            Button {
                navState.isInstallContainerIPASheetShown = true
            } label: {
                Label("studio.library.installToContainer", systemImage: "shippingbox.fill")
            }
            .help("studio.library.installToContainer")
        }
        Button {
            navState.showInspector.toggle()
        } label: {
            Label("studio.drawer.toggle", systemImage: "sidebar.right")
        }
        .disabled(!drawerAvailable)
        .help("studio.drawer.toggle")
    }
}

struct StudioBreadcrumb: View {
    @Environment(AppsVM.self) private var appsVM
    @Environment(StoreVM.self) private var storeVM
    @Environment(AppNavigationState.self) private var navState
    @Environment(\.locale) private var locale

    let shell: StudioShellState
    let registry: MCWorkspaceModuleRegistry

    private var stageApp: PlayApp? {
        guard let targetID = navState.configTargetID else { return nil }
        return appsVM.apps.first(where: { $0.id == targetID })
    }

    var body: some View {
        let title = StudioLocation.destinationTitle(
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

private struct StudioPaletteTrigger: View {
    @Bindable var shell: StudioShellState

    var body: some View {
        Button {
            withAnimation(.snappy(duration: 0.18)) { shell.isPaletteShown.toggle() }
        } label: {
            HStack(spacing: MCSpacing.small) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                Text("studio.palette.trigger")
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
        .help("studio.palette.trigger")
        .accessibilityLabel(Text("studio.palette.trigger"))
        .accessibilityIdentifier("studio.paletteTrigger")
    }
}
