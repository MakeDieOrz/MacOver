//
//  MCHostPreflightView.swift
//  PlayCover
//

import AppKit
import MacOverVPhone
import SwiftUI

struct MCHostPreflightView: View {
    @Binding var isPresented: Bool
    @Environment(\.locale) private var locale

    @State private var report: MCHostPreflightReport?
    @State private var isLoading = true
    @State private var commandCopiedAlert = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            headerSection
            engineCards
            hostDetailsSection
            recoveryGuideSection
            footerButtons
        }
        .padding(20)
        .frame(width: 620)
        .presentationSizing(.form)
        .onExitCommand {
            isPresented = false
        }
        .task {
            await refresh()
        }
        .alert("runtime.preflight.copied", isPresented: $commandCopiedAlert) {
            Button("button.OK", role: .cancel) {}
        } message: {
            Text("runtime.preflight.copiedInfo")
        }
    }

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("runtime.preflight.title")
                .font(.title2.bold())
            Text("runtime.preflight.subtitle")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private var engineCards: some View {
        HStack(alignment: .top, spacing: 12) {
            MCRuntimeEngineCard(
                titleKey: "runtime.engine.catalyst.title",
                badgeKey: "runtime.engine.catalyst.badge",
                descKey: "runtime.engine.catalyst.desc",
                icon: "lock.shield.fill",
                tint: .green,
                isActive: true
            )
            MCRuntimeEngineCard(
                titleKey: "runtime.engine.vphone.title",
                badgeKey: report?.isReady == true ? "runtime.engine.vphone.ready" : "runtime.engine.vphone.setup",
                descKey: "runtime.engine.vphone.desc",
                icon: "shippingbox.fill",
                tint: report?.isReady == true ? .blue : .orange,
                isActive: report?.isReady == true
            )
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var hostDetailsSection: some View {
        Group {
            if isLoading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("studio.readiness.checking")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.fill.quaternary))
            } else if let report {
                VStack(spacing: 8) {
                    detailRow(
                        "runtime.preflight.appleSilicon",
                        valueKey: report.isPhysicalAppleSilicon && !report.isNestedVM
                            ? "state.enabled"
                            : "state.disabled",
                        tint: report.isPhysicalAppleSilicon && !report.isNestedVM ? .green : .orange
                    )
                    Divider()
                    detailRow(
                        "runtime.preflight.researchGuests",
                        valueKey: report.researchGuestsAllowed ? "state.enabled" : "state.disabled",
                        tint: report.researchGuestsAllowed ? .green : .orange
                    )
                    Divider()
                    detailRow(
                        "runtime.preflight.amfiPolicy",
                        valueKey: amfiPolicyKey(report.amfiPolicy),
                        tint: amfiPolicyTint(report.amfiPolicy)
                    )
                    Divider()
                    HStack {
                        Text("runtime.preflight.vphoneBundle")
                            .fontWeight(.medium)
                        Spacer()
                        Text(
                            verbatim: report.bundle?.bundlePath
                                ?? MCLocalizer.localized("runtime.preflight.bundleMissing", locale: locale)
                        )
                            .font(.caption)
                            .foregroundStyle(report.bundle != nil ? Color.primary : Color.orange)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Divider()
                    HStack {
                        Text("runtime.preflight.vphoneRoot")
                            .fontWeight(.medium)
                        Spacer()
                        Text(report.vphoneRootPath)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.fill.quaternary))
            }
        }
    }

    private var recoveryGuideSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("runtime.preflight.recoveryTitle")
                .font(.headline)
            Text("runtime.preflight.recoveryNote")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: MCHostPreflightService.recommendedRecoveryCommands)
                .font(.system(.caption, design: .monospaced))
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.fill.tertiary))
                .textSelection(.enabled)

            HStack(spacing: 10) {
                Button("runtime.preflight.copyCommands") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(
                        MCHostPreflightService.recommendedRecoveryCommands,
                        forType: .string
                    )
                    commandCopiedAlert = true
                }
                Button("runtime.preflight.refresh") {
                    Task { await refresh() }
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.fill.quaternary))
    }

    private var footerButtons: some View {
        HStack {
            Spacer()
            Button("button.Done") {
                isPresented = false
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
        }
    }

    private func detailRow(_ titleKey: LocalizedStringKey, valueKey: String, tint: Color) -> some View {
        HStack {
            Text(titleKey)
                .fontWeight(.medium)
            Spacer()
            Text(LocalizedStringKey(valueKey))
                .fontWeight(.semibold)
                .foregroundStyle(tint)
        }
    }

    private func amfiPolicyKey(_ policy: MCHostAMFIPolicy) -> String {
        switch policy {
        case .escalatorReady: return "runtime.preflight.amfi.escalator"
        case .fullBypass: return "runtime.preflight.amfi.fullBypass"
        case .blocked: return "runtime.preflight.amfi.blocked"
        case .unknown: return "studio.readiness.checking"
        }
    }

    private func amfiPolicyTint(_ policy: MCHostAMFIPolicy) -> Color {
        switch policy {
        case .escalatorReady: return .green
        case .fullBypass: return .blue
        case .blocked: return .orange
        case .unknown: return .secondary
        }
    }

    private func refresh() async {
        isLoading = true
        let service = MCHostPreflightService()
        let result = await service.check(runCLIPreflight: false)
        report = result
        isLoading = false
    }
}

private struct MCRuntimeEngineCard: View {
    let titleKey: String
    let badgeKey: String
    let descKey: String
    let icon: String
    let tint: Color
    let isActive: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: icon)
                    .foregroundStyle(tint)
                Text(LocalizedStringKey(titleKey))
                    .font(.headline)
                Spacer()
                Text(LocalizedStringKey(badgeKey))
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(tint.opacity(0.16)))
                    .foregroundStyle(tint)
            }
            Text(LocalizedStringKey(descKey))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(.fill.quaternary)
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(isActive ? tint.opacity(0.45) : Color.clear, lineWidth: 1.5)
                )
        )
    }
}
