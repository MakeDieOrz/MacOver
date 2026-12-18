//
//  StudioNetworkSettingsCards.swift
//  PlayCover
//
//  Per-app proxy/MITM, certificate shelf and rule studio. Shared by the App Stage Network
//  tab and the Network Workbench.
//

import AppKit
import PlayCoverCore
import PlayCoverNetwork
import SwiftUI
import UniformTypeIdentifiers

struct StudioProxySettingsCard: View {
    @Environment(MITMProxyCoordinator.self) private var mitm

    var app: PlayApp
    @Bindable var settings: AppSettings

    @State private var newHost = ""

    private var bundleID: String { app.info.bundleIdentifier }

    private var mode: Binding<NetworkProxyMode> {
        Binding(
            get: { NetworkProxyMode(rawValue: settings.settings.networkProxyMode) ?? .direct },
            set: { newMode in
                settings.update { $0.networkProxyMode = newMode.rawValue }
                mitm.syncCertificates(for: bundleID, settings: settings.settings)
            }
        )
    }

    static let portFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .none
        formatter.minimum = 0
        formatter.maximum = 65_535
        return formatter
    }()

    var body: some View {
        let current = mode.wrappedValue
        let interceptActive = current == .builtInMITM || settings.settings.enableCustomCertificates
        MCSettingCard(titleKey: "settings.network.section.proxyMITM", systemImage: "arrow.triangle.branch") {
            MCSettingRow("settings.network.proxyMode", requiresRestart: true) {
                Picker("settings.network.proxyMode", selection: mode) {
                    Text("settings.network.proxyMode.direct").tag(NetworkProxyMode.direct)
                    Text("settings.network.proxyMode.external").tag(NetworkProxyMode.external)
                    Text("settings.network.proxyMode.builtInMITM").tag(NetworkProxyMode.builtInMITM)
                }
                .labelsHidden()
                .fixedSize()
            }
            if current == .external {
                externalRows
            }
            if current == .builtInMITM {
                mitmRows
            }
            if interceptActive {
                MCToggleRow(
                    titleKey: "settings.network.mitmAllHosts",
                    isOn: Binding(
                        get: { settings.settings.mitmAllHosts },
                        set: { newValue in
                            settings.update { $0.mitmAllHosts = newValue }
                            syncLiveMITM()
                        }
                    )
                )
                if !settings.settings.mitmAllHosts {
                    hostsEditor
                }
            }
            if current != .direct {
                MCToggleRow(
                    titleKey: "settings.network.hideProxy",
                    isOn: $settings.settings.hideProxyFromApp,
                    detailKey: "settings.network.hideProxy.help",
                    requiresRestart: true
                )
            }
            if interceptActive {
                MCToggleRow(
                    titleKey: "settings.network.allowPinningBypass",
                    isOn: $settings.settings.mitmAllowPinningBypass,
                    detailKey: "settings.network.allowPinningBypass.help",
                    requiresRestart: true
                )
            }
            if settings.settings.strictEmulationMode {
                MCNoteRow("settings.network.strictModeIndependentNote")
            }
        }
    }

    @ViewBuilder
    private var externalRows: some View {
        MCSettingRow("settings.network.externalProtocol") {
            Picker("settings.network.externalProtocol", selection: Binding(
                get: { ExternalProxyProtocol(rawValue: settings.settings.externalProxyProtocol) ?? .http },
                set: { proto in settings.update { $0.externalProxyProtocol = proto.rawValue } }
            )) {
                Text(verbatim: "HTTP / HTTPS").tag(ExternalProxyProtocol.http)
                Text(verbatim: "SOCKS5").tag(ExternalProxyProtocol.socks5)
            }
            .labelsHidden()
            .fixedSize()
        }
        MCSettingRow("settings.network.proxyHost") {
            TextField("", text: $settings.settings.externalProxyHost)
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 200)
        }
        MCSettingRow("settings.network.proxyPort") {
            TextField("", value: $settings.settings.externalProxyPort, formatter: Self.portFormatter)
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .frame(width: 80)
                .monospacedDigit()
        }
    }

    @ViewBuilder
    private var mitmRows: some View {
        MCSettingRow("settings.network.mitmPort", detailKey: "settings.network.mitmPortAutoHint") {
            TextField("", value: $settings.settings.mitmPort, formatter: Self.portFormatter)
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .frame(width: 80)
                .monospacedDigit()
        }
        MCSettingRow("settings.network.mitmStatus") {
            if let port = mitm.activePorts[bundleID] {
                MCStatusPill(
                    verbatim: "127.0.0.1:\(port)",
                    tone: .positive,
                    systemImage: "dot.radiowaves.left.and.right"
                )
            } else {
                MCStatusPill("settings.network.mitmIdle", tone: .neutral)
            }
        }
        MCToggleRow(
            titleKey: "settings.network.captureBodies",
            isOn: Binding(
                get: { settings.settings.mitmCaptureBodies },
                set: { newValue in
                    settings.update { $0.mitmCaptureBodies = newValue }
                    syncLiveMITM()
                }
            )
        )
        MCToggleRow(
            titleKey: "settings.network.mitmAllowLoopbackMapRemote",
            isOn: Binding(
                get: { settings.settings.mitmAllowLoopbackMapRemote },
                set: { newValue in
                    settings.update { $0.mitmAllowLoopbackMapRemote = newValue }
                    syncLiveMITM()
                }
            ),
            detailKey: "settings.network.mitmAllowLoopbackMapRemote.help"
        )
    }

    private var hostsEditor: some View {
        VStack(alignment: .leading, spacing: MCSpacing.xSmall) {
            HStack(spacing: MCSpacing.small) {
                TextField("", text: $newHost, prompt: Text("settings.network.mitmHostPlaceholder"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(addHost)
                Button("settings.network.addHost", action: addHost)
                    .disabled(newHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .controlSize(.small)
            if settings.settings.mitmHostPatterns.isEmpty {
                MCNoteRow("config.network.mitmHostsEmpty")
            } else {
                ForEach(settings.settings.mitmHostPatterns, id: \.self) { pattern in
                    HStack {
                        Text(verbatim: pattern).font(MCTypography.captionMono)
                        Spacer()
                        Button(role: .destructive) {
                            settings.update { $0.mitmHostPatterns.removeAll { $0 == pattern } }
                            syncLiveMITM()
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(Text(verbatim: pattern))
                    }
                }
            }
        }
        .padding(.vertical, MCSpacing.small)
    }

    private func addHost() {
        let trimmed = newHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        settings.update { data in
            if !data.mitmHostPatterns.contains(trimmed) { data.mitmHostPatterns.append(trimmed) }
        }
        newHost = ""
        syncLiveMITM()
    }

    private func syncLiveMITM() {
        _ = settings.flush()
        let snapshot = settings.settings
        Task { @MainActor in
            await mitm.updateLiveConfiguration(for: bundleID, settings: snapshot)
        }
    }
}

struct StudioCertificateShelf: View {
    @Environment(MITMProxyCoordinator.self) private var mitm
    @Environment(\.locale) private var locale

    var app: PlayApp
    @Bindable var settings: AppSettings

    @State private var certificates: [AppCertificateRecord] = []

    private var bundleID: String { app.info.bundleIdentifier }

    var body: some View {
        let isMITM = settings.settings.networkProxyMode == NetworkProxyMode.builtInMITM.rawValue
        let hasBuiltIn = certificates.contains { $0.source == .generatedBuiltIn }
        MCSettingCard(
            titleKey: "settings.network.section.certificates",
            subtitleKey: "settings.network.certIsolationNote",
            systemImage: "checkmark.seal"
        ) {
            MCToggleRow(
                titleKey: "settings.network.enableCustomCerts",
                isOn: Binding(
                    get: { settings.settings.enableCustomCertificates },
                    set: { newValue in
                        settings.update { $0.enableCustomCertificates = newValue }
                        mitm.syncCertificates(for: bundleID, settings: settings.settings)
                    }
                ),
                requiresRestart: true,
                isLocked: isMITM
            )
            HStack(spacing: MCSpacing.small) {
                Button("settings.network.importCert", action: importCertificates)
                Button(hasBuiltIn ? "settings.network.regenerateCA" : "settings.network.generateCA") {
                    perform {
                        if hasBuiltIn {
                            _ = try mitm.certificateStore.regenerateBuiltInRootCA(for: bundleID)
                        } else {
                            _ = try mitm.certificateStore.ensureBuiltInRootCA(for: bundleID)
                        }
                    }
                }
            }
            .buttonStyle(.mcSecondary)
            .padding(.vertical, MCSpacing.small)
            if certificates.isEmpty {
                MCNoteRow("settings.network.noCerts")
            } else {
                ForEach(certificates) { certificate in
                    row(certificate)
                }
            }
        }
        .onAppear(perform: reload)
        .onChange(of: bundleID) { reload() }
        .onChange(of: mitm.certificateRevisions[bundleID] ?? 0) { reload() }
    }

    private func row(_ certificate: AppCertificateRecord) -> some View {
        HStack(spacing: MCSpacing.small) {
            Toggle("", isOn: Binding(
                get: { certificate.enabled },
                set: { enabled in
                    perform { try mitm.certificateStore.setCertificateEnabled(
                        id: certificate.id,
                        enabled: enabled,
                        for: bundleID
                    ) }
                }
            ))
            .toggleStyle(.checkbox)
            .labelsHidden()
            .accessibilityLabel(Text(verbatim: certificate.label))
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: MCSpacing.xSmall) {
                    Text(verbatim: certificate.label)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                    MCStatusPill(
                        certificate.source == .generatedBuiltIn
                            ? "settings.network.certBadge.builtIn"
                            : "settings.network.certBadge.imported",
                        tone: certificate.source == .generatedBuiltIn ? .info : .accent,
                        compact: true
                    )
                    if certificate.isExpired {
                        MCStatusPill("settings.network.certBadge.expired", tone: .critical, compact: true)
                    }
                }
                Text(verbatim: certificate.shortFingerprint + (certificate.notAfter.map {
                    " · " + $0.formatted(date: .abbreviated, time: .omitted)
                } ?? ""))
                .font(MCTypography.captionMono)
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: MCSpacing.xxSmall)
            Button { export(certificate) } label: { Image(systemName: "square.and.arrow.up") }
                .buttonStyle(.borderless)
                .help("settings.network.exportCert")
                .accessibilityLabel(Text("settings.network.exportCert"))
            Button(role: .destructive) {
                perform { try mitm.certificateStore.deleteCertificate(id: certificate.id, for: bundleID) }
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(Text(verbatim: certificate.label))
        }
        .padding(.vertical, MCSpacing.xSmall)
    }

    private func reload() {
        let store = mitm.certificateStore
        let targetBundle = bundleID
        Task {
            let list = await Task.detached(priority: .userInitiated) {
                store.listCertificates(for: targetBundle)
            }.value
            guard targetBundle == bundleID else { return }
            certificates = list
        }
    }

    private func perform(_ operation: @escaping @Sendable () throws -> Void) {
        let targetBundle = bundleID
        let snapshot = settings.settings
        Task {
            do {
                try await Task.detached(priority: .userInitiated) {
                    try operation()
                }.value
                mitm.syncCertificates(for: targetBundle, settings: snapshot)
                reload()
            } catch {
                PlayCoverDiagnostics.reportError(error)
            }
        }
    }

    private func importCertificates() {
        let types: [UTType] = [.x509Certificate, .data]
            + ["pem", "cer", "crt", "der"].compactMap { UTType(filenameExtension: $0) }
        let store = mitm.certificateStore
        let targetBundle = bundleID
        MCFilePanels.open(MCFilePanels.OpenConfig(allowedContentTypes: types, allowsMultipleSelection: true)) { urls in
            Task { @MainActor in
                do {
                    try await Task.detached(priority: .userInitiated) {
                        for url in urls {
                            _ = try store.importCertificates(from: url, for: targetBundle)
                        }
                    }.value
                    if !settings.settings.enableCustomCertificates {
                        settings.update { $0.enableCustomCertificates = true }
                    }
                    mitm.syncCertificates(for: targetBundle, settings: settings.settings)
                    reload()
                } catch {
                    PlayCoverDiagnostics.reportError(error)
                }
            }
        }
    }

    private func export(_ certificate: AppCertificateRecord) {
        let store = mitm.certificateStore
        let targetBundle = bundleID
        let certID = certificate.id
        Task {
            do {
                let pem = try await Task.detached(priority: .userInitiated) {
                    let der = try store.certificateDER(id: certID, for: targetBundle)
                    return X509CertificateInspector.exportPEM(der: der)
                }.value
                let config = MCFilePanels.SaveConfig(
                    nameFieldStringValue: "\(targetBundle)-\(certID.prefix(8)).pem",
                    allowedContentTypes: [UTType(filenameExtension: "pem") ?? .plainText, .plainText]
                )
                MCFilePanels.save(config) { url in
                    Task.detached(priority: .userInitiated) {
                        do {
                            try pem.write(to: url, atomically: true, encoding: .utf8)
                        } catch {
                            await MainActor.run {
                                PlayCoverDiagnostics.reportError(error)
                            }
                        }
                    }
                }
            } catch {
                PlayCoverDiagnostics.reportError(error)
            }
        }
    }
}
