//
//  StudioSourceManagerPopover.swift
//  PlayCover
//
//  Native 1.1 IPA source manager popover: add/validate feeds and toggle or remove
//  configured sources without presenting Classic Settings sheets.
//

import SwiftUI

struct StudioSourceManagerPopover: View {
    @Environment(StoreVM.self) private var storeVM
    @Environment(URLObservable.self) private var urlObservable

    @Binding var isPresented: Bool

    @State private var rawURL = ""
    @State private var validatedURL: URL?
    @State private var validation = SourceValidation.empty
    @State private var checkTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: MCSpacing.medium) {
            header
            addSection
            if !storeVM.sourcesList.isEmpty {
                Divider().opacity(0.5)
                sourcesList
            }
        }
        .padding(MCSpacing.large)
        .frame(width: 440)
        .onChange(of: rawURL) { _, value in
            checkTask?.cancel()
            validate(value)
        }
        .onAppear {
            if urlObservable.type == .source {
                rawURL = urlObservable.url ?? ""
            }
        }
        .onDisappear {
            checkTask?.cancel()
            if urlObservable.type == .source {
                urlObservable.url = nil
                urlObservable.type = nil
                urlObservable.action = nil
            }
        }
        .accessibilityIdentifier("store.sourceManager")
    }

    private var header: some View {
        HStack(spacing: MCSpacing.small) {
            VStack(alignment: .leading, spacing: 2) {
                Text("studio.store.sources.manage")
                    .font(MCTypography.sectionTitle)
                Text("studio.store.sources.subtitle")
                    .font(MCTypography.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Button {
                isPresented = false
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .help("button.Close")
            .accessibilityLabel(Text("button.Close"))
        }
    }

    private var addSection: some View {
        VStack(alignment: .leading, spacing: MCSpacing.small) {
            HStack(spacing: MCSpacing.small) {
                TextField("preferences.textfield.url", text: $rawURL)
                    .textFieldStyle(.roundedBorder)
                    .font(MCTypography.captionMono)
                Button("studio.store.sources.add") {
                    guard validation == .valid, let sourceURL = validatedURL?.absoluteString else { return }
                    storeVM.addSource(SourceData(source: sourceURL, isEnabled: true))
                    rawURL = ""
                    validatedURL = nil
                    validation = .empty
                }
                .buttonStyle(.mcProminent(tint: .accentColor, height: 26))
                .disabled(validation != .valid)
            }
            validationBadge
        }
    }

    @ViewBuilder
    private var validationBadge: some View {
        switch validation {
        case .empty:
            EmptyView()
        case .checking:
            HStack(spacing: MCSpacing.xSmall) {
                ProgressView().controlSize(.mini)
                Text("preferences.popover.checking")
                    .font(MCTypography.caption)
                    .foregroundStyle(.secondary)
            }
        default:
            if let key = validation.titleKey {
                MCStatusPill(key, tone: validation.tone, systemImage: validation.systemImage, compact: true)
            }
        }
    }

    private var sourcesList: some View {
        ScrollView {
            VStack(spacing: MCSpacing.xSmall) {
                ForEach(storeVM.sourcesList) { item in
                    sourceRow(item)
                }
            }
        }
        .frame(maxHeight: 220)
    }

    private func sourceRow(_ item: SourceData) -> some View {
        HStack(spacing: MCSpacing.small) {
            Toggle(
                isOn: Binding(
                    get: { item.isEnabled },
                    set: { storeVM.enableSourceToggle(source: item, value: $0) }
                )
            ) {
                EmptyView()
            }
            .toggleStyle(.switch)
            .controlSize(.mini)
            .labelsHidden()
            .accessibilityLabel(Text(item.source))
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: item.source)
                    .font(MCTypography.captionMono)
                    .lineLimit(1)
                    .truncationMode(.middle)
                statusBadge(item.status)
            }
            Spacer(minLength: 0)
            Button(role: .destructive) {
                var selection: Set<UUID> = [item.id]
                storeVM.deleteSource(&selection)
            } label: {
                Image(systemName: "trash")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help("studio.store.sources.remove")
            .accessibilityLabel(Text("studio.store.sources.remove"))
        }
        .padding(.horizontal, MCSpacing.small)
        .padding(.vertical, MCSpacing.xSmall)
        .mcSurface(.flat, cornerRadius: MCRadius.control)
    }

    @ViewBuilder
    private func statusBadge(_ status: SourceValidation) -> some View {
        if let key = status.titleKey {
            MCStatusPill(
                status == .checking ? "studio.readiness.checking" : key,
                tone: status.tone,
                compact: true
            )
        }
    }

    private func validate(_ source: String) {
        checkTask = SourceFeedValidator.validate(
            rawSource: source,
            storeVM: storeVM,
            skipNetworkInTests: true
        ) { url, state in
            validatedURL = url
            validation = state
        }
    }
}
