<div align="center">
  <a href="https://github.com/MakeDieOrz/MacOver">
    <img src="images/logo.png" alt="MacOver Logo" width="96" height="96">
  </a>

  <h1>MacOver</h1>

  <p>
    <em>Fake it till you Mac it.</em><br />
    Run decrypted ARM64 iOS apps and games natively on Apple Silicon Macs (macOS 26+).
  </p>

  <p>
    <a href="https://github.com/MakeDieOrz/MacOver/actions/workflows/ci.yml">
      <img src="https://github.com/MakeDieOrz/MacOver/actions/workflows/ci.yml/badge.svg" alt="CI">
    </a>
    <a href="https://github.com/MakeDieOrz/MacOver/releases">
      <img src="https://img.shields.io/github/v/release/MakeDieOrz/MacOver?include_prereleases&label=Release" alt="Release">
    </a>
    <a href="./LICENSE">
      <img src="https://img.shields.io/badge/License-GPLv3%20%2B%20AGPLv3-blue.svg" alt="License">
    </a>
    <img src="https://img.shields.io/badge/macOS-26%2B%20Apple%20Silicon-black.svg" alt="macOS 26+ Apple Silicon">
  </p>

  <p>
    <a href="https://github.com/MakeDieOrz/MacOver/releases">Releases</a>
    ·
    <a href="https://github.com/MakeDieOrz/MacOver/issues">Issues</a>
    ·
    <a href="./docs/VPHONE_CONTAINERS.md">vphone Containers</a>
    ·
    <a href="./PlayTools/README.md">PlayTools Internals</a>
    <br />
    <strong>English</strong>
    ·
    <a href="./README.zh-CN.md">简体中文</a>
    ·
    <a href="./README.ja.md">日本語</a>
  </p>
</div>

MacOver is a heavily reworked fork of [PlayCover](https://github.com/PlayCover/PlayCover) and [PlayTools](https://github.com/PlayCover/PlayTools), built specifically for Apple Silicon Macs on **macOS 26 Tahoe and newer**.

It executes iOS ARM64 binaries directly through Mac Catalyst and an injected `PlayTools` runtime—no CPU emulation—or inside optional hardware-virtualized iOS containers (`MacOverVPhone` + `VPhone.bundle`), wrapping both engines in a unified **Studio** workspace with keyboard/mouse/controller mapping, display and frame-rate control, built-in MITM Network Studio, local MCP automation, and isolated encrypted keychain storage (`KeyCover` / `PlayChain`).

![MacOver Light Showcase](./images/light.png#gh-light-mode-only)
![MacOver Dark Showcase](./images/dark.png#gh-dark-mode-only)

## Studio UI Preview

![MacOver Studio Workspace (Light)](./images/studio-workspace-light.png#gh-light-mode-only)
![MacOver Studio Workspace (Dark)](./images/studio-workspace-dark.png#gh-dark-mode-only)

| App Stage Workbench | Network & MITM Studio |
| --- | --- |
| ![MacOver App Stage (Light)](./images/studio-stage-light.png#gh-light-mode-only)![MacOver App Stage (Dark)](./images/studio-stage-dark.png#gh-dark-mode-only) | ![MacOver Network Studio (Light)](./images/studio-network-light.png#gh-light-mode-only)![MacOver Network Studio (Dark)](./images/studio-network-dark.png#gh-dark-mode-only) |

## What's New in MacOver 1.3 & Why MacOver?

| Area | Upstream PlayCover | MacOver 1.3 |
| --- | --- | --- |
| **Dual-Engine Runtime & vphone Containers** | Mac Catalyst execution only; manual `nvram` boot-arg guides | Native Mac Catalyst + optional virtualized iOS container engine (`MacOverVPhone`, external `VPhone.bundle`, `MCIPASliceNormalizer` 64-bit `arm64` thinning, `Coverfile` layered builds, bundled `macover-cli`, unified Native + Container App Library, auto-unlock GUI app launch, graceful quit shutdown, and read-only `MCHostPreflightView` replacing legacy PlaySign / `nvram` mutation) |
| **Unified Studio UI & Settings** | Legacy SwiftUI split view + blocking `NSAlert` popups | Single-shell macOS 26+ Liquid Glass **Studio** (`StudioRootView`, `StudioRail`, `StudioLiveDockHost`, `StudioCommandBar`, `StudioAppStageView`, `StudioCommandCenterView`, `StudioFleetMonitorView`, `NetworkStudioView`, `StudioStoreView`, `StudioDiagnosticsConsoleView`) with Settings integrated cleanly into the left rail; Classic 1.0 split-view UI retired |
| **Built-in Lumine 2 Agent & MCP Automation** | No AI / agent integration | Autonomous built-in game agent (`PlayCoverLumine` + `StudioLumineAgentView`) with lock-free SHM synthetic input, `ScreenCaptureKit` capture, adaptive reasoning, payment guard & session budgets; plus local `127.0.0.1` MCP server (`PlayCoverMCP`, `macover-mcp`) with `0600` session token, AX + 60Hz `CoverUseBridge`, and custom per-app extensions (`agent-plugin/macover-cover-use`) |
| **Controller, Keymapping & Display** | Basic fixed-step touch simulation | Configurable controller-to-touch response curves & `CADisplayLink` frame-aligned input (`PTCoordinateMath`), synthetic pointer/HID translation, and per-app frame-rate / Metal HUD / pixel budget controls |
| **Network & MITM Studio** | Basic host-list filtering only | Built-in per-app HTTP/HTTPS/WebSocket MITM capture & proxy (`PlayCoverNetwork` + `CPlayCoverNetRules`), isolated per-app root CA, rewrite/mock/redirect/map-remote/fault rules, request Replay, Dry-Run tester, cURL & HAR 1.2 export |
| **Coexistence & Isolation** | Global `io.playcover.PlayCover` container and shared `~/Library/Frameworks/PlayTools.framework` | Isolated under `app.makedie.MacOver`, container-local `PlayTools.framework`, AES-GCM `KeyCover` + `PlayChain` SQLite WAL, `SecureContainerFS`, granular Sandbox Permissions, and `app.makedie.MacOver.Helper` |
| **Runtime Hardening & iOS Shims** | Baseline `PlayTools` hooks | Modular C/ObjC subsystems (`PTFSVirtualizer`, `PTDyldVirtualizer`, `PTSystemSpoofer`, optional ARM64 `svc #0x80` `PTSvcInterceptor`), modern iOS framework shims (`DeviceCheck` / `AppAttest`, `StoreKit 2`, `ActivityKit`), Strict Emulation Mode, Virtual Camera (`PTVirtualCameraFeed`), Virtual Location (`PTLocationVirtualizer`), zero-thread SHM telemetry (`PTTelemetryShm` / `PlayCoverTelemetry`) |
| **Updates, Recovery, i18n & CI** | Manual troubleshooting on crash; partial localizations | Sparkle updates with **Stable** & **Pre-release** channels + Plan C per-machine local signing (`macover local-sign`) + Homebrew Cask auto-sync, `PTSafeMode` early-crash (<3s) recovery, full **21-language** localization (`ar, ca, da, de, en, es, fa, fr, hi, id, it, ja, ko, pt-BR, ro, ru, tr, uk, vi, zh-Hans, zh-Hant`), `./ci/fast_check.sh --full` + Clang Static Analyzer + `RuntimeHarness` |

## Install

### Requirements

- **Apple Silicon Mac** (M1 or newer). Intel Macs are not supported.
- **macOS 26.0 Tahoe or newer**.

### Download

Grab the latest DMG from [GitHub Releases](https://github.com/MakeDieOrz/MacOver/releases), open it, and drag `MacOver.app` into `/Applications`.

#### Install or Upgrade via Homebrew

```sh
brew tap MakeDieOrz/tap
brew trust --cask MakeDieOrz/tap/macover   # Required on Homebrew 7+
brew install --cask MakeDieOrz/tap/macover

# Later upgrades
brew upgrade --cask MakeDieOrz/tap/macover
```

When Homebrew is installed on your Mac, MacOver can also trigger in-app updates (or switch an existing DMG install over to Homebrew Cask) directly from the update prompt.

#### MCP Server & Agent Skill (`cover-use`)

MacOver embeds the MCP server (`/Applications/MacOver.app/Contents/MacOS/macover-mcp`), the `macover` CLI (`macover-cli`), and the built-in `cover-use` skill under `/Applications/MacOver.app/Contents/Resources/Skills/`.

In **Settings -> MCP** or **Studio -> MCP**, use **Copy Skill Prompt** or **Link Skill…**, or paste this prompt directly to your AI coding agent so skill updates follow `MacOver.app` upgrades automatically:

```text
Install the skill from the /Applications/MacOver.app/Contents/Resources/Skills/ directory using a symbolic link to ensure the skill can be updated along with the application bundle.
```

Manual symlink equivalent:

```sh
ln -s /Applications/MacOver.app/Contents/Resources/Skills/cover-use ~/.agents/skills/cover-use
```

> **Note on Ad-hoc Builds**: Prebuilt releases are ad-hoc signed rather than Apple notarized. If macOS flags the app on first launch, run the bundled `Fix-MacOver.command` in the DMG or clear the quarantine attribute manually:
> ```sh
> xattr -cr /Applications/MacOver.app
> ```

### Coexisting with PlayCover

MacOver keeps its apps, settings, keymaps, `PlayChain`, and `PlayTools.framework` inside `~/Library/Containers/app.makedie.MacOver/`, so installing or opening MacOver will not overwrite an existing PlayCover installation or its `~/Library/Frameworks/PlayTools.framework`.

One macOS limit still applies: each iOS `CFBundleIdentifier` shares a single system sandbox directory (`~/Library/Containers/<BundleID>`) and LaunchServices entry, so avoid running the exact same app from both PlayCover and MacOver at the same time.

## Build & Test from Source

Requirements: Xcode (macOS 26 SDK or newer) and Python 3 (optional, for the headless runtime harness).

Open `PlayCover.xcworkspace` in Xcode, or run from the repository root (keep `DEVELOPER_DIR` if `xcode-select` points to CommandLineTools):

```sh
# 0. One-command full CI validation (SwiftLint, Pure-C tests, SwiftPM tests, Clang Static Analyzer, Xcode PlayCoverTests, RuntimeHarness)
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer ./ci/fast_check.sh --full

# 1. Offline SwiftPM module tests (Packages/PlayCoverModules)
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --package-path Packages/PlayCoverModules

# 2. Full Xcode test suite (PlayCoverMachOTests, PlayCoverCoreTests, PlayToolsTests)
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild \
  -workspace PlayCover.xcworkspace \
  -scheme PlayCoverTests \
  -configuration Debug \
  CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO \
  test

# 3. Build Release MacOver.app (embeds PlayCoverHelper, macover-mcp, macover-cli, and PlayTools.framework)
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild \
  -workspace PlayCover.xcworkspace \
  -scheme PlayCover \
  -configuration Release \
  CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO CODE_SIGN_STYLE=Manual \
  build

# 4. Format check + Clang Static Analyzer on PlayTools
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer ./ci/run_static_analysis.sh --check-format

# 5. Headless Mac Catalyst runtime harness against built PlayTools.framework
python3 Tests/RuntimeHarness/run_runtime_harness.py \
  --playtools-framework <path/to/MacOver.app/Contents/Frameworks/PlayTools.framework> \
  --verbose
```

### Further Reading

- Dual-engine runtime, `vphone` containers, `Coverfile` reference, and `macover` CLI: [docs/VPHONE_CONTAINERS.md](./docs/VPHONE_CONTAINERS.md)
- `PlayTools` runtime subsystems, Safe Mode, `CoverUseBridge`, `PluginManifest.json` plugins, and `PLAYTOOLS_DEBUG_LOG=1`: [PlayTools/README.md](./PlayTools/README.md) ([简体中文](./PlayTools/README.zh-CN.md) · [日本語](./PlayTools/README.ja.md))
- Host workspace & module layout: [PlayCover/Documentation.docc/Documentation.md](./PlayCover/Documentation.docc/Documentation.md)

## License

MacOver combines two copyleft-compatible upstream bases:

- **Host app & SwiftPM modules (`MacOver`, derived from [`PlayCover/PlayCover`](https://github.com/PlayCover/PlayCover))**: **GPL-3.0** — see [LICENSE](./LICENSE).
- **Injected runtime (`PlayTools/`, derived from [`PlayCover/PlayTools@e222ce0`](https://github.com/PlayCover/PlayTools))**: **AGPL-3.0** — see [PlayTools/LICENSE](./PlayTools/LICENSE).

Combined binary distributions (`MacOver.app` with embedded `PlayTools.framework`) are distributed under **GPL-3.0 / AGPL-3.0** in accordance with §13 of both licenses.

## Upstream Credits & Libraries

Built on top of the [PlayCover](https://github.com/PlayCover/PlayCover) community's work:

- Lucas Lee — playcover@lucas.icu
- Depal — depal@playcover.io
- Thanks to @iVoider for originally creating PlayCover.

Libraries used:

- [PTFakeTouch](https://github.com/Ret70/PTFakeTouch)
- [Yams](https://github.com/jpsim/Yams)
- [Sparkle](https://github.com/sparkle-project/Sparkle)
- [inject](https://github.com/paradiseduo/inject) *(early Mach-O injection reference; MacOver uses its own `PlayCoverMachO` implementation)*
