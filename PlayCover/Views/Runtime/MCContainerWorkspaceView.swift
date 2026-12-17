//
//  MCContainerWorkspaceView.swift
//  PlayCover
//

import AppKit
import MacOverVPhone
import SwiftUI
import UniformTypeIdentifiers

enum MCContainerWorkspaceTab: String, CaseIterable, Identifiable {
    case containers
    case images
    case toolchain

    var id: String { rawValue }

    var titleKey: String {
        switch self {
        case .containers: return "containers.tab.containers"
        case .images: return "containers.tab.images"
        case .toolchain: return "containers.tab.toolchain"
        }
    }
}

struct MCContainerWorkspaceView: View {
    @Environment(MCContainerRuntimeCoordinator.self) private var runtime
    @Environment(AppNavigationState.self) private var navState
    @Environment(\.locale) private var locale

    let context: MCWorkspaceModuleContext

    @State private var selectedTab: MCContainerWorkspaceTab = .containers
    @State private var searchText = ""
    @State private var showCreateSheet = false
    @State private var presetImageForCreate: String?
    @State private var showPullSheet = false
    @State private var showBuildSheet = false
    @State private var commitTargetContainer: MCContainerRecord?
    @State private var detailContainer: MCContainerRecord?
    @State private var pendingRemoveContainer: MCContainerRecord?
    @State private var pendingRemoveImage: MCImageRecord?

    private var filteredContainers: [MCContainerRecord] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return runtime.containers }
        return runtime.containers.filter {
            $0.name.lowercased().contains(query)
                || $0.shortID.lowercased().contains(query)
                || $0.imageReference.lowercased().contains(query)
                || $0.state.rawValue.lowercased().contains(query)
        }
    }

    private var filteredImages: [MCImageRecord] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return runtime.images }
        return runtime.images.filter {
            $0.shortID.lowercased().contains(query)
                || $0.baseSpec.lowercased().contains(query)
                || $0.references.contains { $0.lowercased().contains(query) }
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: MCSpacing.section) {
                headerBar
                statusBanners
                tabContent
            }
            .padding(MCSpacing.canvas)
            .frame(maxWidth: 1180, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .scrollEdgeEffectStyle(.soft, for: .top)
        .background {
            MCCanvasBackdrop(tone: runtime.runningContainerCount > 0 ? .positive : .info)
        }
        .accessibilityIdentifier("studio.containers")
        .task {
            await runtime.refreshAll(runCLIPreflight: false, reconcile: false)
            consumeSelectedContainerSelection()
        }
        .onChange(of: runtime.selectedContainerID) { _, _ in
            consumeSelectedContainerSelection()
        }
        .onChange(of: runtime.containers) { _, _ in
            consumeSelectedContainerSelection()
        }
        .alert(
            "containers.confirm.removeContainer.title",
            isPresented: Binding(
                get: { pendingRemoveContainer != nil },
                set: { if !$0 { pendingRemoveContainer = nil } }
            )
        ) {
            Button("button.Cancel", role: .cancel) {
                pendingRemoveContainer = nil
            }
            Button("containers.action.remove", role: .destructive) {
                if let target = pendingRemoveContainer {
                    pendingRemoveContainer = nil
                    let force = target.state == .running
                        || target.state == .paused
                        || target.state == .booting
                    Task { await runtime.removeContainer(id: target.id, force: force) }
                }
            }
        } message: {
            Text(
                String(
                    format: MCLocalizer.localized("containers.confirm.removeContainer.message", locale: locale),
                    pendingRemoveContainer?.name ?? ""
                )
            )
        }
        .alert(
            "containers.confirm.removeImage.title",
            isPresented: Binding(
                get: { pendingRemoveImage != nil },
                set: { if !$0 { pendingRemoveImage = nil } }
            )
        ) {
            Button("button.Cancel", role: .cancel) {
                pendingRemoveImage = nil
            }
            Button("containers.action.remove", role: .destructive) {
                if let target = pendingRemoveImage {
                    pendingRemoveImage = nil
                    Task { await runtime.removeImage(id: target.id, force: false) }
                }
            }
        } message: {
            Text(
                String(
                    format: MCLocalizer.localized("containers.confirm.removeImage.message", locale: locale),
                    pendingRemoveImage?.references.first ?? pendingRemoveImage?.shortID ?? ""
                )
            )
        }
        .sheet(isPresented: $showCreateSheet) {
            MCContainerCreateSheet(
                initialImageReference: presetImageForCreate,
                isPresented: $showCreateSheet
            )
        }
        .sheet(isPresented: $showPullSheet) {
            MCImagePullSheet(isPresented: $showPullSheet)
        }
        .sheet(isPresented: $showBuildSheet) {
            MCCoverfileBuildSheet(isPresented: $showBuildSheet)
        }
        .sheet(item: $commitTargetContainer) { ctr in
            MCContainerCommitSheet(container: ctr) {
                commitTargetContainer = nil
            }
        }
        .sheet(item: $detailContainer) { ctr in
            MCContainerDetailSheet(container: ctr) {
                detailContainer = nil
            }
        }
    }

    private var headerBar: some View {
        VStack(alignment: .leading, spacing: MCSpacing.medium) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: MCSpacing.medium) {
                    Picker("", selection: $selectedTab) {
                        ForEach(MCContainerWorkspaceTab.allCases) { tab in
                            Text(LocalizedStringKey(tab.titleKey)).tag(tab)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 340)

                    if selectedTab != .toolchain {
                        TextField("containers.search.placeholder", text: $searchText)
                            .textFieldStyle(.roundedBorder)
                            .frame(maxWidth: 260)
                    }

                    Spacer(minLength: 0)
                    headerActions
                }

                VStack(alignment: .leading, spacing: MCSpacing.small) {
                    Picker("", selection: $selectedTab) {
                        ForEach(MCContainerWorkspaceTab.allCases) { tab in
                            Text(LocalizedStringKey(tab.titleKey)).tag(tab)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    headerActions
                }
            }
        }
    }

    private var headerActions: some View {
        HStack(spacing: MCSpacing.small) {
            Button {
                Task { await runtime.refreshAll(runCLIPreflight: true, reconcile: true) }
            } label: {
                Label("runtime.preflight.refresh", systemImage: "arrow.clockwise")
            }
            .buttonStyle(.mcSecondary)
            .disabled(runtime.isLoading || runtime.isBusy)

            Button {
                showPullSheet = true
            } label: {
                Label("containers.action.pullImage", systemImage: "arrow.down.circle")
            }
            .buttonStyle(.mcSecondary)
            .disabled(!runtime.isVPhoneInstalled || runtime.isBusy)

            Button {
                showBuildSheet = true
            } label: {
                Label("containers.action.buildCoverfile", systemImage: "hammer")
            }
            .buttonStyle(.mcSecondary)
            .disabled(!runtime.isVPhoneInstalled || runtime.isBusy)

            Button {
                presetImageForCreate = runtime.images.first?.references.first ?? runtime.images.first?.shortID
                showCreateSheet = true
            } label: {
                Label("containers.action.runContainer", systemImage: "play.fill")
            }
            .buttonStyle(.mcProminent)
            .disabled(!runtime.isVPhoneInstalled || runtime.images.isEmpty || runtime.isBusy)
        }
    }

    @ViewBuilder
    private var statusBanners: some View {
        if let report = runtime.preflightReport, !report.isReady {
            MCNoteRow(
                text: Text("containers.banner.hostNotReady"),
                tone: .caution,
                systemImage: "exclamationmark.triangle.fill"
            ) {
                Button("runtime.preflight.openInspector") {
                    navState.isRuntimeSetupShown = true
                }
                .buttonStyle(.mcSecondary)
            }
            .padding(.horizontal, MCSpacing.medium)
            .padding(.vertical, MCSpacing.xSmall)
            .mcSurface(.raised, tone: .caution, cornerRadius: MCRadius.tile)
        }

        if let action = runtime.busyAction, runtime.isBusy {
            HStack(spacing: MCSpacing.small) {
                ProgressView().controlSize(.small)
                Text(verbatim: action)
                    .font(MCTypography.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, MCSpacing.medium)
            .padding(.vertical, MCSpacing.xSmall)
            .mcSurface(.raised, tone: .info, cornerRadius: MCRadius.tile)
        }

        if let error = runtime.lastError, !error.isEmpty {
            MCNoteRow(text: Text(verbatim: error), tone: .critical) {
                Button("button.Dismiss") {
                    runtime.lastError = nil
                }
                .buttonStyle(.mcSecondary)
            }
            .padding(.horizontal, MCSpacing.medium)
            .padding(.vertical, MCSpacing.xSmall)
            .mcSurface(.raised, tone: .critical, cornerRadius: MCRadius.tile)
        } else if let notice = runtime.lastNotice, !notice.isEmpty {
            MCNoteRow(text: Text(verbatim: notice), tone: .positive) {
                Button("button.Dismiss") {
                    runtime.lastNotice = nil
                }
                .buttonStyle(.mcSecondary)
            }
            .padding(.horizontal, MCSpacing.medium)
            .padding(.vertical, MCSpacing.xSmall)
            .mcSurface(.raised, tone: .positive, cornerRadius: MCRadius.tile)
        }
    }

    @ViewBuilder
    private var tabContent: some View {
        switch selectedTab {
        case .containers:
            containersContent
        case .images:
            imagesContent
        case .toolchain:
            toolchainContent
        }
    }

    @ViewBuilder
    private var containersContent: some View {
        if filteredContainers.isEmpty {
            MCEmptyState(
                systemImage: "shippingbox",
                titleKey: "containers.empty.title",
                messageKey: "containers.empty.message",
                tone: .info
            ) {
                HStack(spacing: MCSpacing.small) {
                    Button("containers.action.pullImage") {
                        showPullSheet = true
                    }
                    .buttonStyle(.mcSecondary)
                    .disabled(!runtime.isVPhoneInstalled || runtime.isBusy)
                    if !runtime.images.isEmpty {
                        Button("containers.action.runContainer") {
                            presetImageForCreate = runtime.images.first?.references.first
                            showCreateSheet = true
                        }
                        .buttonStyle(.mcProminent)
                        .disabled(!runtime.isVPhoneInstalled || runtime.isBusy)
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, MCSpacing.section)
        } else {
            MCMasonryLayout(minColumnWidth: 380) {
                ForEach(filteredContainers) { container in
                    containerCard(container)
                }
            }
        }
    }

    private func containerCard(_ container: MCContainerRecord) -> some View {
        let tone = stateTone(container.state)
        return MCSettingCard(
            titleKey: container.name,
            systemImage: container.mode == .gui ? "iphone" : "terminal.fill",
            tone: tone
        ) {
            HStack(spacing: MCSpacing.small) {
                MCStatusPill(verbatim: container.state.rawValue, tone: tone, compact: true)
                MCStatusPill(
                    verbatim: container.mode.rawValue.uppercased(),
                    tone: container.mode == .gui ? .info : .neutral,
                    compact: true
                )
                Text(verbatim: container.shortID)
                    .font(MCTypography.captionMono)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            .padding(.bottom, MCSpacing.small)

            MCSettingRow("containers.field.image") {
                Text(verbatim: container.imageReference)
                    .font(MCTypography.captionMono)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            MCSettingRow("containers.field.resources") {
                Text(verbatim: "\(container.cpu) vCPU, \(container.memoryMB) MB, \(container.diskGB) GB")
                    .font(MCTypography.tabular)
                    .foregroundStyle(.secondary)
            }
            if let port = container.apiPort {
                MCSettingRow("containers.field.apiEndpoint") {
                    Text(verbatim: "127.0.0.1:\(port)")
                        .font(MCTypography.captionMono)
                        .foregroundStyle(.primary)
                }
            }
            let installedApps = runtime.installedApps.filter { $0.containerID == container.id }
            if !installedApps.isEmpty {
                MCSettingRow("containers.detail.apps") {
                    Text(verbatim: "\(installedApps.map(\.name).joined(separator: ", ")) (\(installedApps.count))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            containerActionBar(container)
                .padding(.top, MCSpacing.small)
        }
    }

    private func containerActionBar(_ container: MCContainerRecord) -> some View {
        HStack(spacing: MCSpacing.small) {
            if container.state == .created || container.state == .stopped || container.state == .failed {
                Button("containers.action.start") {
                    Task { await runtime.startContainer(id: container.id, mode: .headless) }
                }
                .buttonStyle(.mcProminent)

                Button("containers.action.startGUI") {
                    Task { await runtime.startContainer(id: container.id, mode: .gui) }
                }
                .buttonStyle(.mcSecondary)

                if container.state == .stopped {
                    Button("containers.action.commit") {
                        commitTargetContainer = container
                    }
                    .buttonStyle(.mcSecondary)
                }
            } else if container.state == .running || container.state == .booting {
                Button("containers.action.pause") {
                    Task { await runtime.pauseContainer(id: container.id) }
                }
                .buttonStyle(.mcSecondary)

                Button("containers.action.stop") {
                    Task { await runtime.stopContainer(id: container.id) }
                }
                .buttonStyle(.mcProminent(tint: .orange))
            } else if container.state == .paused {
                Button("containers.action.resume") {
                    Task { await runtime.unpauseContainer(id: container.id) }
                }
                .buttonStyle(.mcProminent)

                Button("containers.action.stop") {
                    Task { await runtime.stopContainer(id: container.id) }
                }
                .buttonStyle(.mcSecondary)
            }

            Spacer(minLength: 0)

            Button {
                detailContainer = container
            } label: {
                Image(systemName: "slider.horizontal.3")
            }
            .buttonStyle(.mcSecondary)
            .help("containers.action.inspect")

            Button(role: .destructive) {
                pendingRemoveContainer = container
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.mcSecondary)
            .help("containers.action.remove")
        }
        .disabled(runtime.isBusy)
    }

    @ViewBuilder
    private var imagesContent: some View {
        if filteredImages.isEmpty {
            MCEmptyState(
                systemImage: "opticaldiscdrive",
                titleKey: "containers.images.empty.title",
                messageKey: "containers.images.empty.message",
                tone: .neutral
            ) {
                HStack(spacing: MCSpacing.small) {
                    Button("containers.action.pullImage") {
                        showPullSheet = true
                    }
                    .buttonStyle(.mcProminent)
                    .disabled(!runtime.isVPhoneInstalled || runtime.isBusy)
                    Button("containers.action.buildCoverfile") {
                        showBuildSheet = true
                    }
                    .buttonStyle(.mcSecondary)
                    .disabled(!runtime.isVPhoneInstalled || runtime.isBusy)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, MCSpacing.section)
        } else {
            VStack(alignment: .leading, spacing: MCSpacing.medium) {
                HStack {
                    MCSectionHeader(titleKey: "containers.tab.images", systemImage: "opticaldiscdrive")
                    Spacer(minLength: 0)
                    Button("containers.action.prune") {
                        Task { await runtime.pruneImages() }
                    }
                    .buttonStyle(.mcSecondary)
                    .disabled(runtime.isBusy)
                }

                MCMasonryLayout(minColumnWidth: 360) {
                    ForEach(filteredImages) { image in
                        imageCard(image)
                    }
                }
            }
        }
    }

    private func imageCard(_ image: MCImageRecord) -> some View {
        let title = image.references.first ?? image.shortID
        return MCSettingCard(titleKey: title, systemImage: "square.stack.3d.up.fill", tone: .info) {
            HStack(spacing: MCSpacing.small) {
                Text(verbatim: image.shortID)
                    .font(MCTypography.captionMono)
                    .foregroundStyle(.secondary)
                MCStatusPill(verbatim: image.deviceModel, tone: .info, compact: true)
                MCStatusPill(verbatim: image.baseSpec, tone: .neutral, compact: true)
                Spacer(minLength: 0)
            }
            .padding(.bottom, MCSpacing.small)

            if let entry = image.entrypointApp, !entry.isEmpty {
                MCSettingRow("containers.field.entrypoint") {
                    Text(verbatim: entry)
                        .font(MCTypography.captionMono)
                        .foregroundStyle(.secondary)
                }
            }

            MCSettingRow("containers.field.resources") {
                Text(verbatim: "\(image.defaultCPU) vCPU, \(image.defaultMemoryMB) MB, \(image.defaultDiskGB) GB")
                    .font(MCTypography.tabular)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: MCSpacing.small) {
                Button("containers.action.runContainer") {
                    presetImageForCreate = image.references.first ?? image.shortID
                    showCreateSheet = true
                }
                .buttonStyle(.mcProminent)
                Spacer(minLength: 0)
                Button(role: .destructive) {
                    pendingRemoveImage = image
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.mcSecondary)
            }
            .padding(.top, MCSpacing.small)
            .disabled(runtime.isBusy)
        }
    }

    private var toolchainContent: some View {
        let report = runtime.preflightReport
        return MCMasonryLayout(minColumnWidth: 380) {
            MCSettingCard(
                titleKey: "runtime.preflight.title",
                subtitleKey: "runtime.preflight.subtitle",
                systemImage: "checkmark.shield.fill",
                tone: (report?.isReady == true) ? .positive : .caution
            ) {
                let yes = MCLocalizer.localized("state.enabled", locale: locale)
                let no = MCLocalizer.localized("state.disabled", locale: locale)
                MCStatusMatrix(checks: [
                    MCStatusCheck(
                        id: "arch",
                        titleKey: "runtime.preflight.appleSilicon",
                        detail: (report?.isPhysicalAppleSilicon == true && report?.isNestedVM == false) ? yes : no,
                        tone: (report?.isPhysicalAppleSilicon == true && report?.isNestedVM == false)
                            ? .positive : .caution,
                        systemImage: "cpu"
                    ),
                    MCStatusCheck(
                        id: "rg",
                        titleKey: "runtime.preflight.researchGuests",
                        detail: (report?.researchGuestsAllowed == true) ? yes : no,
                        tone: (report?.researchGuestsAllowed == true) ? .positive : .caution,
                        systemImage: "lock.open"
                    ),
                    MCStatusCheck(
                        id: "amfi",
                        titleKey: "runtime.preflight.amfiPolicy",
                        detail: report?.amfiPolicy.rawValue ?? "unknown",
                        tone: (report?.amfiPolicy == .escalatorReady || report?.amfiPolicy == .fullBypass)
                            ? .positive : .caution,
                        systemImage: "key"
                    ),
                    MCStatusCheck(
                        id: "apfs",
                        titleKey: "containers.toolchain.apfsSameVol",
                        detail: (report?.vphoneRootSameAPFSVolume == true) ? yes : no,
                        tone: (report?.vphoneRootSameAPFSVolume == true) ? .positive : .caution,
                        systemImage: "internaldrive"
                    )
                ])
                MCSettingRow("runtime.preflight.vphoneRoot") {
                    Text(verbatim: report?.vphoneRootPath ?? "~/.vphone")
                        .font(MCTypography.captionMono)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                HStack(spacing: MCSpacing.small) {
                    Button("runtime.preflight.openInspector") {
                        navState.isRuntimeSetupShown = true
                    }
                    .buttonStyle(.mcSecondary)
                    Button("runtime.preflight.refresh") {
                        Task { await runtime.refreshAll(runCLIPreflight: true, reconcile: false) }
                    }
                    .buttonStyle(.mcProminent)
                }
                .padding(.top, MCSpacing.small)
            }

            MCSettingCard(
                titleKey: "containers.toolchain.bundleTitle",
                subtitleKey: "containers.toolchain.bundleSubtitle",
                systemImage: "shippingbox",
                tone: runtime.activeBundle != nil ? .positive : .caution
            ) {
                MCSettingRow("runtime.preflight.vphoneBundle") {
                    Text(
                        verbatim: runtime.activeBundle?.bundlePath
                            ?? MCLocalizer.localized("runtime.preflight.bundleMissing", locale: locale)
                    )
                    .font(MCTypography.captionMono)
                    .foregroundStyle(runtime.activeBundle != nil ? Color.primary : Color.orange)
                    .lineLimit(1)
                    .truncationMode(.middle)
                }
                if let bundle = runtime.activeBundle {
                    MCSettingRow("containers.toolchain.sha256") {
                        Text(verbatim: String(bundle.cliSHA256.prefix(24)) + "...")
                            .font(MCTypography.captionMono)
                            .foregroundStyle(.secondary)
                    }
                }
                HStack(spacing: MCSpacing.small) {
                    Button("containers.toolchain.selectBundle") {
                        chooseBundle()
                    }
                    .buttonStyle(.mcProminent)
                    if runtime.activeBundle != nil {
                        Button("containers.toolchain.verifyBundle") {
                            Task { await runtime.verifyActiveBundle() }
                        }
                        .buttonStyle(.mcSecondary)
                    }
                }
                .padding(.top, MCSpacing.small)
            }

            MCSettingCard(
                titleKey: "containers.cli.title",
                subtitleKey: "containers.cli.subtitle",
                systemImage: "terminal",
                tone: runtime.isCLISymlinkInstalled ? .positive : .info
            ) {
                MCSettingRow("containers.cli.bundledPath") {
                    Text(verbatim: runtime.bundledCLIBinaryURL.path)
                        .font(MCTypography.captionMono)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                HStack(spacing: MCSpacing.small) {
                    Button("containers.cli.installSymlink") {
                        runtime.installCLISymlink()
                    }
                    .buttonStyle(.mcProminent)
                    Button("containers.cli.copyCommand") {
                        runtime.cliSymlinkCommand.copyToClipBoard()
                        runtime.lastNotice = runtime.cliSymlinkCommand
                    }
                    .buttonStyle(.mcSecondary)
                }
                .padding(.top, MCSpacing.small)
            }
        }
    }

    private func consumeSelectedContainerSelection() {
        guard let selectedID = runtime.selectedContainerID,
              let match = runtime.containers.first(where: { $0.id == selectedID }) else {
            return
        }
        selectedTab = .containers
        detailContainer = match
        runtime.selectedContainerID = nil
    }

    private func chooseBundle() {
        let urls = MCFilePanels.openModal(MCFilePanels.OpenConfig(
            allowedContentTypes: [.bundle, .unixExecutable],
            canChooseFiles: true,
            canChooseDirectories: true
        ))
        if let url = urls.first {
            Task { await runtime.selectBundle(at: url) }
        }
    }

    private func stateTone(_ state: MCContainerState) -> MCTone {
        switch state {
        case .running: return .positive
        case .booting: return .info
        case .paused: return .caution
        case .failed: return .critical
        case .created, .stopping, .stopped: return .neutral
        }
    }
}
