//
//  StudioAppStageView.swift
//  PlayCover
//
//  App Stage: the full-canvas per-app studio. Hero header with live metrics, a grouped
//  Live ▸ Health ▸ Setup tab strip (⌘1…⌘9) and registry-provided tab content.
//

import SwiftUI

struct StudioAppStageView: View {
    @Environment(AppNavigationState.self) private var navState
    @Environment(\.locale) private var locale

    var app: PlayApp
    var settings: AppSettings
    @Bindable var shell: StudioShellState
    let registry: MCWorkspaceModuleRegistry

    @State private var hasPlayTools = true
    @State private var blockingTask: StudioBlockingTask = .none
    @State private var showResetConfirm = false

    private var tabs: [MCStageTabDescriptor] { registry.tabs(for: app) }

    private var selectedTab: MCStageTabDescriptor? {
        tabs.first { $0.id == shell.stageTabID } ?? tabs.first
    }

    var body: some View {
        VStack(spacing: 0) {
            StudioStageHeader(app: app, settings: settings)
                .padding(.horizontal, MCSpacing.xLarge)
                .padding(.top, MCSpacing.medium)
            StudioStageTabStrip(tabs: tabs, selectedID: selectedTab?.id) { tabID in
                withAnimation(.snappy(duration: 0.18)) {
                    shell.selectStageTab(tabID, navState: navState)
                }
            }
            .padding(.horizontal, MCSpacing.large)
            .padding(.vertical, MCSpacing.small)
            Divider().opacity(0.5)
            banners
            tabContent
        }
        .background { MCCanvasBackdrop() }
        .task(id: app.url) { hasPlayTools = app.hasPlayToolsCached }
        .onDisappear { app.settings.flush() }
        .alert("config.resetTitle", isPresented: $showResetConfirm) {
            Button("button.Cancel", role: .cancel) {}
            Button("settings.resetSettings", role: .destructive) {
                app.settings.reset()
                PlayCoverDiagnostics.showToast(
                    toastType: .notice,
                    toastDetails: MCLocalizer.localized("settings.resetSettingsCompleted", locale: locale)
                )
            }
        } message: {
            Text(verbatim: MCLocalizer.format("config.resetMessage", locale: locale, app.name))
        }
        .accessibilityIdentifier("studio.stage")
    }

    private var context: MCStageContext {
        let shell = shell
        let navState = navState
        return MCStageContext(
            app: app,
            settings: settings,
            hasPlayTools: $hasPlayTools,
            blockingTask: $blockingTask,
            currentSection: shell.configureSection,
            sectionNonce: shell.configureSectionNonce,
            selectTab: { tab, section in
                withAnimation(.snappy(duration: 0.18)) {
                    shell.selectStageTab(tab, section: section, navState: navState)
                }
            },
            requestReset: { showResetConfirm = true }
        )
    }

    @ViewBuilder
    private var banners: some View {
        if app.isRunning && !app.restartRequiredChanges.isEmpty && shell.stageTabID != StudioStageTabID.run {
            StudioRestartBanner(app: app)
        }
        if blockingTask == .playTools {
            HStack(spacing: MCSpacing.small) {
                ProgressView().controlSize(.small)
                Text("config.playtools.busyBanner").font(.callout.weight(.medium))
                Spacer(minLength: 0)
            }
            .padding(.horizontal, MCSpacing.large)
            .padding(.vertical, MCSpacing.small)
            .background(Color.accentColor.opacity(0.10))
        }
        if !hasPlayTools {
            HStack(spacing: MCSpacing.small) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text("settings.noPlayTools").font(.callout.weight(.semibold))
                    Text("inspector.noPlayToolsNote")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer(minLength: MCSpacing.small)
                Button("config.pane.plugins") {
                    context.selectTab(StudioStageTabID.configure, StudioConfigureSection.plugins.rawValue)
                }
                .buttonStyle(.mcSecondary)
            }
            .padding(.horizontal, MCSpacing.large)
            .padding(.vertical, MCSpacing.small)
            .background(Color.orange.opacity(0.10))
        }
    }

    @ViewBuilder
    private var tabContent: some View {
        if let tab = selectedTab {
            tab.makeContent(context)
                .disabled(tab.requiresPlayTools && !hasPlayTools)
                .disabled(blockingTask != .none && blockingTask != .playTools)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .id(tab.id)
        } else {
            MCEmptyState(systemImage: "square.dashed", titleKey: "studio.module.unavailable.title", tone: .neutral)
        }
    }
}

/// Compact "restart to apply" strip shown above non-Run tabs.
struct StudioRestartBanner: View {
    @Environment(\.locale) private var locale
    var app: PlayApp

    var body: some View {
        HStack(spacing: MCSpacing.small) {
            Image(systemName: "arrow.clockwise.circle.fill")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            Text(verbatim: MCLocalizer.format("restart.bannerTitle", locale: locale, app.restartRequiredChanges.count))
                .font(.callout.weight(.semibold))
                .lineLimit(1)
            Spacer(minLength: MCSpacing.small)
            Button("action.restartSafeMode") { Task { await app.restart(safeModeOneShot: true) } }
                .buttonStyle(.mcSecondary)
            Button("action.restart") { Task { await app.restart() } }
                .buttonStyle(.mcProminent(tint: .orange))
        }
        .padding(.horizontal, MCSpacing.large)
        .padding(.vertical, MCSpacing.small)
        .background(Color.orange.opacity(0.12))
    }
}
