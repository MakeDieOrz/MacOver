# ``MacOver``

Run iOS apps and games natively on Apple Silicon Macs (macOS 26.0 Tahoe and newer) with a unified Liquid Glass Studio UI, keyboard, mouse, trackpad, and controller mapping, built-in MITM Network Studio, and local MCP automation.

## Overview

MacOver 1.1 unifies the `MacOver.app` macOS host application (`app.makedie.MacOver`), privileged helper tool (`app.makedie.MacOver.Helper`), modular SwiftPM packages, and the Mac Catalyst `PlayTools` runtime (`app.makedie.PlayTools`) inside `PlayCover.xcworkspace`.

### Architecture Modules (`Packages/PlayCoverModules`)

- **`PlayCoverCore`**: Bundle metadata (`AppInfo`), IPA/signature verification (`AppIntegrity`), shell execution (`Shell`), network rule parsing (`NetworkRuleParser`, `PlayRules`), `KeyCover` / `PlayChain` security, diagnostics (`PlayCoverDiagnostics`), and URL/file helpers.
- **`PlayCoverInstaller`**: IPA download, catalog source loading, signature verification, and install orchestration.
- **`PlayCoverMachO`**: Direct Mach-O slice inspection, `LC_LOAD_DYLIB` injection, code-signing orchestration, and per-app `UserPlugins` syncing (`Macho`, `PlayTools`).
- **`PlayCoverKeymapping`**: Key code tables and keymap serialization (`KeyCodeNames`, `KeymapData`).
- **`PlayCoverSandbox`**: Dual-track privilege escalation (`DualTrackPrivilegeEscalator`), `PlayCoverHelper` XPC protocol (`PlayCoverHelperProtocol`), input/path validation (`HelperSecurityValidator`), and AMFI NVRAM setup (`SystemConfig`).
- **`PlayCoverNetwork` & `CPlayCoverNetRules`**: Per-app HTTP/HTTPS/WebSocket MITM capture proxy, isolated custom root CA management, rewrite/mock/redirect/fault rules, Dry-Run tester, and HAR export.
- **`PlayCoverTelemetry` & `CPlayCoverTelemetryShm`**: Lock-free shared-memory FPS, GPU, CPU, Jetsam, and environment-shield telemetry collection.
- **`PlayCoverMCP` & `macover-mcp`**: Loopback `127.0.0.1` local MCP server (`0600` session token), Accessibility + optional `CoverUseBridge` UI/gesture automation, and custom low-token per-app MCP extensions.
- **`PlayCoverUI`**: Async alert sheet presentation (`AlertPresenter`), Safe Mode startup alerts (`StartupAlertCenter`), toast notifications (`ToastVM`), progress/install state (`ProgressVM`, `InstallVM`), UI preferences (`UIPreferences`), modifier tracking (`ModifierKeyObserver`), sound device preparation (`SoundDeviceService`), and notification helpers (`NotifyService`).

### Host Application & Helper

- **`MacOver.app` (`PlayCover` Swift module)**: Single-shell Studio SwiftUI application (`PlayCover/Views/Studio`) using explicit dependency injection via `PlayCoverDependencies` and non-blocking async UI sheets, localized across 21 languages.
- **`PlayCoverHelper`**: Privileged LaunchDaemon tool (`app.makedie.MacOver.Helper`) using `SMAppService` when signed with Developer ID with AppleScript admin fallback.
- **`PlayTools`, `AKInterface`, & `CoverUseBridge`**: Mac Catalyst `arm64` injection runtime (`app.makedie.PlayTools`, AGPL-3.0) featuring modular C/ObjC virtualization subsystems (`PTFSVirtualizer`, `PTDyldVirtualizer`, `PTSystemSpoofer`, optional `PTSvcInterceptor`), `PTVirtualCameraFeed`, `PTLocationVirtualizer`, `PTTelemetryShm`, `PTSafeMode`, `PluginManifest.json`-validated `PTPluginContainer`, `PTRegistration` dynamic hiding, `PlayedAppleDBBackup`, and 21-language `Playtools.xcstrings`.
