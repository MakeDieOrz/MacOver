//
//  PlayCoverSettingsView.swift
//  PlayCover
//

import AppKit
import MacOverVPhone
import Sparkle
import SwiftUI
import UniformTypeIdentifiers

struct PlayCoverSettingsView: View {
    var updaterViewModel: UpdaterViewModel
    @Environment(StoreVM.self) var storeVM

    var body: some View {
        TabView {
            Tab("settings.tab.general", systemImage: "gearshape") {
                GeneralSettingsTab()
            }

            Tab("settings.tab.signing", systemImage: "lock.shield") {
                MCRuntimeSettingsTab()
            }

            Tab("preferences.tab.updates", systemImage: "square.and.arrow.down") {
                UpdateSettings(updaterViewModel: updaterViewModel)
            }

            Tab("preferences.tab.ipasource", systemImage: "list.bullet") {
                IPASourceSettings()
                    .environment(storeVM)
            }

            Tab("KeyCover", systemImage: "key.fill") {
                KeyCoverSettings()
            }

            Tab("preferences.tab.install", systemImage: "arrow.down.app") {
                InstallSettings()
            }

            Tab("preferences.tab.uninstall", systemImage: "trash.square") {
                UninstallSettings()
            }

            Tab("settings.tab.mcp", systemImage: "cpu") {
                MCPSettingsView()
            }
        }
        .frame(minWidth: 680, minHeight: 440)
        .background(settingsUpdateSheetHost)
    }

    private var settingsUpdateSheetHost: some View {
        Color.clear.sheet(
            isPresented: Binding(
                get: {
                    UpdaterViewModel.shouldPresentGitHubUpdateSheet(
                        showPrompt: updaterViewModel.showGitHubUpdatePrompt,
                        target: updaterViewModel.githubUpdatePresentationTarget,
                        host: .settingsWindow,
                        hasBlockingSheet: false
                    )
                },
                set: { newValue in
                    if !newValue {
                        updaterViewModel.dismissGitHubUpdatePrompt()
                    }
                }
            )
        ) {
            GitHubUpdateSheet(updaterViewModel: updaterViewModel)
        }
    }
}

private struct GeneralSettingsTab: View {
    @AppStorage("showMenuBarExtra") private var showMenuBarExtra = true

    var body: some View {
        Form {
            Section("settings.general.appearance") {
                Text("settings.general.glassNote")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Toggle("settings.general.menuBarExtra", isOn: $showMenuBarExtra)
            }

            StudioGeneralSettingsSections()
        }
        .formStyle(.grouped)
    }
}

private struct MCRuntimeSettingsTab: View {
    @Environment(MCContainerRuntimeCoordinator.self) private var runtime
    @Environment(\.locale) private var locale
    @AppStorage(AppDelegate.stopContainersOnQuitKey) private var stopContainersOnQuit = true
    @State private var report: MCHostPreflightReport?
    @State private var showPreflightInspector = false

    var body: some View {
        Form {
            Section("runtime.preflight.title") {
                LabeledContent("runtime.engine.catalyst.title") {
                    Text("runtime.engine.catalyst.badge")
                        .fontWeight(.medium)
                        .foregroundStyle(.green)
                }
                LabeledContent("runtime.preflight.researchGuests") {
                    if let report {
                        Text(LocalizedStringKey(report.researchGuestsAllowed ? "state.enabled" : "state.disabled"))
                            .fontWeight(.medium)
                            .foregroundStyle(report.researchGuestsAllowed ? .green : .orange)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                }
                LabeledContent("runtime.preflight.vphoneBundle") {
                    if let report {
                        Text(
                            verbatim: report.bundle?.bundlePath
                                ?? MCLocalizer.localized("runtime.preflight.bundleMissing", locale: locale)
                        )
                        .font(.caption)
                        .foregroundStyle(report.bundle != nil ? Color.primary : Color.orange)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                }
                HStack(spacing: 10) {
                    Button("runtime.preflight.openInspector") {
                        showPreflightInspector = true
                    }
                    .buttonStyle(.borderedProminent)

                    Button("containers.toolchain.selectBundle") {
                        chooseBundle()
                    }

                    Button("containers.cli.copyCommand") {
                        runtime.cliSymlinkCommand.copyToClipBoard()
                    }
                }
            }

            Section("containers.tab.containers") {
                Toggle("settings.runtime.stopContainersOnQuit", isOn: $stopContainersOnQuit)
                Text("settings.runtime.stopContainersOnQuit.note")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .task(id: showPreflightInspector) {
            let service = MCHostPreflightService()
            report = await service.check(runCLIPreflight: false)
        }
        .sheet(isPresented: $showPreflightInspector) {
            MCHostPreflightView(isPresented: $showPreflightInspector)
        }
    }

    private func chooseBundle() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.bundle, .unixExecutable]
        if panel.runModal() == .OK, let url = panel.url {
            Task {
                await runtime.selectBundle(at: url)
                let service = MCHostPreflightService()
                report = await service.check(runCLIPreflight: false)
            }
        }
    }
}
