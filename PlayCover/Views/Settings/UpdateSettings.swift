//
//  UpdateSettings.swift
//  PlayCover
//

import PlayCoverCore
import Sparkle
import SwiftUI

struct UpdateSettings: View {
    var updaterViewModel: UpdaterViewModel
    @State private var showRemoveLocalCertConfirm = false

    var body: some View {
        @Bindable var updaterViewModel = updaterViewModel
        MCMasonryLayout(minColumnWidth: 340, spacing: MCSpacing.large) {
            MCSettingCard(titleKey: "preferences.tab.updates", systemImage: "arrow.down.circle") {
                if updaterViewModel.shouldUseSparkleUpdater {
                    MCToggleRow(
                        titleKey: "preferences.toggle.automaticUpdates",
                        isOn: $updaterViewModel.automaticallyCheckForUpdates
                    )
                } else {
                    MCToggleRow(
                        titleKey: "preferences.toggle.automaticUpdates",
                        isOn: $updaterViewModel.automaticallyCheckGitHubReleases
                    )
                }
                MCRowDivider()
                MCSettingRow("updates.channel.label") {
                    Picker("", selection: $updaterViewModel.releaseChannel) {
                        Text("updates.channel.stable").tag(MacOverReleaseChannel.stable)
                        Text("updates.channel.prerelease").tag(MacOverReleaseChannel.prerelease)
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(maxWidth: 180)
                }

                if updaterViewModel.releaseChannel == .prerelease {
                    MCNoteRow("updates.channel.prereleaseNote", tone: .info)
                }
                MCRowDivider()
                HStack(spacing: MCSpacing.small) {
                    Button("preferences.button.checkForUpdates") {
                        updaterViewModel.checkForUpdates(presentationTarget: .mainWindow)
                    }
                    .buttonStyle(.mcProminent)
                    .disabled(!updaterViewModel.effectiveCanCheckForUpdates)

                    if updaterViewModel.shouldUseSparkleUpdater {
                        Button("updates.github.checkFallback") {
                            updaterViewModel.checkGitHubReleasesManual(presentationTarget: .mainWindow)
                        }
                        .buttonStyle(.mcSecondary)
                        .disabled(!updaterViewModel.canCheckGitHubReleases)
                    }

                    if updaterViewModel.isCheckingGitHubUpdates {
                        ProgressView()
                            .controlSize(.small)
                    }

                    Spacer(minLength: 0)

                    Text(verbatim: "v\(updaterViewModel.currentAppVersion)")
                        .font(MCTypography.captionMono)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, MCSpacing.xSmall)

                if let release = updaterViewModel.availableGitHubRelease {
                    MCRowDivider()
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
                            updaterViewModel.presentGitHubUpdatePrompt(target: .mainWindow)
                        }
                        .buttonStyle(.mcProminent)
                    }
                    .padding(.vertical, MCSpacing.xSmall)
                } else if let status = updaterViewModel.githubUpdateStatusMessage {
                    MCRowDivider()
                    MCNoteRow(
                        verbatim: status,
                        tone: updaterViewModel.githubUpdateStatusIsError ? .caution : .neutral,
                        systemImage: updaterViewModel.githubUpdateStatusIsError
                            ? "exclamationmark.triangle"
                            : "checkmark.circle"
                    )
                }

                MCRowDivider()
                if updaterViewModel.isUpdateVerificationConfigured {
                    MCNoteRow(
                        "updates.sparkle.eddsaVerified",
                        tone: .positive,
                        systemImage: "checkmark.seal.fill"
                    )
                } else {
                    MCNoteRow(
                        "updates.github.adHocNote",
                        tone: .neutral,
                        systemImage: "arrow.triangle.2.circlepath.circle"
                    )
                }

                switch updaterViewModel.homebrewEnvironment.status {
                case .managedByHomebrew:
                    MCRowDivider()
                    MCNoteRow(
                        "updates.homebrew.settingsManagedNote",
                        tone: .neutral,
                        systemImage: "shippingbox.fill"
                    )
                case .brewAvailableNotManaged:
                    MCRowDivider()
                    MCNoteRow(
                        "updates.homebrew.settingsAvailableNote",
                        tone: .neutral,
                        systemImage: "sparkles"
                    )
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
                    .padding(.top, MCSpacing.xSmall)
                }
            }

            MCSettingCard(
                titleKey: "updates.localSigning.section",
                subtitleKey: "updates.localSigning.description",
                systemImage: localSigningIcon,
                tone: localSigningTone
            ) {
                MCSettingRow("settings.tab.signing") {
                    HStack(spacing: MCSpacing.small) {
                        switch updaterViewModel.localSigningStatus.state {
                        case .notConfigured:
                            Text("updates.localSigning.statusNotConfigured")
                                .foregroundStyle(.secondary)
                        case .certificateReadyNeedsResign:
                            Text("updates.localSigning.statusNeedsResign")
                                .foregroundStyle(.orange)
                        case .active:
                            Text("updates.localSigning.statusActive")
                                .foregroundStyle(.green)
                        }
                        if let sha = updaterViewModel.localSigningStatus.identitySHA1 {
                            Text(verbatim: String(sha.prefix(8)))
                                .font(MCTypography.captionMono)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                MCRowDivider()
                HStack(spacing: MCSpacing.small) {
                    switch updaterViewModel.localSigningStatus.state {
                    case .notConfigured:
                        Button("updates.localSigning.enableButton") {
                            updaterViewModel.enableLocalSigning()
                        }
                        .buttonStyle(.mcProminent)
                        .disabled(updaterViewModel.isUpdatingLocalSigning)
                    case .certificateReadyNeedsResign, .active:
                        Button("updates.localSigning.resignButton") {
                            updaterViewModel.resignInstalledApp()
                        }
                        .buttonStyle(.mcSecondary)
                        .disabled(updaterViewModel.isUpdatingLocalSigning)
                        Spacer(minLength: 0)
                        Button("updates.localSigning.removeButton", role: .destructive) {
                            showRemoveLocalCertConfirm = true
                        }
                        .buttonStyle(.mcSecondary)
                        .disabled(updaterViewModel.isUpdatingLocalSigning)
                    }

                    if updaterViewModel.isUpdatingLocalSigning {
                        ProgressView()
                            .controlSize(.small)
                    }
                }
                .padding(.vertical, MCSpacing.xSmall)

                if let msg = updaterViewModel.localSigningMessage, !msg.isEmpty {
                    MCRowDivider()
                    MCNoteRow(
                        verbatim: msg,
                        tone: updaterViewModel.localSigningMessageIsError ? .caution : .neutral,
                        systemImage: updaterViewModel.localSigningMessageIsError
                            ? "exclamationmark.triangle"
                            : "checkmark.circle"
                    )
                }

                if updaterViewModel.localSigningRequiresRelaunch {
                    MCRowDivider()
                    MCNoteRow("updates.localSigning.relaunchHint", tone: .accent)
                }
            }
        }
        .onAppear {
            updaterViewModel.refreshHomebrewEnvironment()
            updaterViewModel.refreshLocalSigningStatus()
        }
        .confirmationDialog(
            "updates.localSigning.removeConfirmTitle",
            isPresented: $showRemoveLocalCertConfirm,
            titleVisibility: .visible
        ) {
            Button("updates.localSigning.removeButton", role: .destructive) {
                updaterViewModel.removeLocalSigning()
            }
        } message: {
            Text("updates.localSigning.removeConfirmMessage")
        }
    }

    private var localSigningIcon: String {
        switch updaterViewModel.localSigningStatus.state {
        case .active:
            return "checkmark.shield.fill"
        case .certificateReadyNeedsResign:
            return "exclamationmark.shield.fill"
        case .notConfigured:
            return "shield"
        }
    }

    private var localSigningTone: MCTone {
        switch updaterViewModel.localSigningStatus.state {
        case .active:
            return .positive
        case .certificateReadyNeedsResign:
            return .caution
        case .notConfigured:
            return .neutral
        }
    }
}
