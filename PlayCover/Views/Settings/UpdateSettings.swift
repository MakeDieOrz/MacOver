//
//  UpdateSettings.swift
//  PlayCover
//

import PlayCoverCore
import Sparkle
import SwiftUI

struct UpdateSettings: View {
    var updaterViewModel: UpdaterViewModel

    var body: some View {
        @Bindable var updaterViewModel = updaterViewModel
        Form {
            Section {
                if updaterViewModel.isUpdateVerificationConfigured {
                    Toggle(
                        "preferences.toggle.automaticUpdates",
                        isOn: $updaterViewModel.automaticallyCheckForUpdates
                    )
                } else {
                    Toggle(
                        "preferences.toggle.automaticUpdates",
                        isOn: $updaterViewModel.automaticallyCheckGitHubReleases
                    )
                }

                HStack(spacing: MCSpacing.medium) {
                    Button("preferences.button.checkForUpdates") {
                        updaterViewModel.checkForUpdates(presentationTarget: .settingsWindow)
                    }
                    .disabled(!updaterViewModel.effectiveCanCheckForUpdates)

                    if updaterViewModel.isCheckingGitHubUpdates {
                        ProgressView()
                            .controlSize(.small)
                    }

                    Spacer(minLength: 0)

                    Text(verbatim: "v\(updaterViewModel.currentAppVersion)")
                        .font(MCTypography.captionMono)
                        .foregroundStyle(.secondary)
                }

                if let release = updaterViewModel.availableGitHubRelease,
                   !updaterViewModel.isUpdateVerificationConfigured {
                    HStack(spacing: MCSpacing.small) {
                        Label(
                            String(
                                format: NSLocalizedString("updates.github.statusAvailable", comment: ""),
                                release.tagName
                            ),
                            systemImage: "arrow.down.circle.fill"
                        )
                        .foregroundStyle(Color.accentColor)
                        .font(.callout.weight(.medium))
                        Spacer(minLength: 0)
                        Button("updates.github.viewUpdate") {
                            updaterViewModel.presentGitHubUpdatePrompt(target: .settingsWindow)
                        }
                        .buttonStyle(.mcProminent)
                    }
                } else if let status = updaterViewModel.githubUpdateStatusMessage,
                          !updaterViewModel.isUpdateVerificationConfigured {
                    Label(
                        status,
                        systemImage: updaterViewModel.githubUpdateStatusIsError
                            ? "exclamationmark.triangle"
                            : "checkmark.circle"
                    )
                    .font(.caption)
                    .foregroundStyle(updaterViewModel.githubUpdateStatusIsError ? Color.orange : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }

                if !updaterViewModel.isUpdateVerificationConfigured {
                    Label("updates.github.adHocNote", systemImage: "arrow.triangle.2.circlepath.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    switch updaterViewModel.homebrewEnvironment.status {
                    case .managedByHomebrew:
                        Label("updates.homebrew.settingsManagedNote", systemImage: "shippingbox.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    case .brewAvailableNotManaged:
                        Label("updates.homebrew.settingsAvailableNote", systemImage: "sparkles")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    case .brewUnavailable:
                        EmptyView()
                    }

                    if updaterViewModel.lastHomebrewFailureReport != nil,
                       updaterViewModel.hasHomebrewUpdateLogFile {
                        HStack {
                            Spacer(minLength: 0)
                            Button("updates.homebrew.revealLog") {
                                updaterViewModel.openHomebrewUpdateLog()
                            }
                            .buttonStyle(.mcSecondary)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .background(updateSheetHost)
        .onAppear {
            updaterViewModel.refreshHomebrewEnvironment()
        }
    }

    private var updateSheetHost: some View {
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
