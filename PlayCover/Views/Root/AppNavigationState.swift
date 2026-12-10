//
//  AppNavigationState.swift
//  PlayCover
//

import Foundation
import Observation
import SwiftUI

enum SidebarDestination: Hashable {
    case library
    case storeAll
    case storeSource(UUID)
}

enum ConfigPane: String, CaseIterable, Identifiable, Hashable {
    case overview
    case display
    case device
    case location
    case camera
    case input
    case network
    case plugins
    case mcpExtensions
    case advanced
    case info

    var id: String { rawValue }

    var titleKey: String { "config.pane.\(rawValue)" }

    var systemImage: String {
        switch self {
        case .overview: return "slider.horizontal.3"
        case .display: return "display"
        case .device: return "ipad.landscape"
        case .location: return "location.fill.viewfinder"
        case .camera: return "camera.viewfinder"
        case .input: return "keyboard"
        case .network: return "network.badge.shield.half.filled"
        case .plugins: return "puzzlepiece.extension"
        case .mcpExtensions: return "sparkles.rectangle.stack"
        case .advanced: return "wrench.and.screwdriver"
        case .info: return "info.circle"
        }
    }
}

@MainActor
@Observable
final class AppNavigationState {
    var sidebarDestination: SidebarDestination? = .library
    var configTargetID: PlayApp.ID?
    var activeConfigPane: ConfigPane = .overview
    var selectedAppID: PlayApp.ID?
    var selectedStoreApp: SourceAppsData?
    var showInspector: Bool = true
    var isDrawerAvailable: Bool = true
    var isRuntimeSetupShown: Bool = false
    var isInstallContainerIPASheetShown: Bool = false
    var searchText: String = ""
    var pendingImportIPATrigger: UUID?
    var pendingOpenSettingsTrigger: UUID?
    var pendingSettingsCategory: String?

    func requestOpenSettings(category: String? = nil) {
        pendingSettingsCategory = category
        pendingOpenSettingsTrigger = UUID()
    }

    func openConfiguration(for app: PlayApp, pane: ConfigPane = .overview) {
        selectedAppID = app.id
        activeConfigPane = pane
        withAnimation(.snappy) {
            configTargetID = app.id
        }
    }

    func closeConfiguration() {
        withAnimation(.snappy) {
            configTargetID = nil
        }
    }
}
