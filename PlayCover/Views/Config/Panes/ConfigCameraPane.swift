//
//  ConfigCameraPane.swift
//  PlayCover
//
//  Classic standalone configuration pane for Virtual Camera Feed.
//

import AppKit
import PlayCoverCore
import SwiftUI
import UniformTypeIdentifiers

struct ConfigCameraPane: View {
    let app: PlayApp
    @Bindable var settings: AppSettings

    @State private var previewImage: NSImage?
    @State private var qrDraft = ""
    @State private var mediaError: String?

    private var bundleID: String { app.info.bundleIdentifier }

    private var sourceTypeBinding: Binding<VirtualCameraSourceType> {
        Binding(
            get: { VirtualCameraSourceType(rawSetting: settings.settings.virtualCameraSourceType) },
            set: { newVal in
                settings.update { $0.virtualCameraSourceType = newVal.rawValue }
                _ = settings.flush()
            }
        )
    }

    private var positionScopeBinding: Binding<VirtualCameraPositionScope> {
        Binding(
            get: { VirtualCameraPositionScope(rawSetting: settings.settings.virtualCameraPosition) },
            set: { newVal in
                settings.update { $0.virtualCameraPosition = newVal.rawValue }
                _ = settings.flush()
            }
        )
    }

    var body: some View {
        Form {
            Section("sim.camera.title") {
                Toggle(
                    "sim.camera.enable",
                    isOn: Binding(
                        get: { settings.settings.virtualCameraEnabled },
                        set: { newVal in
                            settings.update { $0.virtualCameraEnabled = newVal }
                            _ = settings.flush()
                        }
                    )
                )
                Text("sim.camera.subtitle")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Picker("sim.camera.sourceType", selection: sourceTypeBinding) {
                    Text("sim.camera.source.image").tag(VirtualCameraSourceType.image)
                    Text("sim.camera.source.qrText").tag(VirtualCameraSourceType.qrText)
                    Text("sim.camera.source.video").tag(VirtualCameraSourceType.video)
                }

                previewView

                if let mediaError {
                    Text(verbatim: mediaError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                sourceActions
            }

            Section("sim.camera.stream.title") {
                Picker("sim.camera.position", selection: positionScopeBinding) {
                    Text("sim.camera.pos.both").tag(VirtualCameraPositionScope.both)
                    Text("sim.camera.pos.back").tag(VirtualCameraPositionScope.back)
                    Text("sim.camera.pos.front").tag(VirtualCameraPositionScope.front)
                }
                Picker(
                    "sim.camera.fps",
                    selection: Binding(
                        get: { settings.settings.virtualCameraFPS },
                        set: { fps in
                            settings.update { $0.virtualCameraFPS = fps }
                            _ = settings.flush()
                        }
                    )
                ) {
                    ForEach([5, 10, 15, 24, 30], id: \.self) { fps in
                        Text(verbatim: "\(fps) fps").tag(fps)
                    }
                }
                Picker(
                    "sim.camera.rotation",
                    selection: Binding(
                        get: { settings.settings.virtualCameraRotation },
                        set: { deg in
                            settings.update {
                                $0.virtualCameraRotation = deg
                                $0.virtualCameraMediaRevision += 1
                            }
                            _ = settings.flush()
                        }
                    )
                ) {
                    ForEach([0, 90, 180, 270], id: \.self) { deg in
                        Text(verbatim: "\(deg)°").tag(deg)
                    }
                }
                Toggle(
                    "sim.camera.mirror",
                    isOn: Binding(
                        get: { settings.settings.virtualCameraMirror },
                        set: { mirrored in
                            settings.update {
                                $0.virtualCameraMirror = mirrored
                                $0.virtualCameraMediaRevision += 1
                            }
                            _ = settings.flush()
                        }
                    )
                )
            }
        }
        .formStyle(.grouped)
        .scrollEdgeEffectStyle(.soft, for: .top)
        .onAppear {
            previewImage = VirtualCameraMediaStore.loadPreviewImage(for: bundleID)
            qrDraft = settings.settings.virtualCameraQRText
        }
        .onChange(of: settings.settings.virtualCameraQRText) { _, newText in
            if qrDraft != newText {
                qrDraft = newText
            }
        }
        .onChange(of: settings.settings.virtualCameraMediaRevision) { _, _ in
            previewImage = VirtualCameraMediaStore.loadPreviewImage(for: bundleID)
        }
    }

    private var previewView: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack {
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.primary.opacity(0.05))
                if let previewImage {
                    Image(nsImage: previewImage)
                        .resizable()
                        .scaledToFit()
                        .frame(maxHeight: 160)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                } else {
                    Text("sim.camera.dropHint")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 166)
            .onDrop(of: [.image, .movie, .mpeg4Movie, .fileURL], isTargeted: nil) { providers in
                VirtualCameraUIHelper.handleDrop(providers, bundleID: bundleID, settings: settings) { err in
                    refreshAfterImport(error: err)
                }
            }

            if !settings.settings.virtualCameraDetectedQRPayload.isEmpty {
                LabeledContent("sim.camera.qrDetected") {
                    Text(verbatim: settings.settings.virtualCameraDetectedQRPayload)
                        .font(.caption.monospaced())
                        .lineLimit(1)
                        .textSelection(.enabled)
                }
            }
        }
    }

    @ViewBuilder
    private var sourceActions: some View {
        let mode = VirtualCameraSourceType(rawSetting: settings.settings.virtualCameraSourceType)
        switch mode {
        case .image:
            HStack(spacing: 8) {
                Button("sim.camera.chooseImage") {
                    VirtualCameraUIHelper.chooseImage(bundleID: bundleID, settings: settings) { err in
                        refreshAfterImport(error: err)
                    }
                }
                Button("sim.camera.pasteImage") {
                    let err = VirtualCameraUIHelper.pasteFromClipboard(
                        bundleID: bundleID, settings: settings, qrDraft: &qrDraft
                    )
                    refreshAfterImport(error: err)
                }
                Spacer(minLength: 0)
                if previewImage != nil {
                    Button("sim.camera.clearMedia", role: .destructive) {
                        clearMedia()
                    }
                }
            }
        case .qrText:
            HStack(spacing: 8) {
                TextField("sim.camera.qrPlaceholder", text: $qrDraft)
                    .onSubmit { applyQR() }
                Button("sim.camera.generateQR") { applyQR() }
                    .disabled(qrDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        case .video:
            HStack(spacing: 8) {
                Button("sim.camera.chooseVideo") {
                    VirtualCameraUIHelper.chooseVideo(bundleID: bundleID, settings: settings) { err in
                        refreshAfterImport(error: err)
                    }
                }
                Spacer(minLength: 0)
                if previewImage != nil {
                    Button("sim.camera.clearMedia", role: .destructive) {
                        clearMedia()
                    }
                }
            }
        }
    }

    private func refreshAfterImport(error: String?) {
        mediaError = error
        if error == nil {
            previewImage = VirtualCameraMediaStore.loadPreviewImage(for: bundleID)
        }
    }

    private func applyQR() {
        let err = VirtualCameraUIHelper.generateQR(text: qrDraft, bundleID: bundleID, settings: settings)
        refreshAfterImport(error: err)
    }

    private func clearMedia() {
        VirtualCameraUIHelper.clearMedia(bundleID: bundleID, settings: settings)
        previewImage = nil
        mediaError = nil
    }
}
