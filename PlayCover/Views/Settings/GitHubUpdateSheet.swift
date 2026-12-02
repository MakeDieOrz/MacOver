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
            let preferredLocale = Locale.preferredLanguages.first ?? Locale.current.identifier
            let notes = GitHubReleaseUpdateParser.localizedNotesSummary(
                from: release.body,
                localeIdentifier: preferredLocale
            )
            let displayNotes = notes.isEmpty ? release.title : notes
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
                        GitHubReleaseNotesMarkdownView(
                            markdown: displayNotes,
                            releaseTag: release.tagName
                        )
                    }
                    .frame(minHeight: 180, maxHeight: 320)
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
