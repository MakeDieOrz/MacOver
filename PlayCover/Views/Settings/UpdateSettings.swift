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
        Form {
            Section {
                if updaterViewModel.shouldUseSparkleUpdater {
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

                Picker("updates.channel.label", selection: $updaterViewModel.releaseChannel) {
                    Text("updates.channel.stable").tag(MacOverReleaseChannel.stable)
                    Text("updates.channel.prerelease").tag(MacOverReleaseChannel.prerelease)
                }

                if updaterViewModel.releaseChannel == .prerelease {
                    Text("updates.channel.prereleaseNote")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: MCSpacing.medium) {
                    Button("preferences.button.checkForUpdates") {
                        updaterViewModel.checkForUpdates(presentationTarget: .settingsWindow)
                    }
                    .disabled(!updaterViewModel.effectiveCanCheckForUpdates)

                    if updaterViewModel.shouldUseSparkleUpdater {
                        Button("updates.github.checkFallback") {
                            updaterViewModel.checkGitHubReleasesManual(presentationTarget: .settingsWindow)
                        }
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

                if let release = updaterViewModel.availableGitHubRelease {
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
                } else if let status = updaterViewModel.githubUpdateStatusMessage {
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

                if updaterViewModel.isUpdateVerificationConfigured {
                    Label("updates.sparkle.eddsaVerified", systemImage: "checkmark.seal.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Label("updates.github.adHocNote", systemImage: "arrow.triangle.2.circlepath.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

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

            Section("updates.localSigning.section") {
                HStack(spacing: MCSpacing.small) {
                    Label {
                        switch updaterViewModel.localSigningStatus.state {
                        case .notConfigured:
                            Text("updates.localSigning.statusNotConfigured")
                        case .certificateReadyNeedsResign:
                            Text("updates.localSigning.statusNeedsResign")
                        case .active:
                            Text("updates.localSigning.statusActive")
                        }
                    } icon: {
                        Image(systemName: localSigningIcon)
                            .foregroundStyle(localSigningColor)
                    }
                    Spacer(minLength: 0)
                    if let sha = updaterViewModel.localSigningStatus.identitySHA1 {
                        Text(verbatim: String(sha.prefix(8)))
                            .font(MCTypography.captionMono)
                            .foregroundStyle(.secondary)
                    }
                }

                Text("updates.localSigning.description")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: MCSpacing.small) {
                    switch updaterViewModel.localSigningStatus.state {
                    case .notConfigured:
                        Button("updates.localSigning.enableButton") {
                            updaterViewModel.enableLocalSigning()
                        }
                        .disabled(updaterViewModel.isUpdatingLocalSigning)
                    case .certificateReadyNeedsResign:
                        Button("updates.localSigning.resignButton") {
                            updaterViewModel.resignInstalledApp()
                        }
                        .disabled(updaterViewModel.isUpdatingLocalSigning)
                        Spacer(minLength: 0)
                        Button("updates.localSigning.removeButton", role: .destructive) {
                            showRemoveLocalCertConfirm = true
                        }
                        .disabled(updaterViewModel.isUpdatingLocalSigning)
                    case .active:
                        Button("updates.localSigning.resignButton") {
                            updaterViewModel.resignInstalledApp()
                        }
                        .disabled(updaterViewModel.isUpdatingLocalSigning)
                        Spacer(minLength: 0)
                        Button("updates.localSigning.removeButton", role: .destructive) {
                            showRemoveLocalCertConfirm = true
                        }
                        .disabled(updaterViewModel.isUpdatingLocalSigning)
                    }

                    if updaterViewModel.isUpdatingLocalSigning {
                        ProgressView()
                            .controlSize(.small)
                    }
                }

                if let msg = updaterViewModel.localSigningMessage, !msg.isEmpty {
                    Label(
                        msg,
                        systemImage: updaterViewModel.localSigningMessageIsError
                            ? "exclamationmark.triangle"
                            : "checkmark.circle"
                    )
                    .font(.caption)
                    .foregroundStyle(updaterViewModel.localSigningMessageIsError ? Color.orange : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }

                if updaterViewModel.localSigningRequiresRelaunch {
                    Text("updates.localSigning.relaunchHint")
                        .font(.caption)
                        .foregroundStyle(Color.accentColor)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .formStyle(.grouped)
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

    private var localSigningColor: Color {
        switch updaterViewModel.localSigningStatus.state {
        case .active:
            return .green
        case .certificateReadyNeedsResign:
            return .orange
        case .notConfigured:
            return .secondary
        }
    }
}
