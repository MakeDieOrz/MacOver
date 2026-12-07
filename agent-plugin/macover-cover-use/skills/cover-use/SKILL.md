---
name: cover-use
description: Control iOS apps and vphone containers inside MacOver via MCP, invoke the macover container CLI, distill low-token per-app custom extension commands, debug compatibility or MITM traffic, and author .playmap keymaps.
---

# cover-use Operational Guide

Follow a **token-minimal, engine-agnostic workflow** for interacting with apps inside MacOver:

## 1. Unified Perception & Control

1. **Discover & Launch (`macover_apps`)**:
   - Call `macover_apps(op: "list")` to inspect installed Native and `vphone` Container apps (`runtime`, `containerID`, running state, and active `customCommands`).
   - Launch, stop, restart, or focus any app with `macover_apps(op: "launch", bundleID: ...)`. When targeting a specific container or disambiguating dual-installed apps, pass `containerID` on `macover_apps` or suffix `bundleID` as `"<bundleID>@<containerID>"` across tools. MacOver automatically routes each call to the matching Native or `vphone` container automation path.
2. **Inspect Existing Custom Commands First (`macover_ext`)**:
   - Before exploring an app manually with snapshots, check `macover_ext(op: "list", bundleID: ...)` to see if a reusable command already handles the task in one call.
3. **Screen Elements & Interaction (`macover_ui_snapshot`, `macover_act`, `macover_wait`)**:
   - Use `macover_ui_snapshot(bundleID: ...)` with default pruning (`interactiveOnly: true`, `viewportOnly: true`, `bounds: "none"`, `maxNodes: 80`).
   - Use `macover_act` with `ref`, abstract `target` (`{ text, near, side, area, region, asset, point }`), or normalized `nx`/`ny` coordinates (`tap`, `long_press`, `input`, `swipe`, `drag`, `pinch`, `key`, `shortcut`, `clipboard`).
4. **Visual Grid Fallback (`macover_screenshot`)**:
   - Only capture screenshots when unlabelled icons need inspection or visual verification is required.
   - Pass `clipRef` or `clipNorm` with default `maxDim: 768` and `format: "jpeg"`, or `grid: true` when locating a normalized region for `capture_asset`.

## 2. Container Runtime & `macover` CLI (`macover_cli` / Shell)

- **Via MCP (`macover_cli`)**:
  - Call `macover_cli(args: [...])` to inspect or manage `vphone` containers, images, `Coverfile` builds, checkpoints, logs, and container apps directly through MCP.
  - Omit the leading `macover` token (or pass it cleanly; it is normalized). `format: "json"` is the default and returns structured JSON in `data` alongside `exitCode`.
  - When `MacOver.app` is running, mutating CLI calls automatically refresh the Studio Runtime UI; read-only and container CLI commands also work offline when `MacOver.app` is closed.
- **Via Shell (`macover` CLI)**:
  - Prefer `macover` on `PATH` (automatically linked when installed via Homebrew Cask `MakeDieOrz/tap/macover`, or linked to `/usr/local/bin/macover` from Runtime Settings).
  - Fallback binary path inside the app bundle: `/Applications/MacOver.app/Contents/MacOS/macover-cli`.
  - Always pass `--format json` before subcommands when parsing output programmatically.
- **Destructive / Privileged Operations**:
  - `rm`, `image rm`, `image prune`, `checkpoint restore`, `checkpoint rm`, `app uninstall`, and `exec` require explicit user confirmation (`confirmed: true` in `macover_cli`).
  - See [vphone-containers-cli.md](references/vphone-containers-cli.md) for the full command reference and container UI pairing flow.

## 3. Token-Minimal Interaction Loop

- Batch deterministic sequences into a single `macover_act(steps: [...], settleMs: 250, observe: "diff")` call.
- Wait for UI or API milestones inside MacOver with `macover_wait` (`textAppears`, `textDisappears`, `refExists`, `uiStable`, `networkMatch`, `appReady`) instead of polling with repeated snapshots.
- Narrow large trees with `scopeRef`, `query`, `roles`, or request `bounds: "center"` only when coordinate math is needed.
- On `STALE_REF`, match against the returned candidate lines instead of re-fetching full unfiltered trees.

## 4. Custom Per-App Extensions (`macover_ext`)

- When a user performs repeatable tasks (check-ins, reward claims, status checks, multi-step forms) or works with non-Accessibility apps, distill the flow into a custom command using `macover_ext` (`guide`, `get`, `validate`, `capture_asset`, `put`, `run`).
- Express targets abstractly (`text`, `near`/`side`, `area`/`region`, or `asset`) — never store transient refs or raw pixel coordinates.
- See [app-extension-authoring.md](references/app-extension-authoring.md) for the complete schema, workflow, and examples.

## 5. Network Studio 2.0 & Unified Diagnostics

- Pair UI actions with `macover_network(op: "list", rewrittenOnly: ...)` and `macover_network(op: "detail", id: ..., jsonPath: ...)`.
- Replay requests with overrides (`replay`), export cURL (`curl`) or HAR (`export_har`), inspect WebSocket frames (`ws_frames`), and read host/counter summaries (`stats`).
- Manage unified `BLOCK`/`ALLOW`/`MITM`/`NO-MITM` rules (`add`, `remove`, `set`), structured rewrites (`rewrites_get`, `rewrites_add`, `rewrites_remove`, `rewrites_set`), and dry-run evaluation (`test`) via `macover_network_rules`.
- Sensitive headers (`Authorization`, `Cookie`, API keys), URL query secrets, HAR exports, WebSocket frames, and request/response bodies stay redacted unless explicitly unlocked in Settings -> MCP.
- Use `macover_diagnostics(sections: ["compat_report"])` for synthesized one-shot triage (Shield probes, telemetry/Jetsam pressure, MITM TLS errors, crashes, Safe Mode breadcrumb, and actionable recommendations), alongside granular sections (`runtime`, `macho`, `safemode`, `logs`, `crash`, `telemetry`, `shield`, `storage`).
- See [network-studio-debugging.md](references/network-studio-debugging.md), [compatibility-debugging.md](references/compatibility-debugging.md), and [keymap-authoring.md](references/keymap-authoring.md).

## 6. Human-in-the-Loop Safety Boundaries

- **Pause and ask the user to take over manually** for payments/IAP purchases, password/credential entry, 2FA/OTP codes, CAPTCHAs, or destructive account actions.
- Set `"requiresConfirmation": true` on any custom extension command that modifies sensitive state or triggers financial/destructive operations.
- Never attempt to extract KeyCover / PlayChain secrets or escalate privileges.
