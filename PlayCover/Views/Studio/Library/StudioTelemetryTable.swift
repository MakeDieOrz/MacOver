//
//  StudioTelemetryTable.swift
//  PlayCover
//
//  Surge-style dense telemetry table: sortable, tabular metrics, keyboard navigable,
//  presenting both native Catalyst apps and vphone container apps per instance.
//

import MacOverVPhone
import PlayCoverTelemetry
import SwiftUI

nonisolated struct StudioLibraryTableRow: Identifiable, Sendable {
    enum Kind: Sendable {
        case native(PlayApp)
        case container(MCInstalledContainerAppRecord, MCContainerRecord?)
    }

    let id: String
    let kind: Kind
    let sortName: String
    let sortRuntimeLabel: String
    let sortRunningRank: Int
    let sortVersion: String
    let sortPixelRatio: Double
    let sortDevice: String

    @MainActor
    static func native(_ app: PlayApp) -> StudioLibraryTableRow {
        StudioLibraryTableRow(
            id: "native::\(app.id.path)",
            kind: .native(app),
            sortName: app.sortName,
            sortRuntimeLabel: "0-native",
            sortRunningRank: app.sortRunningRank,
            sortVersion: app.sortVersion,
            sortPixelRatio: app.pixelBudgetRatioCached,
            sortDevice: app.sortDevice
        )
    }

    static func container(_ app: MCInstalledContainerAppRecord, record: MCContainerRecord?) -> StudioLibraryTableRow {
        let rank: Int
        switch record?.state {
        case .running, .booting:
            rank = 0
        case .paused, .stopping:
            rank = 1
        default:
            rank = 2
        }
        return StudioLibraryTableRow(
            id: "container::\(app.id)",
            kind: .container(app, record),
            sortName: app.name.localizedLowercase,
            sortRuntimeLabel: "1-\(app.containerName.localizedLowercase)",
            sortRunningRank: rank,
            sortVersion: app.version ?? "",
            sortPixelRatio: -1,
            sortDevice: "vphone \(app.containerName)"
        )
    }
}

struct StudioTelemetryTable: View {
    @Environment(\.locale) private var locale
    @Environment(AppNavigationState.self) private var navState
    @Environment(PlayCoverDependencies.self) private var dependencies
    @Environment(MCContainerRuntimeCoordinator.self) private var containerRuntime: MCContainerRuntimeCoordinator?
    @Environment(AppsVM.self) private var appsVM: AppsVM?

    let apps: [PlayApp]
    var containerApps: [MCInstalledContainerAppRecord] = []
    let shell: StudioShellState
    let onClearPreferences: (PlayApp) -> Void
    let onClearPlayChain: (PlayApp) -> Void

    @State private var selectedRowID: String?
    @State private var pendingContainerUninstall: (record: MCInstalledContainerAppRecord, removeDedicated: Bool)?
    @State private var sortOrder: [KeyPathComparator<StudioLibraryTableRow>] = [
        KeyPathComparator(\StudioLibraryTableRow.sortRunningRank),
        KeyPathComparator(\StudioLibraryTableRow.sortName)
    ]

    private var showRuntimeColumn: Bool {
        (containerRuntime?.isVPhoneInstalled == true) || !containerApps.isEmpty
    }

    private var sortedRows: [StudioLibraryTableRow] {
        let nativeRows = apps.map { StudioLibraryTableRow.native($0) }
        let containerRows = containerApps.map { record in
            StudioLibraryTableRow.container(record, record: containerRuntime?.container(for: record))
        }
        return (nativeRows + containerRows).sorted(using: sortOrder)
    }

    var body: some View {
        let rows = sortedRows
        let telemetryStore = dependencies.telemetryStore
        Table(rows, selection: $selectedRowID, sortOrder: $sortOrder) {
            TableColumn("library.table.app", value: \.sortName) { row in
                appCell(row)
            }
            .width(min: 150, ideal: 210)

            if showRuntimeColumn {
                TableColumn("library.table.runtime", value: \.sortRuntimeLabel) { row in
                    runtimeCell(row)
                }
                .width(min: 92, ideal: 130, max: 180)
            }

            TableColumn("library.table.status", value: \.sortRunningRank) { row in
                statusCell(row)
            }
            .width(min: 84, ideal: 104, max: 140)

            TableColumn("library.table.version", value: \.sortVersion) { row in
                versionCell(row)
            }
            .width(min: 52, ideal: 64, max: 90)

            TableColumn("library.table.pixelLoad", value: \.sortPixelRatio) { row in
                loadCell(row)
            }
            .width(min: 90, ideal: 104, max: 130)

            TableColumn("library.table.device", value: \.sortDevice) { row in
                deviceCell(row)
            }
            .width(min: 110, ideal: 165)

            TableColumn("studio.table.live") { row in
                liveCell(row, telemetryStore: telemetryStore)
            }
            .width(min: 100, ideal: 145)

            TableColumn("studio.table.shieldNet") { row in
                shieldNetCell(row, telemetryStore: telemetryStore)
            }
            .width(min: 90, ideal: 125)
        }
        .tableStyle(.inset(alternatesRowBackgrounds: true))
        .onAppear {
            if let appID = navState.selectedAppID {
                selectedRowID = "native::\(appID.path)"
            }
        }
        .onChange(of: selectedRowID) { _, newID in
            if let newID,
               let match = apps.first(where: { "native::\($0.id.path)" == newID }) {
                navState.selectedAppID = match.id
            } else {
                navState.selectedAppID = nil
            }
        }
        .onChange(of: navState.selectedAppID) { _, newAppID in
            let mapped = newAppID.map { "native::\($0.path)" }
            if let mapped, selectedRowID != mapped {
                selectedRowID = mapped
            }
        }
        .contextMenu(forSelectionType: StudioLibraryTableRow.ID.self) { selectedIDs in
            rowContextMenu(for: selectedIDs.first, rows: rows)
        } primaryAction: { selectedIDs in
            handlePrimaryAction(rowID: selectedIDs.first, rows: rows)
        }
        .alert(
            "playapp.deleteConfirm",
            isPresented: Binding(
                get: { pendingContainerUninstall != nil },
                set: { if !$0 { pendingContainerUninstall = nil } }
            )
        ) {
            Button("button.Cancel", role: .cancel) {
                pendingContainerUninstall = nil
            }
            Button("action.uninstall", role: .destructive) {
                if let pending = pendingContainerUninstall, let runtime = containerRuntime {
                    pendingContainerUninstall = nil
                    Task {
                        await runtime.uninstallLibraryContainerApp(
                            pending.record,
                            removeDedicatedContainer: pending.removeDedicated
                        )
                    }
                }
            }
        } message: {
            let key = (pendingContainerUninstall?.removeDedicated == true)
                ? "containers.confirm.uninstallAppAndRemoveContainer.message"
                : "containers.confirm.uninstallApp.message"
            let name = pendingContainerUninstall?.record.name ?? ""
            Text(String(format: MCLocalizer.localized(key, locale: locale), name))
        }
    }

    @ViewBuilder
    private func appCell(_ row: StudioLibraryTableRow) -> some View {
        switch row.kind {
        case .native(let app):
            HStack(spacing: MCSpacing.small) {
                AppIconView(app: app, size: 24, cornerRadius: 6)
                    .environment(dependencies)
                VStack(alignment: .leading, spacing: 0) {
                    Text(verbatim: app.name)
                        .fontWeight(.medium)
                        .lineLimit(1)
                    Text(verbatim: app.info.bundleIdentifier)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
        case let .container(record, _):
            HStack(spacing: MCSpacing.small) {
                containerRowIcon(record)
                VStack(alignment: .leading, spacing: 0) {
                    Text(verbatim: record.name)
                        .fontWeight(.medium)
                        .lineLimit(1)
                    Text(verbatim: record.bundleIdentifier)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
        }
    }

    @ViewBuilder
    private func containerRowIcon(_ record: MCInstalledContainerAppRecord) -> some View {
        let nativeMatch = appsVM?.apps.first(where: { $0.info.bundleIdentifier == record.bundleIdentifier })
        ContainerRowIconView(
            record: record,
            containerRuntime: containerRuntime,
            nativeMatch: nativeMatch
        )
    }

    @ViewBuilder
    private func runtimeCell(_ row: StudioLibraryTableRow) -> some View {
        switch row.kind {
        case .native:
            MCStatusPill("library.runtime.native", tone: .neutral, systemImage: "macwindow", compact: true)
        case let .container(record, _):
            MCStatusPill(
                verbatim: "vphone: \(record.containerName)",
                tone: .info,
                systemImage: record.isDedicatedContainer ? "lock.shield.fill" : "shippingbox.fill",
                compact: true
            )
        }
    }

    @ViewBuilder
    private func statusCell(_ row: StudioLibraryTableRow) -> some View {
        switch row.kind {
        case .native(let app):
            let status = StudioAppStatus(app: app)
            MCStatusPill(status.titleKey, tone: status.tone, systemImage: status.systemImage, compact: true)
        case let .container(record, container):
            let isBusy = containerRuntime?.activeAppOperationIDs.contains(record.id) ?? false
            let installed = containerRuntime?.isVPhoneInstalled ?? false
            let status = StudioContainerAppStatus.resolve(
                container: container,
                isAppBusy: isBusy,
                isVPhoneInstalled: installed
            )
            MCStatusPill(status.titleKey, tone: status.tone, systemImage: status.systemImage, compact: true)
        }
    }

    @ViewBuilder
    private func versionCell(_ row: StudioLibraryTableRow) -> some View {
        switch row.kind {
        case .native(let app):
            Text(verbatim: app.info.bundleVersion)
                .font(MCTypography.tabular)
                .foregroundStyle(.secondary)
        case let .container(record, _):
            Text(verbatim: record.version ?? "-")
                .font(MCTypography.tabular)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func loadCell(_ row: StudioLibraryTableRow) -> some View {
        switch row.kind {
        case .native(let app):
            let ratio = app.pixelBudgetRatioCached
            HStack(spacing: MCSpacing.xSmall) {
                MCMeterBar(value: ratio, tone: StudioAppStatus.loadTone(ratio), height: 4)
                    .frame(width: 44)
                Text(verbatim: String(format: "%3.0f%%", ratio * 100))
                    .font(MCTypography.tabular)
                    .foregroundStyle(.secondary)
            }
        case let .container(_, container):
            if let container {
                Text(verbatim: "\(container.cpu)C / \(container.memoryMB / 1024)G")
                    .font(MCTypography.tabular)
                    .foregroundStyle(.secondary)
            } else {
                Text(verbatim: "—")
                    .font(MCTypography.tabular)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func deviceCell(_ row: StudioLibraryTableRow) -> some View {
        switch row.kind {
        case .native(let app):
            HStack(spacing: 4) {
                if app.strictEmulationModeCached {
                    Image(systemName: "lock.shield.fill")
                        .font(.caption)
                        .foregroundStyle(Color.accentColor)
                        .help("strict.banner.title")
                        .accessibilityLabel(Text("strict.banner.title"))
                }
                Text(DeviceProfileOption.displayName(for: app.effectiveIOSDeviceModelCached))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        case let .container(record, _):
            HStack(spacing: 4) {
                Image(systemName: record.isDedicatedContainer ? "lock.shield.fill" : "shippingbox")
                    .font(.caption)
                    .foregroundStyle(record.isDedicatedContainer ? Color.accentColor : Color.secondary)
                Text(
                    record.isDedicatedContainer
                        ? "studio.library.installToContainer.modeDedicated"
                        : "studio.library.installToContainer.modeShared"
                )
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
        }
    }

    @ViewBuilder
    private func liveCell(_ row: StudioLibraryTableRow, telemetryStore: TelemetryStore) -> some View {
        switch row.kind {
        case .native(let app):
            NativeLiveTelemetryCell(channel: telemetryStore.channel(for: app.info.bundleIdentifier))
        case let .container(_, container):
            Text(verbatim: container?.mode.rawValue.uppercased() ?? "—")
                .font(MCTypography.captionMono)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func shieldNetCell(_ row: StudioLibraryTableRow, telemetryStore: TelemetryStore) -> some View {
        switch row.kind {
        case .native(let app):
            NativeShieldNetCell(channel: telemetryStore.channel(for: app.info.bundleIdentifier))
        case let .container(_, container):
            Text(verbatim: container?.apiPort.map { ":\($0)" } ?? "—")
                .font(MCTypography.captionMono)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func rowContextMenu(for selectedID: String?, rows: [StudioLibraryTableRow]) -> some View {
        if let selectedID, let row = rows.first(where: { $0.id == selectedID }) {
            switch row.kind {
            case .native(let target):
                StudioAppContextMenu(
                    app: target,
                    shell: shell,
                    onClearPreferences: onClearPreferences,
                    onClearPlayChain: onClearPlayChain
                )
                .environment(dependencies)
                .environment(navState)
            case let .container(record, container):
                if let runtime = containerRuntime {
                    let isLive = container?.state == .running || container?.state == .booting
                    Button("action.launch", systemImage: "play.fill") {
                        Task { await runtime.launchLibraryContainerApp(record) }
                    }
                    .disabled(!runtime.isVPhoneInstalled || runtime.isBusy)
                    if isLive {
                        Button("containers.action.stop", systemImage: "stop.fill") {
                            Task { await runtime.terminateLibraryContainerApp(record) }
                        }
                        .disabled(!runtime.isVPhoneInstalled || runtime.isBusy)
                        if !record.isDedicatedContainer {
                            Button("containers.action.stopContainer", systemImage: "power") {
                                Task { await runtime.stopContainer(id: record.containerID) }
                            }
                            .disabled(!runtime.isVPhoneInstalled || runtime.isBusy)
                        }
                    }
                    Divider()
                    Button("containers.action.detail", systemImage: "slider.horizontal.3") {
                        runtime.selectedContainerID = record.containerID
                        shell.navigate(to: .module(MCContainerRuntimeModule.moduleID), navState: navState)
                    }
                    Divider()
                    Button("action.uninstall", systemImage: "trash", role: .destructive) {
                        pendingContainerUninstall = (record, false)
                    }
                    .disabled(!runtime.isVPhoneInstalled || runtime.isBusy)
                    if record.isDedicatedContainer {
                        Button(
                            "studio.library.containerApp.uninstallAndRemoveContainer",
                            systemImage: "trash.slash",
                            role: .destructive
                        ) {
                            pendingContainerUninstall = (record, true)
                        }
                        .disabled(!runtime.isVPhoneInstalled || runtime.isBusy)
                    }
                }
            }
        }
    }

    private func handlePrimaryAction(rowID: String?, rows: [StudioLibraryTableRow]) {
        guard let rowID, let row = rows.first(where: { $0.id == rowID }) else { return }
        switch row.kind {
        case .native(let target):
            if target.isRunning, target.activateRunningApplication() { return }
            guard !target.isBusy else { return }
            Task(priority: .userInitiated) { await target.launch() }
        case let .container(record, _):
            guard let runtime = containerRuntime,
                  runtime.isVPhoneInstalled,
                  !runtime.isBusy,
                  !runtime.activeAppOperationIDs.contains(record.id) else {
                return
            }
            Task(priority: .userInitiated) {
                await runtime.launchLibraryContainerApp(record)
            }
        }
    }
}

private struct NativeLiveTelemetryCell: View {
    let channel: TelemetryStore.BundleChannel

    var body: some View {
        if let snap = channel.snapshot, let t0 = snap.tier0 {
            let fps = (snap.tier1?.presentedFps ?? 0) > 0
                ? String(format: "%.0f FPS · ", snap.tier1?.presentedFps ?? 0)
                : ""
            let cpuText = String(format: "%.0f%%", t0.cpuPercent)
            let memText = MCTelemetryFormatter.bytes(t0.physFootprintBytes)
            Text(verbatim: "\(fps)\(cpuText) · \(memText)")
                .font(MCTypography.captionMono)
                .lineLimit(1)
        } else {
            Text(verbatim: "—")
                .font(MCTypography.captionMono)
                .foregroundStyle(.secondary)
        }
    }
}

private struct NativeShieldNetCell: View {
    let channel: TelemetryStore.BundleChannel

    var body: some View {
        if let snap = channel.snapshot {
            let rate = (snap.network?.rxBytesPerSec ?? 0) + (snap.network?.txBytesPerSec ?? 0)
            let shieldText = MCTelemetryFormatter.compactCount(snap.totalShieldHits)
            Text(verbatim: "\(shieldText) · \(MCTelemetryFormatter.rate(rate))")
                .font(MCTypography.captionMono)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        } else {
            Text(verbatim: "—")
                .font(MCTypography.captionMono)
                .foregroundStyle(.secondary)
        }
    }
}

private struct ContainerRowIconView: View {
    @Environment(PlayCoverDependencies.self) private var dependencies
    let record: MCInstalledContainerAppRecord
    let containerRuntime: MCContainerRuntimeCoordinator?
    let nativeMatch: PlayApp?

    @State private var loadedIcon: NSImage?

    var body: some View {
        let resolvedIcon = loadedIcon ?? containerRuntime?.cachedIconImage(for: record)
        Group {
            if let nsImage = resolvedIcon {
                Image(nsImage: nsImage)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 24, height: 24)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            } else if let nativeMatch {
                AppIconView(app: nativeMatch, size: 24, cornerRadius: 6)
                    .environment(dependencies)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.accentColor.opacity(0.16))
                    Image(systemName: "shippingbox.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                }
                .frame(width: 24, height: 24)
            }
        }
        .task(id: record.id) {
            if let containerRuntime {
                loadedIcon = await containerRuntime.loadIconImageIfNeeded(for: record)
            }
        }
    }
}
