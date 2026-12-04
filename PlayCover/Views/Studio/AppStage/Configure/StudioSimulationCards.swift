//
//  StudioSimulationCards.swift
//  PlayCover
//
//  Separated Virtual Location (GPS/GCJ-02/Map/Favorites/Precision) and
//  Virtual Camera Feed (Image/QR/Video Loop/Stream Parameters) cards for Configure.
//

import AppKit
import MapKit
import PlayCoverCore
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Virtual Location Cards

struct StudioVirtualLocationCards: View {
    @Environment(\.locale) private var locale
    @Bindable var settings: AppSettings

    @State private var cameraPosition: MapCameraPosition = .automatic
    @State private var coordSystem: VirtualLocationCoordSystem = .wgs84
    @State private var latInput = ""
    @State private var lonInput = ""
    @State private var searchQuery = ""
    @State private var searchResults: [MKMapItem] = []
    @State private var isSearching = false
    @State private var favoriteName = ""
    @State private var showSaveFavorite = false
    @State private var suppressNextMapRecenter = false

    private var currentWGS84: CLLocationCoordinate2D {
        VirtualLocationUIHelper.currentWGS84(settings)
    }

    var body: some View {
        MCMasonryLayout(minColumnWidth: 340) {
            mapPickerCard
            presetsAndPrecisionCard
        }
        .onAppear {
            coordSystem = VirtualLocationCoordSystem(rawSetting: settings.settings.virtualLocationCoordSystem)
            syncCoordinateFields()
            centerMapOnCurrent(animated: false)
        }
        .onChange(of: settings.settings.virtualLocationCoordSystem) { _, newValue in
            let next = VirtualLocationCoordSystem(rawSetting: newValue)
            if coordSystem != next {
                coordSystem = next
            }
            syncCoordinateFields()
        }
        .onChange(of: settings.settings.virtualLocationLatitude) { _, _ in
            syncCoordinateChange()
        }
        .onChange(of: settings.settings.virtualLocationLongitude) { _, _ in
            syncCoordinateChange()
        }
    }

    private var mapPickerCard: some View {
        MCSettingCard(
            titleKey: "sim.location.title",
            subtitleKey: "sim.location.subtitle",
            systemImage: "location.fill.viewfinder",
            tone: .info
        ) {
            HStack {
                MCStatusPill("sim.liveApplyBadge", tone: .positive, systemImage: "bolt.fill", compact: true)
                Spacer(minLength: 0)
            }
            .padding(.bottom, MCSpacing.xSmall)

            MCToggleRow(
                titleKey: "sim.location.enable",
                isOn: Binding(
                    get: { settings.settings.virtualLocationEnabled },
                    set: { newValue in
                        settings.update { $0.virtualLocationEnabled = newValue }
                        _ = settings.flush()
                    }
                )
            )
            MCRowDivider()

            mapSearchRow
            mapCanvas
                .padding(.vertical, MCSpacing.small)

            MCRowDivider()
            MCSettingRow("sim.location.coordSystem") {
                Picker("sim.location.coordSystem", selection: $coordSystem) {
                    Text(verbatim: "WGS-84").tag(VirtualLocationCoordSystem.wgs84)
                    Text(verbatim: "GCJ-02").tag(VirtualLocationCoordSystem.gcj02)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
                .onChange(of: coordSystem) { _, newValue in
                    if settings.settings.virtualLocationCoordSystem != newValue.rawValue {
                        settings.update { $0.virtualLocationCoordSystem = newValue.rawValue }
                        _ = settings.flush()
                    }
                    syncCoordinateFields()
                }
            }
            coordinateEntryGrid
        }
    }

    private var presetsAndPrecisionCard: some View {
        MCSettingCard(
            titleKey: "sim.location.precision.title",
            subtitleKey: "sim.location.precision.subtitle",
            systemImage: "scope",
            tone: .neutral
        ) {
            presetsAndFavoritesStrip
            MCRowDivider()
            MCSettingRow("sim.location.altitude") {
                HStack(spacing: 6) {
                    Slider(
                        value: Binding(
                            get: { settings.settings.virtualLocationAltitude },
                            set: { val in settings.update { $0.virtualLocationAltitude = val } }
                        ),
                        in: -50...1500,
                        step: 1
                    )
                    .frame(width: 120)
                    .onChange(of: settings.settings.virtualLocationAltitude) { _, _ in
                        _ = settings.flush()
                    }
                    Text(verbatim: String(format: "%.0f m", settings.settings.virtualLocationAltitude))
                        .font(MCTypography.captionMono)
                        .frame(width: 54, alignment: .trailing)
                }
            }
            MCRowDivider()
            MCSettingRow("sim.location.jitter") {
                HStack(spacing: 6) {
                    Slider(
                        value: Binding(
                            get: { settings.settings.virtualLocationJitterMeters },
                            set: { val in settings.update { $0.virtualLocationJitterMeters = val } }
                        ),
                        in: 0...15,
                        step: 0.5
                    )
                    .frame(width: 120)
                    .onChange(of: settings.settings.virtualLocationJitterMeters) { _, _ in
                        _ = settings.flush()
                    }
                    Text(verbatim: String(format: "±%.1f m", settings.settings.virtualLocationJitterMeters))
                        .font(MCTypography.captionMono)
                        .frame(width: 54, alignment: .trailing)
                }
            }
        }
    }

    private var mapSearchRow: some View {
        VStack(alignment: .leading, spacing: MCSpacing.xSmall) {
            HStack(spacing: MCSpacing.small) {
                TextField("sim.location.searchPlaceholder", text: $searchQuery)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { performMapSearch() }
                Button("sim.location.searchButton") {
                    performMapSearch()
                }
                .buttonStyle(.mcSecondary)
                .disabled(searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSearching)
            }
            if !searchResults.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: MCSpacing.xSmall) {
                        ForEach(Array(searchResults.prefix(5).enumerated()), id: \.offset) { _, item in
                            Button {
                                applyMapItem(item)
                            } label: {
                                Text(
                                    verbatim: item.name
                                        ?? item.placemark.title
                                        ?? MCLocalizer.localized("sim.location.searchResultFallback", locale: locale)
                                )
                                    .font(.caption)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(Capsule().fill(Color.accentColor.opacity(0.14)))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
        .padding(.vertical, MCSpacing.xSmall)
    }

    @ViewBuilder
    private var mapCanvas: some View {
        if ProcessInfo.isRunningUnitTests {
            RoundedRectangle(cornerRadius: MCRadius.control, style: .continuous)
                .fill(Color.primary.opacity(0.05))
                .frame(height: 170)
                .overlay {
                    VStack(spacing: 4) {
                        Image(systemName: "map").foregroundStyle(.secondary)
                        Text(verbatim: String(
                            format: "%.5f, %.5f",
                            settings.settings.virtualLocationLatitude,
                            settings.settings.virtualLocationLongitude
                        ))
                        .font(MCTypography.captionMono)
                        .foregroundStyle(.secondary)
                    }
                }
        } else {
            MapReader { proxy in
                Map(position: $cameraPosition) {
                    Marker("sim.location.pinned", coordinate: currentWGS84)
                        .tint(Color.accentColor)
                }
                .mapStyle(.standard)
                .frame(height: 200)
                .clipShape(RoundedRectangle(cornerRadius: MCRadius.control, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: MCRadius.control, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
                )
                .onTapGesture { screenPoint in
                    if let coord = proxy.convert(screenPoint, from: .local) {
                        applyWGS84(latitude: coord.latitude, longitude: coord.longitude, recenter: false)
                    }
                }
            }
        }
    }

    private var coordinateEntryGrid: some View {
        VStack(alignment: .leading, spacing: MCSpacing.xSmall) {
            HStack(spacing: MCSpacing.small) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("sim.location.latitude")
                        .font(MCTypography.caption)
                        .foregroundStyle(.secondary)
                    TextField("37.334606", text: $latInput)
                        .textFieldStyle(.roundedBorder)
                        .font(MCTypography.captionMono)
                        .onSubmit { applyManualCoordinates() }
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("sim.location.longitude")
                        .font(MCTypography.caption)
                        .foregroundStyle(.secondary)
                    TextField("-122.009102", text: $lonInput)
                        .textFieldStyle(.roundedBorder)
                        .font(MCTypography.captionMono)
                        .onSubmit { applyManualCoordinates() }
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: " ").font(MCTypography.caption)
                    Button("sim.location.applyCoords") {
                        applyManualCoordinates()
                    }
                    .buttonStyle(.mcSecondary)
                }
            }
            Text(verbatim: VirtualLocationUIHelper.secondaryReadout(settings, coordSystem: coordSystem))
                .font(MCTypography.captionMono)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, MCSpacing.xSmall)
    }

    private var presetsAndFavoritesStrip: some View {
        VStack(alignment: .leading, spacing: MCSpacing.xSmall) {
            HStack {
                Text("sim.location.presets")
                    .font(MCTypography.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button {
                    favoriteName = ""
                    showSaveFavorite = true
                } label: {
                    Label("sim.location.saveFavorite", systemImage: "star.circle")
                        .font(.caption)
                }
                .buttonStyle(.link)
            }
            FlowPresetChips(
                builtIn: VirtualLocationPreset.builtInPresets,
                favorites: settings.settings.virtualLocationFavorites,
                onSelectBuiltIn: { preset in
                    applyWGS84(
                        latitude: preset.latitude,
                        longitude: preset.longitude,
                        altitude: preset.altitude,
                        recenter: true
                    )
                },
                onSelectFavorite: { fav in
                    applyWGS84(
                        latitude: fav.latitude,
                        longitude: fav.longitude,
                        altitude: fav.altitude,
                        recenter: true
                    )
                },
                onRemoveFavorite: { id in
                    VirtualLocationUIHelper.removeFavorite(settings, id: id)
                }
            )
        }
        .padding(.vertical, MCSpacing.xSmall)
        .alert("sim.location.saveFavoriteTitle", isPresented: $showSaveFavorite) {
            TextField("sim.location.favoriteNamePlaceholder", text: $favoriteName)
            Button("button.Cancel", role: .cancel) {}
            Button("button.OK") {
                VirtualLocationUIHelper.saveFavorite(settings, name: favoriteName, coordSystem: coordSystem)
            }
        }
    }

    private func syncCoordinateFields() {
        let fields = VirtualLocationUIHelper.formattedFields(settings, coordSystem: coordSystem)
        latInput = fields.lat
        lonInput = fields.lon
    }

    private func centerMapOnCurrent(animated: Bool) {
        let region = MKCoordinateRegion(
            center: currentWGS84,
            span: MKCoordinateSpan(latitudeDelta: 0.03, longitudeDelta: 0.03)
        )
        if animated {
            withAnimation(.easeInOut(duration: 0.25)) {
                cameraPosition = .region(region)
            }
        } else {
            cameraPosition = .region(region)
        }
    }

    private func syncCoordinateChange() {
        syncCoordinateFields()
        if suppressNextMapRecenter {
            suppressNextMapRecenter = false
        } else {
            centerMapOnCurrent(animated: false)
        }
    }

    private func applyWGS84(
        latitude: Double,
        longitude: Double,
        altitude: Double? = nil,
        recenter: Bool
    ) {
        suppressNextMapRecenter = !recenter
        VirtualLocationUIHelper.applyWGS84(settings, latitude: latitude, longitude: longitude, altitude: altitude)
        syncCoordinateFields()
        if recenter {
            centerMapOnCurrent(animated: true)
        }
    }

    private func applyManualCoordinates() {
        if VirtualLocationUIHelper.applyManualInputs(
            settings, latInput: latInput, lonInput: lonInput, coordSystem: coordSystem
        ) {
            syncCoordinateFields()
            centerMapOnCurrent(animated: true)
        }
    }

    private func performMapSearch() {
        guard !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        isSearching = true
        VirtualLocationUIHelper.searchPlaces(query: searchQuery) { items in
            isSearching = false
            searchResults = items
            if let first = items.first {
                applyMapItem(first)
            }
        }
    }

    private func applyMapItem(_ item: MKMapItem) {
        let coord = item.placemark.coordinate
        applyWGS84(latitude: coord.latitude, longitude: coord.longitude, recenter: true)
    }
}

private struct FlowPresetChips: View {
    let builtIn: [VirtualLocationPreset]
    let favorites: [VirtualLocationPreset]
    let onSelectBuiltIn: (VirtualLocationPreset) -> Void
    let onSelectFavorite: (VirtualLocationPreset) -> Void
    let onRemoveFavorite: (UUID) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: MCSpacing.xSmall) {
                ForEach(builtIn) { preset in
                    Button {
                        onSelectBuiltIn(preset)
                    } label: {
                        Text(verbatim: preset.name)
                            .font(.caption)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(Color.primary.opacity(0.07)))
                    }
                    .buttonStyle(.plain)
                }
                ForEach(favorites) { fav in
                    HStack(spacing: 4) {
                        Button {
                            onSelectFavorite(fav)
                        } label: {
                            Label(fav.name, systemImage: "star.fill").font(.caption)
                        }
                        .buttonStyle(.plain)
                        Button {
                            onRemoveFavorite(fav.id)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(Color.accentColor.opacity(0.14)))
                }
            }
        }
    }
}

// MARK: - Virtual Camera Feed Cards

struct StudioVirtualCameraCards: View {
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
        MCMasonryLayout(minColumnWidth: 340) {
            mediaSourceCard
            streamParametersCard
        }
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

    private var mediaSourceCard: some View {
        MCSettingCard(
            titleKey: "sim.camera.title",
            subtitleKey: "sim.camera.subtitle",
            systemImage: "camera.viewfinder",
            tone: .accent
        ) {
            HStack {
                MCStatusPill("sim.liveApplyBadge", tone: .positive, systemImage: "bolt.fill", compact: true)
                Spacer(minLength: 0)
            }
            .padding(.bottom, MCSpacing.xSmall)

            MCToggleRow(
                titleKey: "sim.camera.enable",
                isOn: Binding(
                    get: { settings.settings.virtualCameraEnabled },
                    set: { newValue in
                        settings.update { $0.virtualCameraEnabled = newValue }
                        _ = settings.flush()
                    }
                )
            )
            MCRowDivider()

            MCSettingRow("sim.camera.sourceType") {
                Picker("sim.camera.sourceType", selection: sourceTypeBinding) {
                    Text("sim.camera.source.image").tag(VirtualCameraSourceType.image)
                    Text("sim.camera.source.qrText").tag(VirtualCameraSourceType.qrText)
                    Text("sim.camera.source.video").tag(VirtualCameraSourceType.video)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
            }

            cameraPreviewBox
                .padding(.vertical, MCSpacing.small)

            if let mediaError {
                MCNoteRow(verbatim: mediaError, tone: .critical)
            }
            cameraSourceActions
        }
    }

    private var streamParametersCard: some View {
        MCSettingCard(
            titleKey: "sim.camera.stream.title",
            subtitleKey: "sim.camera.stream.subtitle",
            systemImage: "slider.horizontal.below.rectangle",
            tone: .neutral
        ) {
            MCSettingRow("sim.camera.position") {
                Picker("sim.camera.position", selection: positionScopeBinding) {
                    Text("sim.camera.pos.both").tag(VirtualCameraPositionScope.both)
                    Text("sim.camera.pos.back").tag(VirtualCameraPositionScope.back)
                    Text("sim.camera.pos.front").tag(VirtualCameraPositionScope.front)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
            }
            MCRowDivider()
            MCSettingRow("sim.camera.fps") {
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
                .labelsHidden()
                .fixedSize()
            }
            MCRowDivider()
            MCSettingRow("sim.camera.rotation") {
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
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
            }
            MCRowDivider()
            MCToggleRow(
                titleKey: "sim.camera.mirror",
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

    private var cameraPreviewBox: some View {
        VStack(alignment: .leading, spacing: MCSpacing.xSmall) {
            ZStack {
                RoundedRectangle(cornerRadius: MCRadius.control, style: .continuous)
                    .fill(Color.primary.opacity(0.05))
                if let previewImage {
                    Image(nsImage: previewImage)
                        .resizable()
                        .scaledToFit()
                        .frame(maxHeight: 170)
                        .clipShape(RoundedRectangle(cornerRadius: MCRadius.control, style: .continuous))
                } else {
                    VStack(spacing: 6) {
                        Image(systemName: "photo.badge.plus")
                            .font(.title2)
                            .foregroundStyle(.secondary)
                        Text("sim.camera.dropHint")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 176)
            .overlay(
                RoundedRectangle(cornerRadius: MCRadius.control, style: .continuous)
                    .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [5, 3]))
                    .foregroundStyle(Color.primary.opacity(0.16))
            )
            .onDrop(of: [.image, .movie, .mpeg4Movie, .fileURL], isTargeted: nil) { providers in
                VirtualCameraUIHelper.handleDrop(providers, bundleID: bundleID, settings: settings) { err in
                    refreshAfterImport(error: err)
                }
            }

            if !settings.settings.virtualCameraDetectedQRPayload.isEmpty {
                HStack(spacing: MCSpacing.xSmall) {
                    MCStatusPill("sim.camera.qrDetected", tone: .positive, systemImage: "qrcode", compact: true)
                    Text(verbatim: settings.settings.virtualCameraDetectedQRPayload)
                        .font(MCTypography.captionMono)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
            }
        }
    }

    @ViewBuilder
    private var cameraSourceActions: some View {
        let mode = VirtualCameraSourceType(rawSetting: settings.settings.virtualCameraSourceType)
        VStack(alignment: .leading, spacing: MCSpacing.small) {
            switch mode {
            case .image:
                HStack(spacing: MCSpacing.small) {
                    Button {
                        VirtualCameraUIHelper.chooseImage(bundleID: bundleID, settings: settings) { err in
                            refreshAfterImport(error: err)
                        }
                    } label: {
                        Label("sim.camera.chooseImage", systemImage: "photo")
                    }
                    .buttonStyle(.mcSecondary)

                    Button {
                        let err = VirtualCameraUIHelper.pasteFromClipboard(
                            bundleID: bundleID, settings: settings, qrDraft: &qrDraft
                        )
                        refreshAfterImport(error: err)
                    } label: {
                        Label("sim.camera.pasteImage", systemImage: "doc.on.clipboard")
                    }
                    .buttonStyle(.mcSecondary)

                    Spacer(minLength: 0)
                    if previewImage != nil {
                        Button("sim.camera.clearMedia", role: .destructive) {
                            clearCameraMedia()
                        }
                        .buttonStyle(.mcSecondary)
                    }
                }
            case .qrText:
                HStack(spacing: MCSpacing.small) {
                    TextField("sim.camera.qrPlaceholder", text: $qrDraft)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { applyGeneratedQR() }
                    Button {
                        applyGeneratedQR()
                    } label: {
                        Label("sim.camera.generateQR", systemImage: "qrcode")
                    }
                    .buttonStyle(.mcProminent)
                    .disabled(qrDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            case .video:
                HStack(spacing: MCSpacing.small) {
                    Button {
                        VirtualCameraUIHelper.chooseVideo(bundleID: bundleID, settings: settings) { err in
                            refreshAfterImport(error: err)
                        }
                    } label: {
                        Label("sim.camera.chooseVideo", systemImage: "film")
                    }
                    .buttonStyle(.mcSecondary)

                    Spacer(minLength: 0)
                    if previewImage != nil {
                        Button("sim.camera.clearMedia", role: .destructive) {
                            clearCameraMedia()
                        }
                        .buttonStyle(.mcSecondary)
                    }
                }
            }
        }
        .padding(.vertical, MCSpacing.xSmall)
    }

    private func refreshAfterImport(error: String?) {
        mediaError = error
        if error == nil {
            previewImage = VirtualCameraMediaStore.loadPreviewImage(for: bundleID)
        }
    }

    private func applyGeneratedQR() {
        let err = VirtualCameraUIHelper.generateQR(text: qrDraft, bundleID: bundleID, settings: settings)
        refreshAfterImport(error: err)
    }

    private func clearCameraMedia() {
        VirtualCameraUIHelper.clearMedia(bundleID: bundleID, settings: settings)
        previewImage = nil
        mediaError = nil
    }
}
