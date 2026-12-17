# ``MacOver``

Run iOS apps and games natively on Apple Silicon Macs (macOS 26.0 Tahoe and newer) or inside optional virtualized `vphone` iOS containers with a unified Liquid Glass Studio UI, keyboard, mouse, trackpad, and controller mapping, built-in MITM Network Studio, and local MCP automation.

## Overview

MacOver 1.2 unifies `MacOver.app` (`app.makedie.MacOver`), `PlayCoverHelper` (`app.makedie.MacOver.Helper`), modular SwiftPM packages (including `MacOverVPhone` and `macover`), `macover-cli`, and the Mac Catalyst `PlayTools` runtime (`app.makedie.PlayTools`) inside `PlayCover.xcworkspace`.

### MacOver 1.2 Workspace Layout

- **`Packages/PlayCoverModules`**: Zero-dependency SwiftPM workspace packages (`PlayCoverCore`, `PlayCoverInstaller`, `PlayCoverMachO`, `PlayCoverKeymapping`, `PlayCoverSandbox`, `PlayCoverNetwork`, `PlayCoverTelemetry`, `PlayCoverMCP`, `macover-mcp`, `MacOverVPhone`, `macover`, `PlayCoverUI`, `PlayCoverLumine`, plus C bridges `CPlayCoverNetRules`, `CPlayCoverLumineShm`) with standalone offline test targets (`PlayCoverCoreSPMTests`, `PlayCoverInstallerSPMTests`, `PlayCoverMachOSPMTests`, `PlayCoverSandboxSPMTests`, `PlayCoverNetworkSPMTests`, `PlayCoverTelemetrySPMTests`, `PlayCoverUISPMTests`, `PlayCoverMCPSPMTests`, `MacOverVPhoneSPMTests`, `PlayCoverLumineSPMTests`).
- **`MacOver.app` (`PlayCover` target) & `MacOverCLI`**: Single-shell macOS Studio SwiftUI host app (`PlayCover/Views/Studio`) and container runtime workspace (`PlayCover/Views/Runtime`, `MCContainerRuntimeCoordinator`) wired through `PlayCoverDependencies`, embedding `macover-cli`, localized across all 21 languages (`Localizable.xcstrings`), with classic 1.0 split-view UI removed.
- **`PlayCoverHelper`**: Privileged XPC LaunchDaemon tool (`app.makedie.MacOver.Helper`) paired with `DualTrackPrivilegeEscalator` AppleScript fallback for ad-hoc/local builds.
- **`PlayTools` & `CoverUseBridge`**: Modular Mac Catalyst runtime (`PlayTools/PlayTools/Subsystems/`), `AKInterface.bundle` AppKit window bridge, optional 60Hz `CoverUseBridge`, `PTSafeMode` early-crash recovery, `PluginManifest.json`-driven `UserPlugins`, `PlayedAppleDBBackup`, `PTTelemetryShm`, `PLAYTOOLS_DEBUG_LOG=1` syscall tracing, and 21-language `Playtools.xcstrings`.

### Quick Verification Commands

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer ./ci/fast_check.sh --full
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --package-path Packages/PlayCoverModules
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild -workspace PlayCover.xcworkspace -scheme PlayCoverTests -configuration Debug CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO test
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer ./ci/run_static_analysis.sh --check-format
```
