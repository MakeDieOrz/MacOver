# MacOver Host ADRs — Lumine 2 Integration

This directory indexes the host-side Architecture Decision Records governing **Lumine 2** integration into MacOver, alongside the clean-room companion repository [`MakeDieOrz/MacOver-Lumine`](https://github.com/MakeDieOrz/MacOver-Lumine).

## Clean-Room Boundary

- **MacOver** (`MakeDieOrz/MacOver`) contains strictly host-side orchestration, capture, safety policy, stealth PlayTools transport, Studio UI, and signed binary verification (`PlayCoverLumine`, `CPlayCoverLumineShm`, `PlayTools`, `PlayCover`).
- **MacOver-Lumine** (`MakeDieOrz/MacOver-Lumine`) owns the open-source contract/schemas (`contract/`), standalone MLX Apple Silicon inference server (`macover-lumine-server`), mock harness (`macover-lumine-mock`), and CI release signing.
- **Permitted Boundary Crossing:** Only CC0 1.0 contract fixtures (`export_fixtures.sh`, checksummed via `SHA256SUMS`) and the frozen wire protocol (`contract/openapi.yaml` and `contract/schemas/*.schema.json`) are vendored into MacOver. No Swift or shell code is shared or copied across repositories.

## Host ADR Index (`MO-ADR`)

| ADR | Issue | Scope & Primary Anchors | Status |
| :--- | :--- | :--- | :--- |
| `MO-ADR-0001` | `#134` | **Endpoint Security, Keychain Isolation & Remote Consent Gate** — `LumineEndpointSecurity.swift`, `LumineWireClient.swift`, `LumineAgentCoordinator.swift`, `PlayCover/Info.plist` | Implemented |
| `MO-ADR-0002` | `#135` | **Stealth SHM Synthetic Input & Guest Feedback** — `CPlayCoverLumineShm`, `PTSyntheticInputShm.c`, `PTSyntheticInput.swift`, `PlayCoverLumine/LuminePlayToolsSHMClient.swift`, `PlayApp.prepareSyntheticInputShmFile`, `EntitlementsComposer` (`SyntheticInput` literal only) | Implemented |
| `MO-ADR-0003` | `#136` | **Persistent 5 Hz SCStream Observation & Virtual Cursor Compositor** — `LumineSCStreamCapture.swift` (`showsCursor=false`, `sRGB`), `LumineVirtualCursorCompositor.swift`, `LumineFrameAnalyzer.swift` | Implemented |
| `MO-ADR-0004` | `#137` | **OpenAI-Compatible Wire Client, Prompt Versioning & Parse Guard** — `LumineWireModels.swift`, `LumineWireClient.swift`, `LumineActionParser.swift`, `LuminePromptCatalog.swift`, `KeymapData.semanticDescription` | Implemented |
| `MO-ADR-0005` | `#138` | **Linear 30 Hz Camera Swipe & Dual Payment/Auth Guard** — `PTLinearAgentCameraSwipeState`, `PlayAction.LinearAgentCameraSwipe`, `TouchscreenMouseEventAdapter`, `SKPaymentQueue` / `ASAuthorizationController` / `WKWebView` / `UIAlertController` guards | Implemented |
| `MO-ADR-0006` | `#139` | **Listen-Only CGEventTap Human Takeover, `agent.lumine` Studio UI & Thin MCP Tools** — `LumineHumanTakeoverMonitor.swift` (`0x4D434C55`, `Cmd+Shift+.`), `StudioLumineAgentView.swift`, `MCPToolRegistry` (`lumine_start`, `lumine_stop`, `lumine_status`) | Implemented |
| `MO-ADR-0007` | `#140` | **Signed ExternalRuntime & MLX Process Verification** — `LumineRuntimeVerifier.swift` (Ed25519 + SHA-256 + Hardened Runtime + CDHash + quarantine cleanup), `LumineExternalRuntimeManager.swift` (24 GB check), `LumineSubprocessLauncher.swift` (`POSIX_SPAWN_START_SUSPENDED` + kernel `csops` `cdhash` check) | Implemented |
| `MO-ADR-0008` | `#141` | **Sparkle EdDSA Update Signature Verification (`SUPublicEDKey`)** — `PlayCover/Info.plist`, `1.build_release.yml` (`SPARKLE_EDDSA_PRIVATE_KEY` -> `appcast.xml`), offline keypair generated at `~/.config/macover-secrets/` | Public key & workflow wired; awaiting maintainer secret upload |

## Companion Clean-Room ADR Index (`MacOver-Lumine`)

The companion repository [`MakeDieOrz/MacOver-Lumine`](https://github.com/MakeDieOrz/MacOver-Lumine) tracks the model/server-side decisions `ML-ADR-0001` through `ML-ADR-0011` (`MakeDieOrz/MacOver-Lumine#1` through `#11`), aligned on `LumineWireClient` protocol `1.0`, `ExternalRuntime` manifest schemas (`handshake-ready`, `manifest`, `index`, `signature-envelope`, `exit-codes`), and CC0 test fixtures.
