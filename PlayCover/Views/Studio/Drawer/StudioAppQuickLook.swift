//
//  StudioAppQuickLook.swift
//  PlayCover
//
//  Drawer Quick Look for an installed app: identity, run control, live digest and the
//  controls people reach for most — without leaving the current canvas.
//

import SwiftUI

struct StudioAppQuickLook: View {
    @Environment(AppNavigationState.self) private var navState

    var app: PlayApp
    @Bindable var settings: AppSettings
    let shell: StudioShellState

    private var hasPlayTools: Bool { app.hasPlayToolsCached }

    var body: some View {
        VStack(alignment: .leading, spacing: MCSpacing.medium) {
            header
            StudioLaunchControl(app: app)
            if navState.configTargetID != app.id {
                Button {
                    shell.openWorkbench(for: app, tabID: ConfigPane.overview.rawValue, navState: navState)
                } label: {
                    Label("studio.drawer.openStage", systemImage: "rectangle.inset.filled.and.person.filled")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.mcSecondary)
                .keyboardShortcut(.defaultAction)
            }
            StudioLiveStrip(app: app)
            if app.isRunning && !app.restartRequiredChanges.isEmpty {
                StudioRestartPendingCard(app: app)
            }
            if !hasPlayTools {
                MCNoteRow(text: Text("settings.noPlayTools"), tone: .caution) {
                    Button("config.pane.plugins") {
                        shell.openWorkbench(for: app, tabID: ConfigPane.plugins.rawValue, navState: navState)
                    }
                    .controlSize(.small)
                }
                .padding(.horizontal, MCSpacing.small)
                .mcSurface(.flat, tone: .caution, cornerRadius: MCRadius.control)
            }
            section("inspector.quickControls") {
                StudioQuickControls(app: app, settings: settings)
            }
            section("preset.section") {
                StudioPresetGrid(settings: settings)
                    .disabled(!hasPlayTools)
                if settings.settings.strictEmulationMode {
                    MCNoteRow("strict.banner.overviewNote", systemImage: "lock.fill")
                }
            }
            section("inspector.defaultKeymap") {
                StudioDefaultKeymapPicker(app: app)
            }
            MCBudgetMeter(
                budget: settings.settings.pixelBudget,
                compact: true,
                onFitToBudget: settings.settings.strictEmulationMode ? nil : { fitted in
                    settings.update { $0.customScaler = fitted }
                }
            )
            .padding(MCSpacing.medium)
            .mcSurface(.raised, cornerRadius: MCRadius.tile)
        }
    }

    private var header: some View {
        HStack(spacing: MCSpacing.medium) {
            AppIconView(app: app, size: 48, cornerRadius: 12)
            VStack(alignment: .leading, spacing: 3) {
                Text(app.name)
                    .font(.headline)
                    .lineLimit(2)
                Text(verbatim: "\(app.info.bundleIdentifier) · v\(app.info.bundleVersion)")
                    .font(MCTypography.captionMono)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                StudioAppStatusPills(app: app, settings: settings)
            }
            Spacer(minLength: 0)
        }
    }

    private func section<Content: View>(_ titleKey: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: MCSpacing.small) {
            Text(LocalizedStringKey(titleKey))
                .font(MCTypography.eyebrow)
                .textCase(.uppercase)
                .tracking(0.4)
                .foregroundStyle(.secondary)
            content()
        }
    }
}
