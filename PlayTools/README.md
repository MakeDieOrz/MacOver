# PlayTools (MacOver 1.2)

**English** · [简体中文](./README.zh-CN.md) · [日本語](./README.ja.md)

`PlayTools` is the injected Mac Catalyst (`arm64`) runtime framework of [MacOver](../README.md) (derived from `PlayCover/PlayTools@e222ce0` under **AGPL-3.0**). It builds natively inside `PlayCover.xcworkspace` (no Carthage or external patch diffs required) alongside `AKInterface.bundle` and `CoverUseBridge` to provide display scaling, input translation, system and hardware virtualization, Virtual Camera/Location simulation, Safe Mode recovery, shared-memory telemetry, and extensible user plugins.

## Core Capabilities

### Display Control & AppKit Window Bridge

PlayTools allows per-app display and window customization:

- Resolution presets (`1080p`, `1440p`, `4K`, and custom dimensions)
- Aspect ratios (`16:9`, `16:10`, `4:3`, and free scaling)
- Custom scale factors (`1.0`, `1.5`, `2.0`, etc.) with proportional viewport clamping and GPU pixel budget awareness
- Target frame rate clamping (`CADisplayLink` / `MTKView`)
- Display orientation switching & rotation during gameplay
- Application category type (`LSApplicationCategoryType`, e.g., `game` for Screen Time integration)
- Custom Discord Rich Presence activity & spoofed device profiles (`M1`/`M4`/`M5` iPad, `A12X`, `iPhone` profiles)

`AKInterface.bundle` works together with `PTCoordinateMath` to provide an explicit AppKit `NSWindow` geometry, pointer capture, and orientation bridge across modern macOS releases.

### Key Mapping & Input Translation

PlayTools maps desktop input events to simulated iOS multi-touch events (`PTFakeTouch` + `PTCoordinateMath`):

- **Supported input devices**: Keyboard, Mouse, Trackpad, Game Controller
- **Mappable actions**: Button, Joystick (Fixed / Floating WASD), Camera Control (mouse look), Draggable Button

### Runtime Virtualization & Subsystems (`PlayTools/PlayTools/Subsystems/`)

Runtime hooks are organized into focused C and Objective-C translation units:

- **Filesystem (`PTFSVirtualizer`, `PTFSVirtualizerObjC`, `PTFSOpenStat`, `PTFSAttrStatfs`, `PTFSMutatorsWalkers`, `PTFSProcDir`, `PTFSPathResolver`)**: Sandbox container path virtualization, lexical normalization, Root WorkDir mapping, and hidden-path protection.
- **Dynamic Loader & Runtime (`PTDyldVirtualizer`, `PTDyldLoaders`, `PTObjCRuntimeVirtualizer`, `PTDetectionRules`)**: Dyld image filtering and `dlopen`/`dlsym`/`objc_*` hiding for anti-detection.
- **System & Device Spoofing (`PTSystemSpoofer`, `PTSystemSpooferObjC`, `PTSystemSpooferIdentity`, `PTSystemSpooferSysctl`, `PTSystemSpooferIOKitMG`, `PTSystemSpooferMachVM`, `PTSystemSpooferSyscallMIG`, `PTSystemSpooferEnvBundle`)**: Device model, iOS version parity (`reportedIOSVersion` for macOS 26/27), `sysctl`/`uname`, `IOKit`/`MobileGestalt`, Mach VM queries, and environment spoofing.
- **Inline Syscall Interception (`PTSvcInterceptor`, `PTArm64StubMath`)**: Opt-in ARM64 inline `svc #0x80` syscall interception for strict anti-cheat/environment parity checks, cleanly bypassed in Safe Mode.
- **Code Signing & Entitlements (`PTEntitlements`, `PTCodeSignParser`)**: `csops`, `ptrace`, and entitlement query compatibility.
- **Networking & MITM (`PTNetworkVirtualizer`, `PTNetworkRules`, `PTNetworkSocketIf`)**: Per-app rule-based network filtering, proxy routing, and per-app isolated custom CA TLS pinning compatibility.
- **Graphics & Media (`PTGraphicsVirtualizer`, `PTMetalLibRewriter`, `PTVirtualCameraFeed`, `PTMediaInputSpooferObjC`)**: Metal scaling hooks and AVFoundation virtual camera injection (local images, scannable QR codes, or looping MP4/MOV video).
- **Location, Sensors & WebKit (`PTLocationVirtualizer`, `PTCoreMotionVirtualizer`, `PTWebKitVirtualizer`, `PTWebKitScripts`)**: Live CoreLocation & WebView geolocation spoofing with GNSS jitter, motion update throttling, and WebKit compatibility scripts.
- **Framework Compatibility (`PTFrameworkCompatCloud`, `PTFrameworkCompatServices`)**: Compatibility shims for iOS system and cloud frameworks on Mac Catalyst.
- **Telemetry, Registry & Tracing (`PTTelemetryShm`, `PTRegistration`, `PTDebugTrace`, `PTInterposeRegistry`)**: Lock-free shared-memory FPS/GPU/shield telemetry without background threads, dynamic anti-detection registration, and TLV-safe, recursion-safe C/ObjC syscall tracing.

### PlayChain & `KeyCover` (`PlayedAppleDB`)

`PlayedAppleDB` provides an isolated per-app SQLite-backed keychain replacement (WAL mode, encrypted via `KeyCover` AES-GCM master key in MacOver's Keychain/container) for apps that experience Keychain entitlement issues without disabling SIP or AMFI. Before applying schema migrations, `PlayedAppleDBBackup` automatically creates an atomic pre-migration backup to prevent credential loss.

---

## Safe Mode (`PTSafeMode`)

To prevent crash loops in misconfigured or incompatible apps:

1. PlayTools writes a `.launching_in_progress` breadcrumb under the app's PlayTools cache directory at startup and clears it after the process remains stable past the startup window.
2. If the app exits abnormally within the early startup window (< 3 seconds), the next launch activates **Safe Mode** and notifies the host app:
   - Skips loading third-party plugins in `UserPlugins/`.
   - Disables custom network rules and inline syscall interception.
   - Disables frame cap and `iOS` version override, and reverts display scaling (`customScaler`) to `1.0`.
3. A clean exit (or manual toggle) clears Safe Mode state so normal settings resume on subsequent launches.

---

## User Plugins & Automation Bridge (`PTPluginContainer`, `CoverUseBridge`)

MacOver syncs per-app plugins from:

```text
~/Library/Containers/app.makedie.MacOver/PlayTools/UserPlugins/<bundleID>/
```

into the wrapped app's `Frameworks/UserPlugins/` directory during installation and launch synchronization (`PlayTools.syncUserPlugins`).

Each directory-style plugin or paired `<PluginName>.manifest.json` follows the `PTPluginManifest` schema:

- `manifestVersion`: Schema version string (e.g., `"1.0"`)
- `identifier`: Reverse-DNS plugin identifier
- `name`: Display name
- `version`: Plugin semantic version
- `minPlayToolsVersion`: Minimum compatible PlayTools version (`"1.0.0"` or `"0.0.0"`)
- `targetBundleIdentifiers`: Array of allowed bundle IDs (or `["*"]`)
- `loadPriority`: Integer load order priority (lower loads earlier, default `100`)
- `capabilities`: Array of declared plugin capability tags
- `entrypoint`: Entry dylib filename relative to the plugin bundle

Plugins can dynamically hide their own images and Objective-C classes from target app inspection using the C ABI declared in `PlayTools/PlayTools/Subsystems/PTRegistration.h`:

- `pt_register_hidden_module(const char *image_name_fragment)`
- `pt_register_hidden_class(const char *objc_class_name)`
- `pt_register_hidden_image_header(const void *mach_header)`

**Automation Bridge (`PlayTools/CoverUseBridge`)**: Opt-in in-process bridge providing 60Hz touch gestures and unoccluded window screenshots when launched by MacOver/MCP (`127.0.0.1` only with `0600` container session token). When disabled, zero bridge plugin code is staged into the target app.

Note: `UserPlugins/` loading is automatically skipped whenever `PTSafeMode` is active.

---

## Diagnostics (`PLAYTOOLS_DEBUG_LOG=1`)

Set `PLAYTOOLS_DEBUG_LOG=1` in the target app's environment to emit TLV-safe, recursion-safe, `errno`-preserving interposition trace lines to `stderr` in the format:

```text
[PlayTools] [<subsystem>] <function>: <message>
```

For example, traces cover `spoofer`, `dyld`, `fs`, `entitlements`, `network`, `graphics`, and `reg` events without attaching a debugger.

---

## How It Works

During IPA installation, `PlayCoverMachO` validates Mach-O slices and inserts `PlayTools.framework` (`LC_LOAD_DYLIB`). When launched on macOS, `PlayLoader` initializes subsystems safely before Objective-C `+load` / dyld TLV teardown hazards, loads `AKInterface.bundle` for AppKit bridging, enforces `PTSafeMode` / `PTPluginContainer`, streams shared-memory stats (`PTTelemetryShm`) when enabled, and translates desktop input and window events for the mobile target.

PlayTools localization uses a String Catalog (`PlayTools/PlayTools/Playtools.xcstrings`) compiled into `PlayTools.strings` across all **21 supported languages** (`ar, ca, da, de, en, es, fa, fr, hi, id, it, ja, ko, pt-BR, ro, ru, tr, uk, vi, zh-Hans, zh-Hant`) to avoid colliding with the target app's own `Localizable.strings`.

---

## How to Build & Test

`PlayTools` builds directly as a **Mac Catalyst (`arm64`)** framework targeting macOS 26.0+ via `PlayCover.xcworkspace` (or standalone via `PlayTools/PlayTools.xcodeproj`).

### Full Workspace Build & Install

Building the `PlayCover` scheme in `PlayCover.xcworkspace` automatically builds `PlayTools.framework`, `AKInterface.bundle`, and `CoverUseBridge`, embedding them into `MacOver.app`:

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild \
  -workspace PlayCover.xcworkspace \
  -scheme PlayCover \
  -configuration Release \
  CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO \
  build
```

### Standalone PlayTools Build & Unit Tests

```sh
# Build PlayTools (Mac Catalyst arm64)
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild \
  -project PlayTools/PlayTools.xcodeproj \
  -scheme PlayTools \
  -configuration Debug \
  -destination 'generic/platform=macOS,variant=Mac Catalyst' \
  ARCHS=arm64 ONLY_ACTIVE_ARCH=NO \
  CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO \
  build

# Run PlayToolsTests (via workspace scheme)
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild \
  -workspace PlayCover.xcworkspace \
  -scheme PlayCoverTests \
  -configuration Debug \
  -only-testing:PlayToolsTests \
  CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO \
  test
```

### CI, Static Analysis & Live Runtime Harness

```sh
# Full check suite (SwiftLint, Pure-C tests, SwiftPM, Clang Static Analyzer, PlayCoverTests, RuntimeHarness)
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer ./ci/fast_check.sh --full

# Format check (.clang-format / .clang-tidy) + Clang Static Analyzer (0 findings target)
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer ./ci/run_static_analysis.sh --check-format

# Live Mac Catalyst injection, Safe Mode, PluginManifest, & PLAYTOOLS_DEBUG_LOG=1 harness
python3 Tests/RuntimeHarness/run_runtime_harness.py \
  --playtools-framework <path/to/PlayTools.framework> \
  --verbose
```

## Products

- **`PlayTools.framework`**: Main Mac Catalyst dynamic library injected into wrapped iOS apps.
- **`AKInterface.bundle`**: Native macOS AppKit bridge bundle inside `PlayTools.framework/PlugIns/AKInterface.bundle` handling cursor/input/window geometry integration.
- **`CoverUseBridge`**: Optional 60Hz touch & window capture automation plugin staged only when enabled.
- **`PlayTools.strings`**: Compiled 21-language localization bundles (`*.lproj/PlayTools.strings`) synced into wrapped apps alongside `PlayTools.framework`.
