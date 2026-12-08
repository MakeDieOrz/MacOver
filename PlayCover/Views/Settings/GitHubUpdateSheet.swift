//
//  GitHubUpdateSheet.swift
//  PlayCover
//
//  Prompts users to upgrade when a newer GitHub Release is published.
//

import PlayCoverCore
import SwiftUI

struct GitHubUpdateSheet: View {
    @Environment(\.locale) private var locale
    @State private var showUpdateDetails = false
    var updaterViewModel: UpdaterViewModel

    var body: some View {
        if let release = updaterViewModel.availableGitHubRelease {
            VStack(alignment: .leading, spacing: MCSpacing.large) {
                headerSection(release: release)

                if updaterViewModel.isHomebrewUpdating {
                    updatingProgressSection(release: release)
                } else {
                    releaseNotesSection(release: release)
                    homebrewStatusAndAlertsSection
                    actionButtonsSection
                }
            }
            .padding(MCSpacing.xLarge)
            .frame(width: 560)
            .interactiveDismissDisabled(
                updaterViewModel.isHomebrewUpdating
                    && updaterViewModel.homebrewUpdateStage != .handingOffToInstaller
            )
            .onAppear {
                updaterViewModel.refreshHomebrewEnvironment()
            }
        }
    }

    private func headerSection(release: GitHubReleaseInfo) -> some View {
        HStack(alignment: .center, spacing: MCSpacing.medium) {
            Image(nsImage: NSApplication.shared.applicationIconImage)
                .resizable()
                .frame(width: 52, height: 52)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            VStack(alignment: .leading, spacing: 4) {
                Text(MCLocalizer.format("updates.github.sheetTitle", locale: locale, release.version))
                    .font(.title3.weight(.semibold))
                Text(MCLocalizer.format(
                    "updates.github.sheetSubtitle",
                    locale: locale,
                    updaterViewModel.currentAppVersion,
                    release.tagName
                ))
                .font(.callout)
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if release.isPrerelease {
                MCStatusPill("updates.channel.prereleaseBadge", tone: .caution)
            }
            MCStatusPill(verbatim: release.tagName, tone: .accent, systemImage: "arrow.down.circle.fill")
        }
    }

    private func releaseNotesSection(release: GitHubReleaseInfo) -> some View {
        let effectiveLocale = Bundle.main.preferredLocalizations.first
            ?? Locale.preferredLanguages.first
            ?? locale.identifier
        let notes = GitHubReleaseUpdateParser.localizedNotesSummary(
            from: release.body,
            localeIdentifier: effectiveLocale
        )
        let displayNotes = notes.isEmpty ? release.title : notes
        return VStack(alignment: .leading, spacing: MCSpacing.xSmall) {
            Text("updates.github.releaseNotesHeading")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ScrollView {
                GitHubReleaseNotesMarkdownView(
                    markdown: displayNotes,
                    releaseTag: release.tagName
                )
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
    }

    @ViewBuilder
    private var homebrewStatusAndAlertsSection: some View {
        if updaterViewModel.homebrewRequiresTapTrust {
            infoCard(
                icon: "checkmark.shield.fill",
                tint: .accentColor,
                titleKey: "updates.homebrew.trustTitle",
                bodyKey: "updates.homebrew.trustDescription"
            )
        } else if updaterViewModel.homebrewEnvironment.status != .brewUnavailable {
            switch updaterViewModel.homebrewEnvironment.status {
            case .managedByHomebrew:
                if updaterViewModel.homebrewEnvironment.isApplicationsWritable {
                    infoCard(
                        icon: "shippingbox.fill",
                        tint: .secondary,
                        titleKey: nil,
                        bodyKey: "updates.homebrew.managedBanner",
                        warningKey: updaterViewModel.homebrewEnvironment.isRunningOutsideApplications
                            ? "updates.homebrew.outsideApplicationsNote"
                            : nil
                    )
                } else {
                    infoCard(
                        icon: "exclamationmark.triangle.fill",
                        tint: .orange,
                        titleKey: nil,
                        bodyKey: "updates.homebrew.notWritableNote"
                    )
                }
            case .brewAvailableNotManaged:
                if updaterViewModel.homebrewEnvironment.isApplicationsWritable {
                    migrationCard
                } else {
                    infoCard(
                        icon: "exclamationmark.triangle.fill",
                        tint: .orange,
                        titleKey: nil,
                        bodyKey: "updates.homebrew.notWritableNote"
                    )
                }
            case .brewUnavailable:
                EmptyView()
            }
        }

        let displayedError = updaterViewModel.homebrewUpdateErrorMessage
            ?? updaterViewModel.lastHomebrewFailureReport.map {
                UpdaterViewModel.formattedPreviousFailureMessage($0)
            }
        if let errorMessage = displayedError {
            HStack(alignment: .top, spacing: MCSpacing.small) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .padding(.top, 1)
                Text(verbatim: errorMessage)
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if updaterViewModel.hasHomebrewUpdateLogFile {
                    Button("updates.homebrew.revealLog") {
                        updaterViewModel.openHomebrewUpdateLog()
                    }
                    .buttonStyle(.mcSecondary)
                }
            }
            .padding(MCSpacing.small)
            .background(
                RoundedRectangle(cornerRadius: MCRadius.control, style: .continuous)
                    .fill(Color.orange.opacity(0.10))
            )
            .overlay(
                RoundedRectangle(cornerRadius: MCRadius.control, style: .continuous)
                    .strokeBorder(Color.orange.opacity(0.28), lineWidth: 1)
            )
        }
    }

    private var migrationCard: some View {
        VStack(alignment: .leading, spacing: MCSpacing.xxSmall) {
            HStack(alignment: .top, spacing: MCSpacing.small) {
                Image(systemName: "sparkles")
                    .foregroundStyle(Color.accentColor)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 3) {
                    Text("updates.homebrew.migrateTitle")
                        .font(.callout.weight(.semibold))
                    Text("updates.homebrew.migrateDescription")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if updaterViewModel.homebrewEnvironment.isRunningOutsideApplications {
                        Text("updates.homebrew.outsideApplicationsNote")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, 2)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(MCSpacing.small)
        .background(
            RoundedRectangle(cornerRadius: MCRadius.control, style: .continuous)
                .fill(Color.accentColor.opacity(0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: MCRadius.control, style: .continuous)
                .strokeBorder(Color.accentColor.opacity(0.22), lineWidth: 1)
        )
    }

    private func infoCard(
        icon: String,
        tint: Color,
        titleKey: LocalizedStringKey?,
        bodyKey: LocalizedStringKey,
        warningKey: LocalizedStringKey? = nil
    ) -> some View {
        HStack(alignment: .top, spacing: MCSpacing.small) {
            Image(systemName: icon)
                .foregroundStyle(tint)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 3) {
                if let titleKey {
                    Text(titleKey)
                        .font(.callout.weight(.semibold))
                }
                Text(bodyKey)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let warningKey {
                    Text(warningKey)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 2)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(MCSpacing.small)
        .background(
            RoundedRectangle(cornerRadius: MCRadius.control, style: .continuous)
                .fill(tint == .accentColor ? Color.accentColor.opacity(0.08) : Color.primary.opacity(0.05))
        )
        .overlay(
            RoundedRectangle(cornerRadius: MCRadius.control, style: .continuous)
                .strokeBorder(
                    tint == .accentColor ? Color.accentColor.opacity(0.22) : Color.primary.opacity(0.10),
                    lineWidth: 1
                )
        )
    }

    private var actionButtonsSection: some View {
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

            if updaterViewModel.homebrewRequiresTapTrust && updaterViewModel.canUseHomebrewUpdate {
                Button {
                    updaterViewModel.openGitHubDMGDownload()
                } label: {
                    Text("updates.github.downloadDMG")
                }
                .buttonStyle(.mcSecondary)

                Button {
                    updaterViewModel.trustHomebrewCaskAndContinueUpdate()
                } label: {
                    Label("updates.homebrew.trustAndContinue", systemImage: "checkmark.shield.fill")
                }
                .buttonStyle(.mcProminent)
                .keyboardShortcut(.defaultAction)
            } else if updaterViewModel.canUseHomebrewUpdate {
                Button {
                    updaterViewModel.openGitHubDMGDownload()
                } label: {
                    Text("updates.github.downloadDMG")
                }
                .buttonStyle(.mcSecondary)

                Button {
                    updaterViewModel.startInAppHomebrewUpdate()
                } label: {
                    let buttonKey: LocalizedStringKey = updaterViewModel.homebrewEnvironment.isManagedByHomebrew
                        ? "updates.homebrew.updateNow"
                        : "updates.homebrew.switchAndUpdate"
                    Label(buttonKey, systemImage: "arrow.down.circle.fill")
                }
                .buttonStyle(.mcProminent)
                .keyboardShortcut(.defaultAction)
            } else {
                Button {
                    updaterViewModel.openGitHubDMGDownload()
                } label: {
                    Label("updates.github.downloadDMG", systemImage: "arrow.down.circle.fill")
                }
                .buttonStyle(.mcProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func updatingProgressSection(release: GitHubReleaseInfo) -> some View {
        VStack(alignment: .leading, spacing: MCSpacing.medium) {
            VStack(alignment: .leading, spacing: 6) {
                Text(MCLocalizer.format("updates.homebrew.progressTitle", locale: locale, release.version))
                    .font(.headline)
                Text("updates.homebrew.progressSubtitle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: MCSpacing.small) {
                ProgressView()
                    .controlSize(.small)
                Text(stageDescriptionKey(for: updaterViewModel.homebrewUpdateStage))
                    .font(.callout.weight(.medium))
            }

            ProgressView()
                .progressViewStyle(.linear)

            VStack(alignment: .leading, spacing: MCSpacing.xSmall) {
                milestoneRow(
                    titleKey: "updates.homebrew.stepSync",
                    state: milestoneState(for: 0, stage: updaterViewModel.homebrewUpdateStage)
                )
                milestoneRow(
                    titleKey: "updates.homebrew.stepDownload",
                    state: milestoneState(for: 1, stage: updaterViewModel.homebrewUpdateStage)
                )
                milestoneRow(
                    titleKey: "updates.homebrew.stepInstall",
                    state: milestoneState(for: 2, stage: updaterViewModel.homebrewUpdateStage)
                )
            }
            .padding(MCSpacing.small)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: MCRadius.control, style: .continuous)
                    .fill(Color.primary.opacity(0.04))
            )

            DisclosureGroup("updates.homebrew.showDetails", isExpanded: $showUpdateDetails) {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(updaterViewModel.homebrewUpdateLogs.enumerated()), id: \.offset) { _, line in
                            Text(verbatim: line)
                                .font(MCTypography.captionMono)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(MCSpacing.xSmall)
                }
                .frame(height: 130)
                .background(
                    RoundedRectangle(cornerRadius: MCRadius.control, style: .continuous)
                        .fill(Color.primary.opacity(0.05))
                )
            }
            .font(.caption.weight(.medium))

            HStack {
                Spacer(minLength: 0)
                Button("updates.homebrew.cancelUpdate") {
                    updaterViewModel.cancelHomebrewUpdate()
                }
                .buttonStyle(.mcSecondary)
                .disabled(updaterViewModel.homebrewUpdateStage == .handingOffToInstaller)
            }
        }
    }

    private enum MilestoneState {
        case pending
        case active
        case completed
    }

    private func milestoneRow(titleKey: LocalizedStringKey, state: MilestoneState) -> some View {
        HStack(spacing: MCSpacing.xSmall) {
            switch state {
            case .completed:
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            case .active:
                Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                    .foregroundStyle(Color.accentColor)
            case .pending:
                Image(systemName: "circle")
                    .foregroundStyle(.tertiary)
            }
            Text(titleKey)
                .font(.callout)
                .foregroundStyle(state == .pending ? .secondary : .primary)
        }
    }

    private func milestoneState(for index: Int, stage: HomebrewUpdateStage) -> MilestoneState {
        let currentMilestone: Int
        switch stage {
        case .idle, .failed:
            return .pending
        case .trustingCask, .tappingRepository, .syncingTap, .checkingTapVersion:
            currentMilestone = 0
        case .downloadingPackage:
            currentMilestone = 1
        case .preparingRelaunch, .handingOffToInstaller:
            currentMilestone = 2
        }
        if index < currentMilestone {
            return .completed
        }
        if index == currentMilestone {
            return .active
        }
        return .pending
    }

    private func stageDescriptionKey(for stage: HomebrewUpdateStage) -> LocalizedStringKey {
        switch stage {
        case .trustingCask:
            return "updates.homebrew.stageTrusting"
        case .tappingRepository:
            return "updates.homebrew.stageTapping"
        case .syncingTap:
            return "updates.homebrew.stageSyncing"
        case .checkingTapVersion:
            return "updates.homebrew.stageChecking"
        case .downloadingPackage:
            return "updates.homebrew.stageDownloading"
        case .preparingRelaunch:
            return "updates.homebrew.stagePreparing"
        case .handingOffToInstaller:
            return "updates.homebrew.stageHandingOff"
        case .idle, .failed:
            return "updates.homebrew.stageSyncing"
        }
    }
}

private struct GitHubReleaseNotesMarkdownView: View {
    private enum RenderedBlock {
        case heading(level: Int, text: AttributedString)
        case paragraph(AttributedString)
        case bulletItem(indent: Int, text: AttributedString)
        case orderedItem(indent: Int, ordinal: String, text: AttributedString)
        case codeBlock(code: String)
        case blockquote(AttributedString)
        case divider
    }

    private let renderedBlocks: [RenderedBlock]

    init(markdown: String, releaseTag: String) {
        let blocks = GitHubReleaseUpdateParser.parseMarkdownBlocks(from: markdown)
        self.renderedBlocks = blocks.map { block in
            switch block {
            case let .heading(level, text):
                return .heading(
                    level: level,
                    text: Self.styledInlineText(
                        text,
                        releaseTag: releaseTag,
                        isCodeFontScaledForHeading: level <= 2
                    )
                )
            case let .paragraph(text):
                return .paragraph(Self.styledInlineText(text, releaseTag: releaseTag))
            case let .bulletItem(indent, text):
                return .bulletItem(indent: indent, text: Self.styledInlineText(text, releaseTag: releaseTag))
            case let .orderedItem(indent, ordinal, text):
                return .orderedItem(
                    indent: indent,
                    ordinal: ordinal,
                    text: Self.styledInlineText(text, releaseTag: releaseTag)
                )
            case let .codeBlock(_, code):
                return .codeBlock(code: code)
            case let .blockquote(text):
                return .blockquote(Self.styledInlineText(text, releaseTag: releaseTag))
            case .divider:
                return .divider
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MCSpacing.small) {
            ForEach(Array(renderedBlocks.enumerated()), id: \.offset) { index, block in
                blockView(for: block, isFirst: index == 0)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(MCSpacing.medium)
        .textSelection(.enabled)
    }

    @ViewBuilder
    private func blockView(for block: RenderedBlock, isFirst: Bool) -> some View {
        switch block {
        case let .heading(level, text):
            Text(text)
                .font(headingFont(for: level))
                .padding(.top, isFirst ? 0 : MCSpacing.xxSmall)
                .fixedSize(horizontal: false, vertical: true)
        case let .paragraph(text):
            Text(text)
                .font(.callout)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
        case let .bulletItem(indent, text):
            HStack(alignment: .firstTextBaseline, spacing: MCSpacing.xSmall) {
                Text(verbatim: indent == 0 ? "•" : "◦")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Text(text)
                    .font(.callout)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.leading, CGFloat(min(indent, 4)) * 14)
        case let .orderedItem(indent, ordinal, text):
            HStack(alignment: .firstTextBaseline, spacing: MCSpacing.xSmall) {
                Text(verbatim: "\(ordinal).")
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
                Text(text)
                    .font(.callout)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.leading, CGFloat(min(indent, 4)) * 14)
        case let .codeBlock(code):
            ScrollView(.horizontal, showsIndicators: false) {
                Text(verbatim: code)
                    .font(MCTypography.captionMono)
                    .fixedSize(horizontal: true, vertical: true)
            }
            .padding(MCSpacing.small)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: MCRadius.control, style: .continuous)
                    .fill(Color.primary.opacity(0.06))
            )
        case let .blockquote(text):
            HStack(alignment: .top, spacing: MCSpacing.small) {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(Color.accentColor.opacity(0.6))
                    .frame(width: 3)
                Text(text)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .divider:
            Divider()
                .padding(.vertical, MCSpacing.xxSmall)
        }
    }

    private func headingFont(for level: Int) -> Font {
        if level <= 2 {
            return .headline
        }
        if level == 3 {
            return .subheadline.weight(.semibold)
        }
        return .callout.weight(.semibold)
    }

    private static func styledInlineText(
        _ raw: String,
        releaseTag: String,
        isCodeFontScaledForHeading: Bool = false
    ) -> AttributedString {
        var attributed = GitHubReleaseUpdateParser.renderInlineMarkdown(
            raw,
            releaseTag: releaseTag
        )
        let codeFont = isCodeFontScaledForHeading
            ? Font.system(.headline, design: .monospaced)
            : Font.system(.callout, design: .monospaced)
        let runs = Array(attributed.runs)
        for run in runs {
            if let intent = run.inlinePresentationIntent, intent.contains(.code) {
                attributed[run.range].font = codeFont
                attributed[run.range].backgroundColor = Color.primary.opacity(0.08)
            }
        }
        return attributed
    }
}
