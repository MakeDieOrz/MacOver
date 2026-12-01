# Authoring Custom Per-App MCP Extensions (`macover_ext`)

Custom per-app extensions condense repeatable multi-step UI or network workflows into named commands under `macover_ext`. Once saved, future runs execute in a single call with structured JSON output instead of multi-turn snapshot/diff loops.

## When to Create an Extension

Proactively propose creating or updating an extension command when:
- A user runs a repeatable multi-step workflow (daily check-in, claim rewards, status lookup, filter + export, quick toggle).
- Normal UI automation needs several round trips or visual inspection on non-standard / custom-drawn apps.
- Repeated read queries can be served faster from captured network responses.

## 4-Step Authoring Workflow

1. **Explore the live flow once**:
   - Inspect existing commands: `macover_ext(op: "get", bundleID: "<bundleID>")`.
   - Ensure the app is running: `macover_apps(op: "launch", bundleID: "<bundleID>")`.
   - Walk through the flow with `macover_ui_snapshot`, `macover_act`, `macover_wait`, or `macover_network`.
   - If screen elements have unlabelled icons, inspect once with `macover_screenshot(bundleID: "...", grid: true)` so you can read normalized `0...1` regions.

2. **Draft an abstract, engine-agnostic command**:
   - Follow the abstraction contract strictly:
     - **Targets**: specify semantic/spatial intent using `text`, `exact`, `role`, `near` + `side` (`left|right|above|below`), `area` (`top|bottom|left|right|center|top_left|top_right|bottom_left|bottom_right`), `region` (`{x, y, w, h}` in `0...1`), `asset` (`"icon.png"`), or fallback `point` (`{x, y}` in `0...1`).
     - **Do NOT store** transient refs (`r2e5`), raw pixel coordinates, or internal runtime/engine names.
     - **Dismiss transient modals**: set `"optional": true` on promo/announcement close steps.
     - **Use network steps where appropriate**: use `network_read` or `network_replay` when read queries map cleanly to captured API traffic.
     - **Safety gate**: set `"requiresConfirmation": true` on payments/IAP, account deletion, password/credential edits, or irreversible submissions.

3. **Capture icon assets (if needed) and validate**:
   - For unlabelled icon controls, save a tight cropped `.png` once:
     `macover_ext(op: "capture_asset", bundleID: "...", assetName: "claim_icon.png", region: { x: 0.85, y: 0.05, w: 0.08, h: 0.06 })`
   - Validate before saving:
     `macover_ext(op: "validate", manifest: <manifestObject>)`

4. **Save and live-verify**:
   - Save: `macover_ext(op: "put", bundleID: "...", manifest: <manifestObject>)`
   - Test end-to-end: `macover_ext(op: "run", bundleID: "...", command: "<name>", confirmed: true)` (only pass `confirmed: true` when the user already approved testing the command).

## Supported Step Actions (`do`)

- `tap` / `long_press`: requires `target` (`durationMs` optional for `long_press`).
- `input`: `text` (supports `{{param}}` interpolation), optional `target`, optional `clear` (default `true`).
- `swipe`: `direction` (`up|down|left|right`) OR normalized `from` & `to` `{x, y}`.
- `wait`: `until` (`{ text }`, `{ gone }`, `{ stableMs }`, or `{ network }`) or `target`, plus optional `timeoutMs`.
- `read`: requires `target`, stores text/value into `saveAs` (default `"result"`).
- `key`: `key`, optional `modifiers` (`["cmd", "shift", ...]`).
- `sleep`: `delayMs` (50–10000 ms).
- `network_read` / `network_replay`: requires `network` (`{ host, path, method, status, jsonPath, grep, overrides }`), stores result into `saveAs`.

## Non-Accessibility App Tips

MacOver automatically handles standard views, embedded web views, and custom-drawn game/canvas surfaces behind the scenes:
- Prefer `text` + `area` (or `near` + `side`) so recipes survive window resizes and minor UI layout shifts.
- Use `read` with `{ "near": "Coins", "side": "right" }` or `{ "region": ... }` to extract numeric values cleanly without passing screenshots back to the model.
- Use `capture_asset` for pure-icon buttons (`close.png`, `settings.png`) combined with an `area` hint to maximize speed and precision.

## Complete Examples

### Example 1: Non-AX Game Daily Rewards + Status Check
```json
{
  "schemaVersion": 1,
  "bundleID": "com.example.game",
  "displayName": "Sample Game",
  "summary": "Daily check-in and resource summary",
  "commands": [
    {
      "name": "daily_checkin",
      "title": "Daily Check-in",
      "description": "Dismisses splash banners if present, claims daily check-in, and reads energy balance.",
      "enabled": true,
      "requiresConfirmation": false,
      "steps": [
        { "do": "tap", "target": { "asset": "close_banner.png", "area": "top_right" }, "optional": true },
        { "do": "tap", "target": { "text": "Events", "area": "right" } },
        { "do": "wait", "until": { "text": "Claim" }, "timeoutMs": 6000 },
        { "do": "tap", "target": { "text": "Claim", "area": "bottom" } },
        { "do": "sleep", "delayMs": 500 },
        { "do": "read", "target": { "near": "Energy", "side": "right" }, "saveAs": "energy" }
      ],
      "output": {
        "fields": ["energy"],
        "summaryTemplate": "Daily check-in finished. Current energy: {{energy}}"
      }
    }
  ]
}
```

### Example 2: Search & Submit Form (with Confirmation Gate)
```json
{
  "schemaVersion": 1,
  "bundleID": "com.example.app",
  "displayName": "Sample App",
  "commands": [
    {
      "name": "send_note",
      "title": "Send Quick Note",
      "description": "Opens composer, enters message text, and submits.",
      "enabled": true,
      "requiresConfirmation": true,
      "params": [
        { "name": "message", "type": "string", "description": "Note text to post", "required": true }
      ],
      "steps": [
        { "do": "tap", "target": { "text": "Compose", "area": "bottom_right" } },
        { "do": "input", "target": { "role": "input" }, "text": "{{message}}", "clear": true },
        { "do": "tap", "target": { "text": "Send", "area": "top_right" } },
        { "do": "wait", "until": { "text": "Sent" }, "timeoutMs": 5000 }
      ]
    }
  ]
}
```
