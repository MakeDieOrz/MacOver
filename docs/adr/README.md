# MacOver Host ADRs — Lumine 2 Integration

This directory indexes the host-side Architecture Decision Records governing **Lumine 2** integration into MacOver, alongside the clean-room companion repository [`MakeDieOrz/MacOver-Lumine`](https://github.com/MakeDieOrz/MacOver-Lumine).

## Clean-Room Boundary

- **MacOver** (`MakeDieOrz/MacOver`) contains strictly host-side orchestration, capture, safety policy, stealth PlayTools transport, Studio UI, and signed binary verification (`PlayCoverLumine`, `CPlayCoverLumineShm`, `PlayTools`, `PlayCover`).
- **MacOver-Lumine** (`MakeDieOrz/MacOver-Lumine`) owns the open-source contract/schemas (`contract/`), standalone MLX Apple Silicon inference server (`macover-lumine-server`), mock harness (`macover-lumine-mock`), and CI release signing.
- **Permitted Boundary Crossing:** Only CC0 1.0 contract fixtures (`export_fixtures.sh`, checksummed via `SHA256SUMS`) and the frozen wire protocol (`contract/openapi.yaml` and `contract/schemas/*.schema.json`) are vendored into MacOver. No Swift or shell code is shared or copied across repositories.

## Host ADR Index (`MO-ADR`)

| ADR | Issue | Scope & Primary Anchors | Status |
| :--- | :--- | :--- | :--- |
| `MO-ADR-0001` | `#134` | **Lumine 2 Host Integration Architecture** — Endpoint-First abstraction, `PlayCoverLumine`, `LumineAgentCoordinator`, Studio `agent.lumine`, thin MCP tools (`lumine_start`/`stop`/`status`), `vphone` exclusion | Implemented (Pending live 75% domain-gap eval) |
| `MO-ADR-0002` | `#135` | **ExternalRuntime Layout, Unsigned Execution Verification & Sandbox Hardening** — `LumineExternalRuntimeManager.swift`, `LumineRuntimeVerifier.swift` (`[key-2026-01, key-2026-02]`, `O_NOFOLLOW`, Hardened Runtime, quarantine cleanup), `LumineSubprocessLauncher.swift` (`POSIX_SPAWN_START_SUSPENDED` + `csops` `cdhash`), `EntitlementsComposer` `criticalDenyPaths` | Implemented (Pending live `v0.3.0-beta.2` real-weights run) |
| `MO-ADR-0003` | `#136` | **5 Hz SCStream Observation, Virtual Cursor Compositing & Loading Freeze** — `LumineSCStreamCapture.swift` (`showsCursor=false`, `sRGB`), `LumineVirtualCursorCompositor.swift`, `LumineFrameAnalyzer.swift`, `LumineEvalRecorder.swift` | Implemented (Pending live 200-frame capture) |
| `MO-ADR-0004` | `#137` | **Input Executor Protocol & Safety Guardrails** — 30 Hz slice scheduler, `ActionContinuity`, hotkey blacklist, `Alt`-Hold mode ownership, `LumineHumanTakeoverMonitor.swift` (`.emergencyStopOnly` SHM background mode + `Cmd+Shift+.`), StoreKit / Auth guard | Implemented (Pending 30 Hz jitter & 30 min combat eval) |
| `MO-ADR-0005` | `#138` | **PlayTools Synthetic Input Channel (`PTSyntheticInput`)** — `CPlayCoverLumineShm` (8192B SHM Ring), `PTSyntheticInputShm.c`, `PTSyntheticInput.swift`, `PTLinearAgentCameraSwipeState`, `TouchscreenMouseEventAdapter`, bidirectional mode feedback, `agentActive` physical input isolation & 800 ms heartbeat watchdog | Implemented (Pending 360-deg camera accuracy eval) |
| `MO-ADR-0006` | `#139` | **Game Semantic Prompt Templates, Keymap Annotation & Immutability** — `LuminePromptCatalog.swift` (Genshin / Star Rail / Wuthering Waves / Arknights: Endfield / Generic + `game-prompt.schema.json` SHA-256 import), `StudioKeymapSemanticsSheet` (live screenshot overlay + `semanticDescription`), mid-session `POST /reset` confirmation | Implemented |
| `MO-ADR-0007` | `#140` | **Remote GPU Endpoint Security, TLS, Keychain & LAN Privacy Consent** — `LumineEndpointSecurity.swift` (HTTPS baseline, RFC1918 LAN toggle), Keychain token isolation, `LuminePrivacyConsentStore` gate, `PlayCover/Info.plist` (`NSLocalNetworkUsageDescription`) | Implemented (Inline Studio consent toggle; blocking modal deferred) |
| `MO-ADR-0008` | `#141` | **Sparkle EdDSA Update Signature Verification (`SUPublicEDKey`)** — `PlayCover/Info.plist`, `1.build_release.yml` (`SPARKLE_EDDSA_PRIVATE_KEY` -> `appcast.xml`), Tap `appcast/macover.xml`, `prerelease` channel & startup auto-resign | Implemented (Closed) |
| `MO-ADR-0009` | `#142` | **In-App Official Weights Download, Local Pure-Swift Conversion & Beta Runtime Channel** — `LumineExternalRuntimeManager.swift` (`beta` channel `v0.3.0-beta.2+`, `index.json.weights[]`), `LumineModelWeightManager.swift` (`URLSession` Range resume, `HF_ENDPOINT`, SHA-256), `LumineSubprocessLauncher.swift` (`--recommend-quant`, `--convert-weights --delete-source-shards`), `LumineAgentCoordinator.swift` (`--model-dir`), `StudioLumineAgentView.swift` | Implemented (Pending 32G/64G live E2E) |

## Companion Clean-Room ADR Index (`MacOver-Lumine`)

The companion repository [`MakeDieOrz/MacOver-Lumine`](https://github.com/MakeDieOrz/MacOver-Lumine) tracks the model/server-side decisions `ML-ADR-0001` through `ML-ADR-0011` (`MakeDieOrz/MacOver-Lumine#1` through `#11`), aligned on `LumineWireClient` protocol `1.0`, `ExternalRuntime` manifest schemas (`handshake-ready`, `manifest`, `index`, `signature-envelope`, `exit-codes`), and CC0 test fixtures.
