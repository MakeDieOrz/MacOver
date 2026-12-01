//
//  GitHubUpdateSheet.swift
//  PlayCover
//
//  Prompts users to upgrade when a newer GitHub Release is published.
//

import PlayCoverCore
import SwiftUI

struct GitHubUpdateSheet: View {
    var updaterViewModel: UpdaterViewModel

    var body: some View {
        if let release = updaterViewModel.availableGitHubRelease {
            let notes = GitHubReleaseUpdateParser.localizedNotesSummary(
                from: release.body,
                localeIdentifier: Locale.current.identifier
            )
            VStack(alignment: .leading, spacing: MCSpacing.large) {
                HStack(alignment: .center, spacing: MCSpacing.medium) {
                    Image(nsImage: NSApplication.shared.applicationIconImage)
                        .resizable()
                        .frame(width: 52, height: 52)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(String(
                            format: NSLocalizedString("updates.github.sheetTitle", comment: ""),
                            release.version
                        ))
                        .font(.title3.weight(.semibold))
                        Text(String(
                            format: NSLocalizedString("updates.github.sheetSubtitle", comment: ""),
                            updaterViewModel.currentAppVersion,
                            release.tagName
                        ))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    MCStatusPill(verbatim: release.tagName, tone: .accent, systemImage: "arrow.down.circle.fill")
                }

                VStack(alignment: .leading, spacing: MCSpacing.xSmall) {
                    Text("updates.github.releaseNotesHeading")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ScrollView {
                        Text(verbatim: notes.isEmpty ? release.title : notes)
                            .font(.callout)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(MCSpacing.medium)
                    }
                    .frame(minHeight: 160, maxHeight: 280)
                    .background(
                        RoundedRectangle(cornerRadius: MCRadius.card, style: .continuous)
                            .fill(Color.primary.opacity(0.05))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: MCRadius.card, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
                    )
                }

                HStack(spacing: MCSpacing.small) {
                    Button("updates.github.skipVersion") {
                        updaterViewModel.skipCurrentGitHubRelease()
                    }
                    .buttonStyle(.mcSecondary)

                    Button("updates.github.later") {
                        updaterViewModel.dismissGitHubUpdatePrompt()
                    }
                    .buttonStyle(.mcSecondary)
                    .keyboardShortcut(.cancelAction)

                    Spacer(minLength: 0)

                    Button("updates.github.viewRelease") {
                        updaterViewModel.openGitHubReleasePage()
                    }
                    .buttonStyle(.mcSecondary)

                    Button {
                        updaterViewModel.openGitHubDMGDownload()
                    } label: {
                        Label("updates.github.downloadDMG", systemImage: "arrow.down.circle.fill")
                    }
                    .buttonStyle(.mcProminent)
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(MCSpacing.xLarge)
            .frame(width: 560)
        }
    }
}
