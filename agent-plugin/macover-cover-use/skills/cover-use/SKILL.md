---
name: cover-use
description: Control iOS apps running inside MacOver via MCP, distill low-token per-app custom extension commands, debug compatibility or MITM traffic, and author .playmap keymaps.
---

# cover-use Operational Guide

Follow a **token-minimal, engine-agnostic workflow** for interacting with apps inside MacOver:

## 1. Unified Perception & Control

1. **Discover & Launch (`macover_apps`)**:
   - Call `macover_apps(op: "list")` to inspect installed apps, running `pid`, and active `customCommands` count.
   - Launch or focus an app with `macover_apps(op: "launch", bundleID: ...)`. MacOver automatically prepares the right perception and input channels even for apps without system Accessibility support (custom views, embedded web content, or custom-drawn game canvases).
2. **Inspect Existing Custom Commands First (`macover_ext`)**:
   - Before exploring an app manually with snapshots, check `macover_ext(op: "list", bundleID: ...)` to see if a reusable command already handles the task in one call.
3. **Screen Elements & Interaction (`macover_ui_snapshot`, `macover_act`, `macover_wait`)**:
   - Use `macover_ui_snapshot(bundleID: ...)` with default pruning (`interactiveOnly: true`, `viewportOnly: true`, `bounds: "none"`, `maxNodes: 80`).
   - Use `macover_act` with `ref`, abstract `target` (`{ text, near, side, area, region, asset, point }`), or normalized `nx`/`ny` coordinates (`tap`, `long_press`, `input`, `swipe`, `drag`, `pinch`, `key`, `shortcut`, `clipboard`).
4. **Visual Grid Fallback (`macover_screenshot`)**:
   - Only capture screenshots when unlabelled icons need inspection or visual verification is required.
   - Pass `clipRef` or `clipNorm` with default `maxDim: 768` and `format: "jpeg"`, or `grid: true` when locating a normalized region for `capture_asset`.

## 2. Token-Minimal Interaction Loop

- Batch deterministic sequences into a single `macover_act(steps: [...], settleMs: 250, observe: "diff")` call.
- Wait for UI or API milestones inside MacOver with `macover_wait` (`textAppears`, `textDisappears`, `refExists`, `uiStable`, `networkMatch`, `appReady`) instead of polling with repeated snapshots.
- Narrow large trees with `scopeRef`, `query`, `roles`, or request `bounds: "center"` only when coordinate math is needed.
- On `STALE_REF`, match against the returned candidate lines instead of re-fetching full unfiltered trees.

## 3. Custom Per-App Extensions (`macover_ext`)

- When a user performs repeatable tasks (check-ins, reward claims, status checks, multi-step forms) or works with non-Accessibility apps, distill the flow into a custom command using `macover_ext` (`guide`, `get`, `validate`, `capture_asset`, `put`, `run`).
- Express targets abstractly (`text`, `near`/`side`, `area`/`region`, or `asset`) — never store transient refs or raw pixel coordinates.
- See [app-extension-authoring.md](references/app-extension-authoring.md) for the complete schema, workflow, and examples.

## 4. Network Studio 2.0 & Unified Diagnostics

- Pair UI actions with `macover_network(op: "list", rewrittenOnly: ...)` and `macover_network(op: "detail", id: ..., jsonPath: ...)`.
- Replay requests with overrides (`replay`), export cURL (`curl`) or HAR (`export_har`), inspect WebSocket frames (`ws_frames`), and read host/counter summaries (`stats`).
- Manage unified `BLOCK`/`ALLOW`/`MITM`/`NO-MITM` rules (`add`, `remove`, `set`), structured rewrites (`rewrites_get`, `rewrites_add`, `rewrites_remove`, `rewrites_set`), and dry-run evaluation (`test`) via `macover_network_rules`.
- Sensitive headers (`Authorization`, `Cookie`, API keys), URL query secrets, HAR exports, WebSocket frames, and request/response bodies stay redacted unless explicitly unlocked in Settings -> MCP.
- Use `macover_diagnostics(sections: ["compat_report"])` for synthesized one-shot triage (Shield probes, telemetry/Jetsam pressure, MITM TLS errors, crashes, Safe Mode breadcrumb, and actionable recommendations), alongside granular sections (`runtime`, `macho`, `safemode`, `logs`, `crash`, `telemetry`, `shield`, `storage`).
- See [network-studio-debugging.md](references/network-studio-debugging.md), [compatibility-debugging.md](references/compatibility-debugging.md), and [keymap-authoring.md](references/keymap-authoring.md).

## 5. Human-in-the-Loop Safety Boundaries

- **Pause and ask the user to take over manually** for payments/IAP purchases, password/credential entry, 2FA/OTP codes, CAPTCHAs, or destructive account actions.
- Set `"requiresConfirmation": true` on any custom extension command that modifies sensitive state or triggers financial/destructive operations.
- Never attempt to extract KeyCover / PlayChain secrets or escalate privileges.
