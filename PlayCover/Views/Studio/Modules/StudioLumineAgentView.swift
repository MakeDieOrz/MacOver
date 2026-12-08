//
//  StudioLumineAgentView.swift
//  PlayCover
//
//  Lumine 2 visual agent console: target selection, inference endpoint & consent,
//  local runtime status, live telemetry, and emergency takeover feedback.
//

import PlayCoverCore
import PlayCoverLumine
import SwiftUI

struct StudioLumineAgentView: View {
    let context: MCWorkspaceModuleContext

    @State private var selectedBundleID: String = ""
    @State private var newEndpointName: String = ""
    @State private var newEndpointURL: String = ""
    @State private var newEndpointModel: String = "lumine-2"
    @State private var newEndpointToken: String = ""
    @State private var allowInsecureLAN: Bool = false
    @State private var uiErrorMessage: String?

    private var coordinator: LumineAgentCoordinator {
        context.dependencies.lumineCoordinator
    }

    private var nativeApps: [PlayApp] {
        context.dependencies.appsVM.apps
    }

    var body: some View {
        ScrollView {
            MCMasonryLayout(minColumnWidth: 360) {
                sessionCard
                endpointCard
                runtimePermissionsCard
                telemetryCard
            }
            .padding(MCSpacing.canvas)
        }
        .scrollEdgeEffectStyle(.soft, for: .top)
        .background { MCCanvasBackdrop(tone: coordinator.isRunning ? .positive : .neutral) }
        .onAppear {
            coordinator.refreshEnvironmentStatus()
            syncInitialBundleSelection()
        }
        .accessibilityIdentifier("studio.lumine")
    }

    private var sessionCard: some View {
        MCSettingCard(
            titleKey: "lumine.session.section",
            subtitleKey: "lumine.session.subtitle",
            systemImage: "sparkles.rectangle.stack",
            tone: coordinator.isRunning ? .positive : .accent
        ) {
            MCSettingRow("lumine.session.status") {
                MCStatusPill(verbatim: coordinator.sessionState.slug, tone: sessionTone)
            }
            MCRowDivider()
            MCSettingRow("lumine.session.targetApp", detailKey: "lumine.session.nativeOnlyNote") {
                Picker("", selection: $selectedBundleID) {
                    ForEach(nativeApps, id: \.info.bundleIdentifier) { app in
                        Text(verbatim: app.name).tag(app.info.bundleIdentifier)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 220)
            }
            MCRowDivider()
            MCSettingRow("lumine.session.template") {
                Picker("", selection: Binding(
                    get: { coordinator.selectedTemplateID },
                    set: { coordinator.selectedTemplateID = $0 }
                )) {
                    ForEach(LuminePromptCatalog.builtInTemplates) { tmpl in
                        Text(verbatim: tmpl.displayName).tag(tmpl.id)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 220)
            }
            MCRowDivider()
            MCSettingRow("lumine.session.instruction") {
                TextField(
                    "",
                    text: Binding(
                        get: { coordinator.currentInstruction },
                        set: { coordinator.currentInstruction = $0 }
                    )
                )
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 220)
            }
            MCRowDivider()
            HStack(spacing: MCSpacing.small) {
                if coordinator.isRunning {
                    Button {
                        Task { await coordinator.pauseSession(reason: "Paused from Studio") }
                    } label: {
                        Text("lumine.action.pause")
                    }
                    Button(role: .destructive) {
                        Task { await coordinator.stopSession(reason: "Stopped from Studio") }
                    } label: {
                        Text("lumine.action.stop")
                    }
                } else {
                    Button {
                        startSelectedSession()
                    } label: {
                        Text("lumine.action.start")
                    }
                    .disabled(selectedBundleID.isEmpty)
                }
                Spacer(minLength: 0)
            }
            .padding(.top, MCSpacing.small)

            if let alert = coordinator.paymentGuardAlert, !alert.isEmpty {
                MCRowDivider()
                MCNoteRow(verbatim: alert, tone: .critical)
            }
            if let uiErrorMessage, !uiErrorMessage.isEmpty {
                MCRowDivider()
                MCNoteRow(verbatim: uiErrorMessage, tone: .critical)
            }
        }
    }

    private var endpointCard: some View {
        MCSettingCard(
            titleKey: "lumine.endpoint.section",
            subtitleKey: "lumine.endpoint.subtitle",
            systemImage: "network.badge.shield.half.filled",
            tone: .info
        ) {
            MCSettingRow("lumine.endpoint.active") {
                Picker("", selection: Binding(
                    get: { coordinator.selectedEndpointID },
                    set: { coordinator.selectedEndpointID = $0 }
                )) {
                    ForEach(coordinator.endpoints) { endpoint in
                        Text(verbatim: endpoint.displayName).tag(endpoint.id)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 220)
            }
            if let current = coordinator.selectedEndpoint, current.isRemoteNetworkEndpoint {
                MCRowDivider()
                MCToggleRow(
                    titleKey: "lumine.endpoint.remoteConsent",
                    isOn: Binding(
                        get: { coordinator.hasRemoteConsent(for: current) },
                        set: { coordinator.setRemoteConsent($0, for: current) }
                    ),
                    detailKey: "lumine.endpoint.remoteConsentNote"
                )
            }
            MCRowDivider()
            VStack(alignment: .leading, spacing: MCSpacing.xSmall) {
                Text("lumine.endpoint.addHeader")
                    .font(MCTypography.caption)
                    .foregroundStyle(.secondary)
                TextField("Name", text: $newEndpointName)
                    .textFieldStyle(.roundedBorder)
                TextField("https://api.example.com/v1", text: $newEndpointURL)
                    .textFieldStyle(.roundedBorder)
                HStack(spacing: MCSpacing.small) {
                    TextField("Model", text: $newEndpointModel)
                        .textFieldStyle(.roundedBorder)
                    SecureField("Bearer Token", text: $newEndpointToken)
                        .textFieldStyle(.roundedBorder)
                }
                Toggle(isOn: $allowInsecureLAN) {
                    Text("lumine.endpoint.allowLAN")
                        .font(MCTypography.caption)
                }
                HStack {
                    Button {
                        addCustomEndpoint()
                    } label: {
                        Text("lumine.endpoint.save")
                    }
                    .disabled(newEndpointURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if let current = coordinator.selectedEndpoint,
                       current.id != LumineAgentCoordinator.localRuntimeEndpointID {
                        Button(role: .destructive) {
                            coordinator.removeEndpoint(id: current.id)
                        } label: {
                            Text("lumine.endpoint.remove")
                        }
                    }
                }
            }
            .padding(.vertical, MCSpacing.small)
        }
    }

    private var runtimePermissionsCard: some View {
        MCSettingCard(
            titleKey: "lumine.permissions.section",
            subtitleKey: "lumine.permissions.subtitle",
            systemImage: "lock.shield",
            tone: .neutral
        ) {
            MCSettingRow("lumine.permissions.screenRecording") {
                HStack(spacing: MCSpacing.xSmall) {
                    MCStatusPill(
                        coordinator.screenRecordingGranted
                            ? "lumine.permissions.granted"
                            : "lumine.permissions.missing",
                        tone: coordinator.screenRecordingGranted ? .positive : .caution
                    )
                    if !coordinator.screenRecordingGranted {
                        Button {
                            coordinator.requestScreenRecordingPermission()
                        } label: {
                            Text("lumine.permissions.request")
                        }
                    }
                }
            }
            MCRowDivider()
            MCSettingRow("lumine.permissions.inputMonitoring") {
                HStack(spacing: MCSpacing.xSmall) {
                    MCStatusPill(
                        coordinator.inputMonitoringGranted
                            ? "lumine.permissions.granted"
                            : "lumine.permissions.missing",
                        tone: coordinator.inputMonitoringGranted ? .positive : .caution
                    )
                    if !coordinator.inputMonitoringGranted {
                        Button {
                            coordinator.requestInputMonitoringPermission()
                        } label: {
                            Text("lumine.permissions.request")
                        }
                    }
                }
            }
            MCRowDivider()
            MCSettingRow("lumine.runtime.localStatus", detailKey: "lumine.runtime.memoryNote") {
                HStack(spacing: MCSpacing.xSmall) {
                    if let info = coordinator.runtimeInstallInfo {
                        MCStatusPill(verbatim: info.version, tone: .positive)
                    } else {
                        MCStatusPill("lumine.runtime.notInstalled", tone: .neutral)
                    }
                    Button {
                        installLocalRuntime()
                    } label: {
                        if coordinator.isInstallingRuntime {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Text(
                                coordinator.runtimeInstallInfo == nil
                                    ? "lumine.runtime.install"
                                    : "lumine.runtime.update"
                            )
                        }
                    }
                    .disabled(coordinator.isInstallingRuntime)
                }
            }
            MCRowDivider()
            MCSettingRow("lumine.runtime.channel") {
                Picker("", selection: Binding(
                    get: { coordinator.selectedRuntimeChannel },
                    set: { coordinator.selectedRuntimeChannel = $0 }
                )) {
                    Text("lumine.runtime.channel.stable").tag(LumineRuntimeChannel.stable)
                    Text("lumine.runtime.channel.preview").tag(LumineRuntimeChannel.preview)
                }
                .labelsHidden()
                .frame(maxWidth: 180)
            }
            if let message = coordinator.runtimeInstallMessage, !message.isEmpty {
                MCRowDivider()
                MCNoteRow(
                    verbatim: message,
                    tone: coordinator.runtimeInstallInfo != nil ? .positive : .critical
                )
            }
            MCRowDivider()
            MCNoteRow("lumine.takeover.shortcutNote", tone: .info, systemImage: "hand.raised")
            MCRowDivider()
            MCNoteRow("lumine.runtime.backgroundWindowNote", tone: .caution, systemImage: "macwindow")
        }
    }

    private var telemetryCard: some View {
        MCSettingCard(
            titleKey: "lumine.telemetry.section",
            subtitleKey: "lumine.telemetry.subtitle",
            systemImage: "waveform.path.ecg",
            tone: .accent
        ) {
            MCSettingRow("lumine.telemetry.turns") {
                Text(verbatim: "\(coordinator.turnCount)")
                    .font(MCTypography.tabularStrong)
            }
            MCRowDivider()
            MCSettingRow("lumine.telemetry.guestMode") {
                MCStatusPill(verbatim: coordinator.guestMode.label, tone: .info)
            }
            MCRowDivider()
            MCSettingRow("lumine.telemetry.frameDelta") {
                Text(verbatim: String(format: "%.4f", coordinator.lastFrameDelta))
                    .font(MCTypography.tabularStrong)
            }
            if let latency = coordinator.lastLatencyMs {
                MCRowDivider()
                MCSettingRow("lumine.telemetry.latency") {
                    Text(verbatim: String(format: "%.0f ms", latency))
                        .font(MCTypography.tabularStrong)
                }
            }
            MCRowDivider()
            MCToggleRow(
                titleKey: "lumine.eval.recordToggle",
                isOn: Binding(
                    get: { coordinator.evalRecordingEnabled },
                    set: { coordinator.evalRecordingEnabled = $0 }
                )
            )
            if !coordinator.lastSlicesSummary.isEmpty {
                MCRowDivider()
                MCNoteRow(verbatim: coordinator.lastSlicesSummary, tone: .neutral)
            }
            if let thought = coordinator.lastThought, !thought.isEmpty {
                MCRowDivider()
                MCNoteRow(verbatim: thought, tone: .info)
            }
        }
    }

    private var sessionTone: MCTone {
        switch coordinator.sessionState {
        case .running:
            return .positive
        case .starting, .paused, .stopping:
            return .caution
        case .error:
            return .critical
        case .idle:
            return .neutral
        }
    }

    private func syncInitialBundleSelection() {
        if selectedBundleID.isEmpty, let first = nativeApps.first {
            selectedBundleID = first.info.bundleIdentifier
        }
    }

    private func startSelectedSession() {
        uiErrorMessage = nil
        let target = selectedBundleID
        Task {
            do {
                try await coordinator.startSession(bundleID: target)
            } catch {
                uiErrorMessage = error.localizedDescription
            }
        }
    }

    private func addCustomEndpoint() {
        uiErrorMessage = nil
        guard let parsed = URL(string: newEndpointURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              let host = parsed.host,
              !host.isEmpty else {
            uiErrorMessage = "Invalid endpoint URL."
            return
        }
        let transport: LumineTransport = .http(parsed)
        let kind: LumineEndpointKind = LumineEndpointSecurityPolicy.isLoopbackHost(host) ? .dev : .remote
        let title = newEndpointName.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = newEndpointModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let endpoint = LumineEndpoint(
            id: "custom-\(UUID().uuidString.prefix(8))",
            displayName: title.isEmpty ? host : title,
            kind: kind,
            transport: transport,
            allowInsecureLANHTTP: allowInsecureLAN,
            modelName: model.isEmpty ? "lumine-2" : model
        )
        do {
            try coordinator.saveEndpoint(endpoint, bearerToken: newEndpointToken)
            newEndpointName = ""
            newEndpointURL = ""
            newEndpointToken = ""
        } catch {
            uiErrorMessage = error.localizedDescription
        }
    }

    private func installLocalRuntime() {
        uiErrorMessage = nil
        Task {
            do {
                _ = try await coordinator.installLocalRuntime()
            } catch {
                uiErrorMessage = error.localizedDescription
            }
        }
    }
}
