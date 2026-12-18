//
//  MCContainerSheets.swift
//  PlayCover
//

import AppKit
import MacOverVPhone
import SwiftUI
import UniformTypeIdentifiers

struct MCContainerCreateSheet: View {
    @Environment(MCContainerRuntimeCoordinator.self) private var runtime
    let initialImageReference: String?
    @Binding var isPresented: Bool

    @State private var selectedImageRef = ""
    @State private var name = ""
    @State private var mode: MCContainerExecutionMode = .headless
    @State private var cpu = 6
    @State private var memoryMB = 6144
    @State private var diskGB = 64
    @State private var isolatedKeys = false
    @State private var autoRemove = false
    @State private var ipaPath = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("containers.create.title")
                .font(.title3.bold())

            Form {
                Picker("containers.field.image", selection: $selectedImageRef) {
                    ForEach(runtime.images) { image in
                        let imageRef = image.references.first ?? image.shortID
                        Text(verbatim: imageRef).tag(imageRef)
                    }
                }
                TextField("containers.create.name", text: $name)
                Picker("containers.create.mode", selection: $mode) {
                    Text(verbatim: "Headless").tag(MCContainerExecutionMode.headless)
                    Text(verbatim: "GUI").tag(MCContainerExecutionMode.gui)
                }
                Stepper(value: $cpu, in: 1...16) {
                    Text(verbatim: "vCPU: \(cpu)")
                }
                Stepper(value: $memoryMB, in: 2048...32_768, step: 1024) {
                    Text(verbatim: "Memory: \(memoryMB) MB")
                }
                Stepper(value: $diskGB, in: 16...512, step: 16) {
                    Text(verbatim: "Disk: \(diskGB) GB")
                }
                Toggle("containers.create.isolatedKeys", isOn: $isolatedKeys)
                Toggle("containers.create.autoRemove", isOn: $autoRemove)
                HStack {
                    TextField("containers.create.optionalIPA", text: $ipaPath)
                    Button("containers.action.browse") {
                        pickIPA()
                    }
                }
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button("button.Cancel") {
                    isPresented = false
                }
                Button("containers.action.runContainer") {
                    submit()
                }
                .buttonStyle(.borderedProminent)
                .disabled(selectedImageRef.isEmpty || runtime.isBusy)
            }
        }
        .padding(20)
        .frame(width: 500)
        .onAppear {
            if let initialImageReference, !initialImageReference.isEmpty {
                selectedImageRef = initialImageReference
            } else {
                selectedImageRef = runtime.images.first?.references.first ?? runtime.images.first?.shortID ?? ""
            }
            if let image = runtime.images.first(where: { $0.references.contains(selectedImageRef) }) {
                cpu = image.defaultCPU
                memoryMB = image.defaultMemoryMB
                diskGB = image.defaultDiskGB
            }
        }
    }

    private func pickIPA() {
        let ipaType = UTType(filenameExtension: "ipa") ?? .item
        if let url = MCFilePanels.openModal(MCFilePanels.OpenConfig(allowedContentTypes: [ipaType])).first {
            ipaPath = url.path
        }
    }

    private func submit() {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedIPA = ipaPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let expandedIPA = trimmedIPA.isEmpty ? "" : (trimmedIPA as NSString).expandingTildeInPath
        let options = MCContainerRunOptions(
            createOptions: MCContainerCreateOptions(
                imageReference: selectedImageRef,
                name: trimmedName.isEmpty ? nil : trimmedName,
                mode: mode,
                cpu: cpu,
                memoryMB: memoryMB,
                diskGB: diskGB,
                isolatedKeys: isolatedKeys,
                autoRemove: autoRemove
            ),
            ipaPath: expandedIPA.isEmpty ? nil : expandedIPA,
            launchEntrypoint: true
        )
        isPresented = false
        Task { await runtime.runContainer(options: options) }
    }
}

struct MCImagePullSheet: View {
    @Environment(MCContainerRuntimeCoordinator.self) private var runtime
    @Binding var isPresented: Bool

    @State private var spec = "default"
    @State private var tag = ""
    @State private var deviceModel = "iPhone17,3"
    @State private var cpu = 6
    @State private var memoryMB = 6144
    @State private var diskGB = 64

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("containers.pull.title")
                .font(.title3.bold())

            Form {
                TextField("containers.pull.spec", text: $spec)
                TextField("containers.pull.tag", text: $tag)
                TextField("containers.pull.device", text: $deviceModel)
                Stepper(value: $cpu, in: 1...16) {
                    Text(verbatim: "vCPU: \(cpu)")
                }
                Stepper(value: $memoryMB, in: 2048...32_768, step: 1024) {
                    Text(verbatim: "Memory: \(memoryMB) MB")
                }
                Stepper(value: $diskGB, in: 16...512, step: 16) {
                    Text(verbatim: "Disk: \(diskGB) GB")
                }
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button("button.Cancel") {
                    isPresented = false
                }
                Button("containers.action.pullImage") {
                    let trimmedSpec = spec.trimmingCharacters(in: .whitespacesAndNewlines)
                    let trimmedTag = tag.trimmingCharacters(in: .whitespacesAndNewlines)
                    let input = MCImagePullInput(
                        spec: trimmedSpec,
                        tag: trimmedTag.isEmpty ? nil : trimmedTag,
                        deviceModel: deviceModel.trimmingCharacters(in: .whitespacesAndNewlines),
                        cpu: cpu,
                        memoryMB: memoryMB,
                        diskGB: diskGB
                    )
                    isPresented = false
                    Task { await runtime.pullImage(input) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(spec.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || runtime.isBusy)
            }
        }
        .padding(20)
        .frame(width: 480)
    }
}

struct MCCoverfileBuildSheet: View {
    @Environment(MCContainerRuntimeCoordinator.self) private var runtime
    @Binding var isPresented: Bool

    @State private var tag = "app:dev"
    @State private var contextPath = ""
    @State private var coverfilePath = ""
    @State private var noCache = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("containers.build.title")
                .font(.title3.bold())

            Form {
                TextField("containers.build.tag", text: $tag)
                HStack {
                    TextField("containers.build.context", text: $contextPath)
                    Button("containers.action.browse") { pickContext() }
                }
                HStack {
                    TextField("containers.build.coverfile", text: $coverfilePath)
                    Button("containers.action.browse") { pickCoverfile() }
                }
                Toggle("containers.build.noCache", isOn: $noCache)
            }
            .formStyle(.grouped)

            if !runtime.buildEvents.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(runtime.buildEvents.indices, id: \.self) { index in
                            let event = runtime.buildEvents[index]
                            let marker = event.cached ? " [CACHED]" : ""
                            Text(verbatim: "Step \(event.stepIndex)/\(event.totalSteps): \(event.instruction)\(marker)")
                                .font(MCTypography.captionMono)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 120)
                .padding(8)
                .mcSurface(.sunken, cornerRadius: MCRadius.control)
            }

            HStack {
                Spacer()
                Button("button.Close") {
                    isPresented = false
                }
                Button("containers.action.buildCoverfile") {
                    let cleanContext = (
                        contextPath.trimmingCharacters(in: .whitespacesAndNewlines) as NSString
                    ).expandingTildeInPath
                    let ctxURL = URL(fileURLWithPath: cleanContext, isDirectory: true)
                    let trimmedCoverfile = coverfilePath.trimmingCharacters(in: .whitespacesAndNewlines)
                    let fileURL: URL
                    if trimmedCoverfile.isEmpty {
                        fileURL = ctxURL.appendingPathComponent("Coverfile")
                    } else {
                        let expandedCoverfile = (trimmedCoverfile as NSString).expandingTildeInPath
                        fileURL = URL(fileURLWithPath: expandedCoverfile)
                    }
                    let cleanTag = tag.trimmingCharacters(in: .whitespacesAndNewlines)
                    Task {
                        let built = await runtime.buildCoverfile(
                            coverfileURL: fileURL,
                            contextDirectory: ctxURL,
                            tag: cleanTag,
                            noCache: noCache
                        )
                        if built != nil {
                            isPresented = false
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(
                    tag.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || contextPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || runtime.isBusy
                )
            }
        }
        .padding(20)
        .frame(width: 540)
    }

    private func pickContext() {
        let cfg = MCFilePanels.OpenConfig(canChooseFiles: false, canChooseDirectories: true)
        if let url = MCFilePanels.openModal(cfg).first {
            contextPath = url.path
            let candidate = url.appendingPathComponent("Coverfile")
            if coverfilePath.isEmpty && FileManager.default.fileExists(atPath: candidate.path) {
                coverfilePath = candidate.path
            }
        }
    }

    private func pickCoverfile() {
        if let url = MCFilePanels.openModal().first {
            coverfilePath = url.path
            if contextPath.isEmpty {
                contextPath = url.deletingLastPathComponent().path
            }
        }
    }
}

struct MCContainerCommitSheet: View {
    @Environment(MCContainerRuntimeCoordinator.self) private var runtime
    let container: MCContainerRecord
    let onClose: () -> Void

    @State private var newTag = "snapshot:latest"

    private var liveContainer: MCContainerRecord {
        runtime.containers.first(where: { $0.id == container.id }) ?? container
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("containers.commit.title")
                .font(.title3.bold())
            Text(verbatim: "\(liveContainer.name) (\(liveContainer.shortID))")
                .font(MCTypography.captionMono)
                .foregroundStyle(.secondary)
            TextField("containers.build.tag", text: $newTag)
                .textFieldStyle(.roundedBorder)

            HStack {
                Spacer()
                Button("button.Cancel", action: onClose)
                Button("containers.action.commit") {
                    let trimmed = newTag.trimmingCharacters(in: .whitespacesAndNewlines)
                    Task {
                        _ = await runtime.commitContainer(id: liveContainer.id, newTag: trimmed)
                        onClose()
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(
                    newTag.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || liveContainer.state != .stopped
                        || runtime.isBusy
                )
            }
        }
        .padding(20)
        .frame(width: 420)
    }
}

private enum MCContainerDetailTab: String, CaseIterable, Identifiable {
    case checkpoints
    case apps
    case exec
    case logs

    var id: String { rawValue }
}

struct MCContainerDetailSheet: View {
    @Environment(MCContainerRuntimeCoordinator.self) private var runtime
    let container: MCContainerRecord
    let onClose: () -> Void

    @State private var tab: MCContainerDetailTab = .checkpoints
    @State private var checkpointName = ""
    @State private var pendingRemoveCheckpoint: String?
    @State private var commandLine = "ps aux"
    @State private var crashesOnly = false

    private var liveContainer: MCContainerRecord {
        runtime.containers.first(where: { $0.id == container.id }) ?? container
    }

    private var snapshots: [MCContainerSnapshotRecord] {
        runtime.snapshotsByContainerID[liveContainer.id] ?? []
    }

    private var guestApps: [MCGuestAppInfo] {
        runtime.guestAppsByContainerID[liveContainer.id] ?? []
    }

    private var isLive: Bool {
        liveContainer.state == .running || liveContainer.state == .booting
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: liveContainer.name)
                        .font(.title3.bold())
                    Text(verbatim: "\(liveContainer.shortID) - \(liveContainer.imageReference)")
                        .font(MCTypography.captionMono)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                MCStatusPill(verbatim: liveContainer.state.rawValue, tone: isLive ? .positive : .neutral)
            }

            Picker("", selection: $tab) {
                Text("containers.detail.checkpoints").tag(MCContainerDetailTab.checkpoints)
                Text("containers.detail.apps").tag(MCContainerDetailTab.apps)
                Text("containers.detail.exec").tag(MCContainerDetailTab.exec)
                Text("containers.detail.logs").tag(MCContainerDetailTab.logs)
            }
            .labelsHidden()
            .pickerStyle(.segmented)

            Group {
                switch tab {
                case .checkpoints:
                    checkpointsTab
                case .apps:
                    appsTab
                case .exec:
                    execTab
                case .logs:
                    logsTab
                }
            }
            .frame(maxWidth: .infinity, minHeight: 260, alignment: .topLeading)

            HStack {
                Spacer()
                Button("button.Done", action: onClose)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 660, height: 460)
        .task {
            await runtime.loadCheckpoints(containerID: container.id)
            if isLive {
                await runtime.loadGuestApps(containerID: container.id)
            }
        }
    }

    private var checkpointsTab: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                TextField("containers.checkpoints.namePlaceholder", text: $checkpointName)
                    .textFieldStyle(.roundedBorder)
                Button("containers.checkpoints.create") {
                    let clean = checkpointName.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !clean.isEmpty else { return }
                    checkpointName = ""
                    Task { await runtime.createCheckpoint(containerID: container.id, name: clean) }
                }
                .disabled(
                    isLive
                    || checkpointName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || runtime.isBusy
                )
                Button("runtime.preflight.refresh") {
                    Task { await runtime.loadCheckpoints(containerID: container.id) }
                }
            }
            List(snapshots, id: \.name) { snap in
                HStack {
                    Text(verbatim: snap.name)
                        .font(MCTypography.captionMono)
                    Spacer()
                    Button("containers.checkpoints.restore") {
                        Task { await runtime.restoreCheckpoint(containerID: container.id, name: snap.name) }
                    }
                    .disabled(isLive || runtime.isBusy)
                    Button("containers.action.remove", role: .destructive) {
                        pendingRemoveCheckpoint = snap.name
                    }
                    .disabled(isLive || runtime.isBusy)
                }
            }
            .alert(
                "containers.action.remove",
                isPresented: Binding(
                    get: { pendingRemoveCheckpoint != nil },
                    set: { if !$0 { pendingRemoveCheckpoint = nil } }
                )
            ) {
                Button("button.Cancel", role: .cancel) {
                    pendingRemoveCheckpoint = nil
                }
                Button("containers.action.remove", role: .destructive) {
                    if let name = pendingRemoveCheckpoint {
                        pendingRemoveCheckpoint = nil
                        Task { await runtime.removeCheckpoint(containerID: container.id, name: name) }
                    }
                }
            } message: {
                Text(verbatim: pendingRemoveCheckpoint ?? "")
            }
        }
    }

    private var appsTab: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button("runtime.preflight.refresh") {
                    Task { await runtime.loadGuestApps(containerID: container.id) }
                }
                .disabled(!isLive || runtime.isBusy)
                Button("containers.apps.refreshUICache") {
                    Task { await runtime.refreshGuestApps(containerID: container.id) }
                }
                .disabled(!isLive || runtime.isBusy)
                Button("containers.apps.installIPA") {
                    pickIPAForInstall()
                }
                .disabled(!isLive || runtime.isBusy)
                Spacer()
            }
            List(guestApps, id: \.bundleIdentifier) { app in
                HStack {
                    VStack(alignment: .leading) {
                        Text(verbatim: app.name).font(.callout.weight(.medium))
                        Text(verbatim: app.bundleIdentifier)
                            .font(MCTypography.captionMono)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("action.launch") {
                        Task { await runtime.launchGuestApp(containerID: container.id, bundleID: app.bundleIdentifier) }
                    }
                    .disabled(!isLive || runtime.isBusy)
                    Button("containers.action.stop") {
                        Task {
                            await runtime.terminateGuestApp(containerID: container.id, bundleID: app.bundleIdentifier)
                        }
                    }
                    .disabled(!isLive || runtime.isBusy)
                }
            }
        }
    }

    private var execTab: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                TextField("containers.exec.placeholder", text: $commandLine)
                    .textFieldStyle(.roundedBorder)
                Button("containers.exec.run") {
                    Task { await runtime.runExec(containerID: container.id, commandLine: commandLine) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!isLive || runtime.isBusy)
            }
            ScrollView {
                Text(verbatim: runtime.execOutput)
                    .font(MCTypography.captionMono)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .padding(8)
            .mcSurface(.sunken, cornerRadius: MCRadius.control)
        }
    }

    private var logsTab: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Toggle("containers.logs.crashesOnly", isOn: $crashesOnly)
                Button("runtime.preflight.refresh") {
                    Task { await runtime.loadLogs(containerID: container.id, crashesOnly: crashesOnly) }
                }
                .disabled(!isLive || runtime.isBusy)
                Button("action.copy") {
                    runtime.selectedLogs.copyToClipBoard()
                }
                Spacer()
            }
            ScrollView {
                Text(verbatim: runtime.selectedLogs)
                    .font(MCTypography.captionMono)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .padding(8)
            .mcSurface(.sunken, cornerRadius: MCRadius.control)
        }
    }

    private func pickIPAForInstall() {
        let ipaType = UTType(filenameExtension: "ipa") ?? .item
        if let url = MCFilePanels.openModal(MCFilePanels.OpenConfig(allowedContentTypes: [ipaType])).first {
            Task { await runtime.installGuestIPA(containerID: container.id, ipaURL: url) }
        }
    }
}

private enum MCContainerInstallPlacement: String, CaseIterable, Identifiable {
    case shared
    case dedicated

    var id: String { rawValue }
}

struct MCInstallToContainerSheet: View {
    @Environment(MCContainerRuntimeCoordinator.self) private var runtime
    @Binding var isPresented: Bool
    let onOpenContainers: () -> Void
    let onInstalled: () -> Void

    @State private var ipaPath = ""
    @State private var ipaPathExists = false
    @State private var ipaFileSizeBytes: Int64?
    @State private var metadata: MCIPAMetadata?
    @State private var placement: MCContainerInstallPlacement = .shared
    @State private var selectedTargetContainerID = ""
    @State private var selectedImageRef = ""
    @State private var installError: String?

    private var sharedContainers: [MCContainerRecord] {
        runtime.containers.filter { $0.labels["org.macover.role"] != "dedicated" }
    }

    private var needsBaseImageSelection: Bool {
        placement == .dedicated || (sharedContainers.isEmpty && selectedTargetContainerID.isEmpty)
    }

    private var resolvedBaseImageRef: String {
        if !selectedImageRef.isEmpty {
            return selectedImageRef
        }
        return runtime.images.first(where: { $0.references.contains("ios:base") })?.references.first
            ?? runtime.images.first?.references.first
            ?? runtime.images.first?.id
            ?? ""
    }

    private var canSubmit: Bool {
        guard runtime.isVPhoneInstalled,
              runtime.preflightReport?.isReady != false,
              !runtime.isBusy else {
            return false
        }
        let trimmed = ipaPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              ipaPathExists,
              (ipaFileSizeBytes ?? 1) > 0 else {
            return false
        }
        if needsBaseImageSelection {
            return !resolvedBaseImageRef.isEmpty
        }
        return true
    }

    private var isLargeIPA: Bool {
        (ipaFileSizeBytes ?? 0) >= 100 * 1024 * 1024
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("studio.library.installToContainer.title")
                .font(.title3.bold())

            Text("studio.library.installToContainer.subtitle")
                .font(.callout)
                .foregroundStyle(.secondary)

            preflightBanner

            Form {
                HStack {
                    TextField("studio.library.installToContainer.ipaPath", text: $ipaPath)
                        .textFieldStyle(.roundedBorder)
                    Button("containers.action.browse") {
                        pickIPA()
                    }
                    .disabled(runtime.isBusy)
                }

                if let metadata {
                    LabeledContent("playapp.bundleId", value: metadata.bundleIdentifier)
                    LabeledContent("playapp.name", value: metadata.displayName)
                    if let version = metadata.version {
                        LabeledContent("playapp.version", value: version)
                    }
                }

                if let ipaFileSizeBytes {
                    LabeledContent(
                        "studio.library.installToContainer.fileSize",
                        value: ByteCountFormatter.string(fromByteCount: ipaFileSizeBytes, countStyle: .file)
                    )
                }

                Picker("studio.library.installToContainer.mode", selection: $placement) {
                    Text("studio.library.installToContainer.modeShared")
                        .tag(MCContainerInstallPlacement.shared)
                    Text("studio.library.installToContainer.modeDedicated")
                        .tag(MCContainerInstallPlacement.dedicated)
                }
                .disabled(runtime.isBusy)

                if placement == .shared && !sharedContainers.isEmpty {
                    Picker("studio.library.installToContainer.targetContainer", selection: $selectedTargetContainerID) {
                        Text("studio.library.installToContainer.autoPrimary").tag("")
                        ForEach(sharedContainers) { ctr in
                            Text(verbatim: "\(ctr.name) (\(ctr.state.rawValue))").tag(ctr.id)
                        }
                    }
                    .disabled(runtime.isBusy)
                }

                if needsBaseImageSelection && !runtime.images.isEmpty {
                    Picker("containers.create.image", selection: $selectedImageRef) {
                        ForEach(runtime.images) { image in
                            let label = image.references.first ?? image.shortID
                            Text(verbatim: label).tag(label)
                        }
                    }
                    .disabled(runtime.isBusy)
                }
            }
            .formStyle(.grouped)

            if isLargeIPA {
                MCNoteRow(
                    "studio.library.installToContainer.largeIPAHint",
                    tone: .info,
                    systemImage: "clock.arrow.circlepath"
                )
            }

            if let installError {
                Text(verbatim: installError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(3)
            }

            if runtime.isBusy, let action = runtime.busyAction {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(verbatim: action)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            HStack {
                Spacer()
                Button("button.Cancel") {
                    isPresented = false
                }
                .disabled(runtime.isBusy)

                Button("containers.apps.installIPA") {
                    Task { await submitInstall() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canSubmit)
            }
        }
        .padding(20)
        .frame(width: 520)
        .interactiveDismissDisabled(runtime.isBusy)
        .task {
            if runtime.preflightReport == nil && !runtime.isBusy {
                await runtime.refreshAll(runCLIPreflight: false, reconcile: true)
            }
        }
        .onAppear {
            if selectedImageRef.isEmpty {
                selectedImageRef = resolvedBaseImageRef
            }
            runtime.reloadStoreSnapshots(reconcile: false)
        }
        .task(id: ipaPath) {
            await inspectSelectedIPAAsync(at: ipaPath)
        }
    }

    @ViewBuilder
    private var preflightBanner: some View {
        if !runtime.isVPhoneInstalled {
            MCNoteRow(
                text: Text("studio.library.installToContainer.vphoneMissing"),
                tone: .critical,
                systemImage: "exclamationmark.octagon.fill"
            ) {
                Button("studio.module.containers_runtime.title") {
                    isPresented = false
                    onOpenContainers()
                }
                .buttonStyle(.mcSecondary)
            }
        } else if runtime.preflightReport?.isReady == false {
            MCNoteRow(
                text: Text("studio.library.installToContainer.hostNotReady"),
                tone: .caution,
                systemImage: "exclamationmark.triangle.fill"
            ) {
                Button("studio.module.containers_runtime.title") {
                    isPresented = false
                    onOpenContainers()
                }
                .buttonStyle(.mcSecondary)
            }
        } else if needsBaseImageSelection && runtime.images.isEmpty {
            MCNoteRow(
                text: Text("studio.library.installToContainer.noBaseImage"),
                tone: .caution,
                systemImage: "exclamationmark.triangle.fill"
            ) {
                Button("studio.module.containers_runtime.title") {
                    isPresented = false
                    onOpenContainers()
                }
                .buttonStyle(.mcSecondary)
            }
        }
    }

    private func inspectSelectedIPAAsync(at rawPath: String) async {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let expanded = (trimmed as NSString).expandingTildeInPath
        guard !expanded.isEmpty else {
            ipaPathExists = false
            metadata = nil
            ipaFileSizeBytes = nil
            return
        }
        let info: (exists: Bool, size: Int64?, metadata: MCIPAMetadata?) = await Task.detached(
            priority: .userInitiated
        ) {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: expanded, isDirectory: &isDirectory),
                  !isDirectory.boolValue else {
                return (false, nil, nil)
            }
            let url = URL(fileURLWithPath: expanded)
            let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
            let size = (attrs?[.size] as? NSNumber)?.int64Value
            let meta = MCIPAInspector.inspect(ipaURL: url)
            return (true, size, meta)
        }.value
        guard !Task.isCancelled else { return }
        ipaPathExists = info.exists
        ipaFileSizeBytes = info.size
        metadata = info.metadata
    }

    private func pickIPA() {
        let ipaType = UTType(filenameExtension: "ipa") ?? .item
        if let url = MCFilePanels.openModal(MCFilePanels.OpenConfig(allowedContentTypes: [ipaType])).first {
            ipaPath = url.path
            installError = nil
        }
    }

    private func submitInstall() async {
        let trimmed = ipaPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = URL(fileURLWithPath: (trimmed as NSString).expandingTildeInPath)
        installError = nil
        let targetID: String? = (placement == .shared && !selectedTargetContainerID.isEmpty)
            ? selectedTargetContainerID
            : nil
        let baseRef: String? = resolvedBaseImageRef.isEmpty ? nil : resolvedBaseImageRef
        let installed = await runtime.installIPAIntoLibrary(
            ipaURL: url,
            targetContainerID: targetID,
            isolatedContainer: placement == .dedicated,
            baseImageRef: baseRef
        )
        if installed != nil {
            isPresented = false
            onInstalled()
        } else {
            installError = runtime.lastError
        }
    }
}
