//
//  StudioStoreItemQuickLook.swift
//  PlayCover
//
//  Drawer Quick Look for an IPA catalog entry: install state, download, metadata.
//

import SwiftUI

struct StudioStoreItemQuickLook: View {
    @Environment(PlayCoverDependencies.self) private var dependencies
    @Environment(AppsVM.self) private var appsVM
    @Environment(DownloadVM.self) private var downloadVM
    @Environment(\.locale) private var locale

    let entry: SourceAppsData

    @State private var isAvailable: Bool?

    private var installedApp: PlayApp? {
        appsVM.apps.first(where: { $0.info.bundleIdentifier == entry.bundleID })
    }

    private var catalogState: StudioCatalogState {
        StudioCatalogState(entry: entry, installed: installedApp)
    }

    private var isDownloadingThis: Bool {
        downloadVM.inProgress && downloadVM.storeAppData == entry
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MCSpacing.medium) {
            HStack(spacing: MCSpacing.medium) {
                StoreAppIconView(app: entry, size: 48, cornerRadius: 12)
                VStack(alignment: .leading, spacing: 3) {
                    Text(entry.name)
                        .font(.headline)
                        .lineLimit(2)
                    Text(verbatim: "v\(entry.version)")
                        .font(MCTypography.captionMono)
                        .foregroundStyle(.secondary)
                    MCStatusPill(catalogState.titleKey, tone: catalogState.tone, compact: true)
                }
                Spacer(minLength: 0)
            }
            downloadSection
            if let installed = installedApp, catalogState != .notInstalled {
                MCNoteRow(
                    verbatim: MCLocalizer.format(
                        "store.installedVersion",
                        locale: locale,
                        installed.info.bundleVersion,
                        entry.version
                    ),
                    tone: catalogState.tone
                )
            }
            if isAvailable == false {
                MCNoteRow("ipaLibrary.info.notAvailable", tone: .caution)
            }
            metadata
        }
        .task(id: entry.link) {
            guard !ProcessInfo.isRunningUnitTests else { return }
            isAvailable = nil
            if let link = URL(string: entry.link) {
                let (_, available) = await NetworkVM.isURLAccessible(url: link, popup: false)
                isAvailable = available
            } else {
                isAvailable = false
            }
        }
    }

    @ViewBuilder
    private var downloadSection: some View {
        if isDownloadingThis {
            VStack(alignment: .leading, spacing: MCSpacing.xSmall) {
                MCMeterBar(value: downloadVM.progress, tone: .accent, height: 6)
                HStack {
                    Text(verbatim: MCLocalizer.localized(downloadVM.status.rawValue, locale: locale))
                        .font(MCTypography.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if downloadVM.status == .downloading {
                        Button("button.Cancel") {
                            DownloadApp(url: nil, app: nil, warning: nil, dependencies: dependencies).cancel()
                        }
                        .controlSize(.small)
                    }
                }
            }
        } else {
            Button {
                startDownload()
            } label: {
                Label("store.downloadInstall", systemImage: "arrow.down.circle.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.mcProminent)
            .disabled(downloadVM.inProgress)
        }
    }

    private var metadata: some View {
        let checksum = entry.checksum?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return MCDividedColumn {
            copyRow("settings.info.bundleIdentifier", value: entry.bundleID)
            copyRow("ipaLibrary.info.checksum", value: checksum.isEmpty ? nil : checksum)
            HStack(spacing: MCSpacing.medium) {
                if let lookupURL = URL(string: entry.itunesLookup),
                   lookupURL.isValidRemoteWebURL(requireHTTPS: true) {
                    Link(destination: lookupURL) {
                        Label("ipaLibrary.info.itunes", systemImage: "arrow.up.right.square")
                    }
                }
                if let downloadURL = URL(string: entry.link),
                   downloadURL.isValidRemoteWebURL() {
                    Link(destination: downloadURL) {
                        Label("settings.info.url", systemImage: "link")
                    }
                }
            }
            .font(.caption)
            .padding(.vertical, MCSpacing.small)
        }
        .padding(.horizontal, MCSpacing.medium)
        .mcSurface(.raised, cornerRadius: MCRadius.tile)
    }

    private func copyRow(_ titleKey: String, value: String?) -> some View {
        MCSettingRow(titleKey) {
            HStack(spacing: MCSpacing.xSmall) {
                Text(verbatim: value ?? MCLocalizer.localized("ipaLibrary.info.checksum.none", locale: locale))
                    .font(MCTypography.captionMono)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                if let value {
                    Button {
                        value.copyToClipBoard()
                        dependencies.toastVM.showToast(
                            toastType: .notice,
                            toastDetails: "\(NSLocalizedString("action.copy", comment: "")): \(value.prefix(24))"
                        )
                    } label: {
                        Image(systemName: "doc.on.doc")
                    }
                    .buttonStyle(.borderless)
                    .help("action.copy")
                    .accessibilityLabel(Text("action.copy"))
                }
            }
        }
    }

    private func startDownload() {
        guard let url = URL(string: entry.link), url.isValidRemoteWebURL() else { return }
        guard !downloadVM.inProgress else {
            PlayCoverDiagnostics.reportError(PlayCoverError.waitDownload)
            return
        }
        let warning: String? = catalogState == .notInstalled ? nil : catalogState.titleKey
        let deps = dependencies
        let entry = entry
        Task {
            let resolvedURL = await RedirectHandler.resolveDirectDownloadURL(for: url)
            await MainActor.run {
                DownloadApp(url: resolvedURL, app: entry, warning: warning, dependencies: deps).start()
            }
        }
    }
}
