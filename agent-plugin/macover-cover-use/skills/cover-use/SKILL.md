---
name: cover-use
description: Control and troubleshoot iOS apps running inside MacOver via MCP. Use when inspecting MacOver app state, automating Catalyst iOS UI with low token cost, debugging compatibility or MITM traffic, or authoring .playmap keymaps.
---

# cover-use Operational Guide

Follow a **three-tier perception and control hierarchy** to minimize token usage and anti-cheat exposure:

## 1. Three-Tier Routing Strategy

1. **Tier 0 — Host `AXUIElement` (`source: "auto"` / `"ax"`, Zero Injection — Always First)**:
   - Call `macover_apps(op: "list")` first to check `axReady`, running `pid`, and `bridgeReady`.
   - Prefer `macover_ui_snapshot(bundleID: ...)` with default pruning (`interactiveOnly: true`, `viewportOnly: true`, `bounds: "none"`, `maxNodes: 80`).
   - Execute semantic UI actions (`press`, `set_value`, `input`, `scroll_to`, `menu`, `increment`, `decrement`) as well as host keyboard shortcuts & clipboard ops (`key`, `shortcut`, `clipboard`) via `macover_act`.
2. **Tier 1 — Opt-In `CoverUseBridge.dylib` (`bridge: true`)**:
   - Only launch/restart with `bridge: true` when:
     - Accessibility permission is not granted (`axReady: false`),
     - You need physical touch gestures (`tap`, `long_press`, `swipe`, `drag`, `pinch`), or
     - You need an occluded/background UIKit window capture.
3. **Tier 2 — Visual Fallback (`macover_screenshot`)**:
   - Only capture screenshots when `canvas=1` (`MTKView` / Metal game surface with zero AX nodes), icons lack labels, or visual verification is required.
   - Prefer `clipRef` or `clipNorm` with default `maxDim: 768` and `format: "jpeg"` to save context tokens.

## 2. Token-Minimal Interaction Loop

- Batch deterministic sequences (clear + type + submit, or shortcuts) into a single `macover_act(steps: [...], settleMs: 250, observe: "diff")` call.
- Wait for UI or API milestones inside the MacOver host with `macover_wait` (`textAppears`, `textDisappears`, `refExists`, `uiStable`, `networkMatch`, `appReady`) instead of polling with repeated snapshots.
- Narrow large trees with `scopeRef`, `query`, `roles`, or request `bounds: "center"` only when coordinate math is needed.
- On `STALE_REF`, match against the returned candidate lines instead of re-fetching full unfiltered trees.

## 3. Network Studio 2.0 & Unified Diagnostics

- Pair UI actions with `macover_network(op: "list", rewrittenOnly: ...)` and `macover_network(op: "detail", id: ..., jsonPath: ...)`.
- Replay requests with overrides (`replay`), export cURL (`curl`) or HAR (`export_har`), inspect WebSocket frames (`ws_frames`), and read host/counter summaries (`stats`).
- Manage unified `BLOCK`/`ALLOW`/`MITM`/`NO-MITM` rules (`add`, `remove`, `set`), structured rewrites (`rewrites_get`, `rewrites_add`, `rewrites_remove`, `rewrites_set`), and dry-run evaluation (`test`) via `macover_network_rules`.
- Sensitive headers (`Authorization`, `Cookie`, API keys), URL query secrets, HAR exports, WebSocket frames, and request/response bodies stay redacted unless explicitly unlocked in Settings -> MCP.
- Use `macover_diagnostics(sections: ["compat_report"])` for synthesized one-shot triage (Shield probes, telemetry/Jetsam pressure, MITM TLS errors, crashes, Safe Mode breadcrumb, and actionable recommendations), alongside granular sections (`runtime`, `macho`, `safemode`, `logs`, `crash`, `telemetry`, `shield`, `storage`).
- See [network-studio-debugging.md](references/network-studio-debugging.md), [compatibility-debugging.md](references/compatibility-debugging.md), and [keymap-authoring.md](references/keymap-authoring.md).

## 4. Human-in-the-Loop Safety Boundaries

- **Pause and ask the user to take over manually** for payments/IAP purchases, password/credential entry, 2FA/OTP codes, CAPTCHAs, or destructive account actions.
- Never attempt to extract KeyCover / PlayChain secrets or escalate privileges.
