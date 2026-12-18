//
//  KeyCoverSettings.swift
//  PlayCover
//
//  Created by Venti on 31/01/2023.
//

import SwiftUI

struct KeyCoverSettings: View {
    @State private var keyCoverInitialSetupShown = false
    @State private var keyCoverUpdatePasswordShown = false
    @State private var keyCoverRemovalViewShown = false
    @State private var showForceResetAlert = false

    @Environment(PlayCoverDependencies.self) var dependencies
    @Environment(KeyCoverPreferences.self) var keyCoverPreferences
    @Environment(KeyCoverObservable.self) var keyCoverObserved

    private var statusTextKey: LocalizedStringKey {
        guard keyCoverObserved.keyCoverEnabled else { return "state.disabled" }
        return keyCoverPreferences.keyCoverEnabled == .selfGeneratedPassword
            ? "keycover.status.managedPassword"
            : "keycover.status.userPassword"
    }

    var body: some View {
        @Bindable var keyCoverPreferences = keyCoverPreferences
        MCMasonryLayout(minColumnWidth: 340, spacing: MCSpacing.large) {
            MCSettingCard(
                titleKey: "KeyCover",
                systemImage: "key.fill",
                tone: keyCoverObserved.keyCoverEnabled ? .positive : .neutral
            ) {
                MCSettingRow("keycover.status.title") {
                    HStack(spacing: MCSpacing.small) {
                        Text(statusTextKey)
                            .fontWeight(.medium)
                            .foregroundStyle(keyCoverObserved.keyCoverEnabled ? .green : .secondary)

                        if keyCoverObserved.keyCoverEnabled {
                            Button("button.Reset") {
                                keyCoverRemovalViewShown = true
                            }
                            .buttonStyle(.mcSecondary)
                        } else {
                            Button("button.Enable") {
                                keyCoverInitialSetupShown = true
                            }
                            .buttonStyle(.mcProminent)
                        }
                    }
                }
                MCSettingRow("keycover.status.chainCount") {
                    HStack(spacing: MCSpacing.small) {
                        Text(String(
                            format: NSLocalizedString("keycover.status.unlockedCount %@ %@", comment: ""),
                            "\(keyCoverObserved.unlockedCount)",
                            "\(keyCoverObserved.keychains.count)"
                        ))
                        .font(MCTypography.captionMono)
                        .foregroundStyle(.secondary)

                        Button("keycover.button.lockAll") {
                            let runningIDs = dependencies.runningAppsMonitor.activeBundleIdentifiers
                            dependencies.keyCover.lockAllChainsAsync(excluding: runningIDs)
                        }
                        .buttonStyle(.mcSecondary)
                        .disabled(!keyCoverObserved.keyCoverEnabled)
                    }
                }
            }

            MCSettingCard(titleKey: "settings.section.security", systemImage: "lock.shield") {
                MCToggleRow(
                    titleKey: "keycover.toggle.startupPrompt",
                    isOn: $keyCoverPreferences.promptForKeyCoverPasswordAtLaunch
                )
                .help("keycover.toggle.startupPrompt.help")
                HStack(spacing: MCSpacing.small) {
                    Button("keycover.button.changePassword") {
                        keyCoverUpdatePasswordShown = true
                    }
                    .buttonStyle(.mcSecondary)
                    .disabled(!keyCoverObserved.keyCoverEnabled)

                    Spacer(minLength: 0)

                    if keyCoverObserved.keyCoverEnabled {
                        Button("keycover.forceReset.confirm", role: .destructive) {
                            showForceResetAlert = true
                        }
                        .buttonStyle(.mcSecondary)
                    }
                }
                .padding(.top, MCSpacing.small)
            }
        }
        .sheet(isPresented: $keyCoverInitialSetupShown) {
            KeyCoverInitialSetupView(isPresented: $keyCoverInitialSetupShown)
                .environment(dependencies)
        }
        .sheet(isPresented: $keyCoverUpdatePasswordShown) {
            KeyCoverUpdatePasswordView(isPresented: $keyCoverUpdatePasswordShown)
                .environment(dependencies)
        }
        .sheet(isPresented: $keyCoverRemovalViewShown) {
            KeyCoverRemovalView(isPresented: $keyCoverRemovalViewShown)
                .environment(dependencies)
        }
        .alert("keycover.forceReset.title", isPresented: $showForceResetAlert) {
            Button("keycover.forceReset.confirm", role: .destructive) {
                let passwordStore = dependencies.keyCoverPassword
                Task.detached(priority: .userInitiated) {
                    passwordStore.forceResetKeyCoverPassword()
                }
            }
            Button("button.Cancel", role: .cancel) {}
        } message: {
            Text("keycover.forceReset.message")
        }
    }
}

struct KeyCoverSettings_Previews: PreviewProvider {
    static var previews: some View {
        KeyCoverSettings()
    }
}
