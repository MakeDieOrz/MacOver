//
//  ConfigLocationPane.swift
//  PlayCover
//
//  Classic standalone configuration pane for Virtual Location.
//

import MapKit
import PlayCoverCore
import SwiftUI

struct ConfigLocationPane: View {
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
        Form {
            Section("sim.location.title") {
                Toggle(
                    "sim.location.enable",
                    isOn: Binding(
                        get: { settings.settings.virtualLocationEnabled },
                        set: { newVal in
                            settings.update { $0.virtualLocationEnabled = newVal }
                            _ = settings.flush()
                        }
                    )
                )
                Text("sim.location.subtitle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Picker("sim.location.coordSystem", selection: $coordSystem) {
                    Text(verbatim: "WGS-84").tag(VirtualLocationCoordSystem.wgs84)
                    Text(verbatim: "GCJ-02").tag(VirtualLocationCoordSystem.gcj02)
                }
                .onChange(of: coordSystem) { _, newVal in
                    if settings.settings.virtualLocationCoordSystem != newVal.rawValue {
                        settings.update { $0.virtualLocationCoordSystem = newVal.rawValue }
                        _ = settings.flush()
                    }
                    syncFields()
                }
            }

            Section {
                HStack(spacing: 8) {
                    TextField("sim.location.searchPlaceholder", text: $searchQuery)
                        .onSubmit { performSearch() }
                    Button("sim.location.searchButton") { performSearch() }
                        .disabled(searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSearching)
                }
                if !searchResults.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(Array(searchResults.prefix(5).enumerated()), id: \.offset) { _, item in
                                Button(
                                    item.name
                                        ?? item.placemark.title
                                        ?? MCLocalizer.localized("sim.location.searchResultFallback", locale: locale)
                                ) {
                                    applyMapItem(item)
                                }
                                .controlSize(.small)
                            }
                        }
                    }
                }
                mapPreview
                LabeledContent("sim.location.latitude") {
                    TextField("37.334606", text: $latInput)
                        .frame(width: 150)
                        .multilineTextAlignment(.trailing)
                        .onSubmit { applyManual() }
                }
                LabeledContent("sim.location.longitude") {
                    TextField("-122.009102", text: $lonInput)
                        .frame(width: 150)
                        .multilineTextAlignment(.trailing)
                        .onSubmit { applyManual() }
                }
                LabeledContent {
                    Button("sim.location.applyCoords") { applyManual() }
                } label: {
                    Text(verbatim: VirtualLocationUIHelper.secondaryReadout(settings, coordSystem: coordSystem))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
            }

            Section("sim.location.presets") {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(VirtualLocationPreset.builtInPresets) { preset in
                            Button(preset.name) {
                                applyWGS84(
                                    latitude: preset.latitude,
                                    longitude: preset.longitude,
                                    altitude: preset.altitude,
                                    recenter: true
                                )
                            }
                            .controlSize(.small)
                        }
                        ForEach(settings.settings.virtualLocationFavorites) { fav in
                            HStack(spacing: 3) {
                                Button {
                                    applyWGS84(
                                        latitude: fav.latitude,
                                        longitude: fav.longitude,
                                        altitude: fav.altitude,
                                        recenter: true
                                    )
                                } label: {
                                    Label(fav.name, systemImage: "star.fill")
                                }
                                .controlSize(.small)
                                Button {
                                    VirtualLocationUIHelper.removeFavorite(settings, id: fav.id)
                                } label: {
                                    Image(systemName: "xmark.circle.fill").font(.caption2)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                Button {
                    favoriteName = ""
                    showSaveFavorite = true
                } label: {
                    Label("sim.location.saveFavorite", systemImage: "star.circle")
                }
            }

            Section("sim.location.precision.title") {
                LabeledContent("sim.location.altitude") {
                    HStack(spacing: 8) {
                        Slider(
                            value: Binding(
                                get: { settings.settings.virtualLocationAltitude },
                                set: { val in settings.update { $0.virtualLocationAltitude = val } }
                            ),
                            in: -50...1500,
                            step: 1
                        )
                        .frame(width: 140)
                        .onChange(of: settings.settings.virtualLocationAltitude) { _, _ in
                            _ = settings.flush()
                        }
                        Text(verbatim: String(format: "%.0f m", settings.settings.virtualLocationAltitude))
                            .font(.caption.monospaced())
                            .frame(width: 54, alignment: .trailing)
                    }
                }
                LabeledContent("sim.location.jitter") {
                    HStack(spacing: 8) {
                        Slider(
                            value: Binding(
                                get: { settings.settings.virtualLocationJitterMeters },
                                set: { val in settings.update { $0.virtualLocationJitterMeters = val } }
                            ),
                            in: 0...15,
                            step: 0.5
                        )
                        .frame(width: 140)
                        .onChange(of: settings.settings.virtualLocationJitterMeters) { _, _ in
                            _ = settings.flush()
                        }
                        Text(verbatim: String(format: "±%.1f m", settings.settings.virtualLocationJitterMeters))
                            .font(.caption.monospaced())
                            .frame(width: 54, alignment: .trailing)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .scrollEdgeEffectStyle(.soft, for: .top)
        .onAppear {
            coordSystem = VirtualLocationCoordSystem(rawSetting: settings.settings.virtualLocationCoordSystem)
            syncFields()
            centerMap(animated: false)
        }
        .onChange(of: settings.settings.virtualLocationCoordSystem) { _, newVal in
            let next = VirtualLocationCoordSystem(rawSetting: newVal)
            if coordSystem != next {
                coordSystem = next
            }
            syncFields()
        }
        .onChange(of: settings.settings.virtualLocationLatitude) { _, _ in
            syncCoordinateChange()
        }
        .onChange(of: settings.settings.virtualLocationLongitude) { _, _ in
            syncCoordinateChange()
        }
        .alert("sim.location.saveFavoriteTitle", isPresented: $showSaveFavorite) {
            TextField("sim.location.favoriteNamePlaceholder", text: $favoriteName)
            Button("button.Cancel", role: .cancel) {}
            Button("button.OK") {
                VirtualLocationUIHelper.saveFavorite(settings, name: favoriteName, coordSystem: coordSystem)
            }
        }
    }

    @ViewBuilder
    private var mapPreview: some View {
        if ProcessInfo.isRunningUnitTests {
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.primary.opacity(0.05))
                .frame(height: 180)
        } else {
            MapReader { proxy in
                Map(position: $cameraPosition) {
                    Marker("sim.location.pinned", coordinate: currentWGS84)
                        .tint(Color.accentColor)
                }
                .mapStyle(.standard)
                .frame(height: 200)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .onTapGesture { pt in
                    if let coord = proxy.convert(pt, from: .local) {
                        applyWGS84(latitude: coord.latitude, longitude: coord.longitude, recenter: false)
                    }
                }
            }
        }
    }

    private func syncFields() {
        let fields = VirtualLocationUIHelper.formattedFields(settings, coordSystem: coordSystem)
        latInput = fields.lat
        lonInput = fields.lon
    }

    private func centerMap(animated: Bool) {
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
        syncFields()
        if suppressNextMapRecenter {
            suppressNextMapRecenter = false
        } else {
            centerMap(animated: false)
        }
    }

    private func applyWGS84(latitude: Double, longitude: Double, altitude: Double? = nil, recenter: Bool) {
        suppressNextMapRecenter = !recenter
        VirtualLocationUIHelper.applyWGS84(settings, latitude: latitude, longitude: longitude, altitude: altitude)
        syncFields()
        if recenter {
            centerMap(animated: true)
        }
    }

    private func applyManual() {
        if VirtualLocationUIHelper.applyManualInputs(
            settings, latInput: latInput, lonInput: lonInput, coordSystem: coordSystem
        ) {
            syncFields()
            centerMap(animated: true)
        }
    }

    private func performSearch() {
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
