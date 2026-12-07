# Network Studio 2.0 & Unified Rules Guide

MacOver shares a single rule parser and evaluator across PlayTools (in-process) and the host MITM proxy (`builtInMITM`).

## 1. Unified Text Rule Syntax (`blockedURLPatterns`)

- **Block**: `||ads.example.com^`, `DOMAIN-SUFFIX,tracker.net,BLOCK`, `DOMAIN-KEYWORD,telemetry,MOCK-200`, `URL-REGEX,^https://.*/collect,FAIL`
- **Allow**: `@@||api.example.com^`, `DOMAIN-SUFFIX,auth.example.com,ALLOW`
- **MITM Scope**: `DOMAIN-SUFFIX,api.example.com,MITM` (decrypt) or `DOMAIN-SUFFIX,pinned.example.com,NO-MITM` (tunnel bypass)
- **Disable without deleting**: prefix with `#!OFF `
- Test evaluation before changing live traffic with `macover_network_rules(op: "test", bundleID: ..., url: "https://...", method: "GET")`.

## 2. Structured Rewrite Rules (`rewrites_get` / `rewrites_add` / `rewrites_remove` / `rewrites_set`)

Each `NetworkRewriteRule` has `{ id, name, enabled, matcher: { urlPattern, methods, statusCodes }, action }`:

- `mockResponse`: `{ "mockResponse": { "statusCode": 200, "headers": { "Content-Type": "application/json" }, "body": "{\"ok\":true}", "bodyIsBase64": false, "delayMs": 0 } }`
- `modifyHeaders`: `{ "modifyHeaders": { "phase": "request"|"response", "set": { ... }, "remove": [ ... ] } }`
- `jsonPatchBody`: `{ "jsonPatchBody": { "phase": "response", "operations": [{ "op": "set"|"remove", "path": "data.flags.vip", "valueJSON": "true" }] } }`
- `replaceBody`: `{ "replaceBody": { "phase": "response", "find": "...", "replace": "...", "isRegex": false } }`
- `redirect`: `{ "redirect": { "targetURL": "https://...", "statusCode": 302 } }`
- `mapRemote`: `{ "mapRemote": { "targetScheme": "https", "targetHost": "staging-api.example.com", "targetPort": 443, "targetPathPrefix": "/v2" } }`
- `delay`: `{ "delay": { "milliseconds": 500 } }`
- `fault`: `{ "fault": { "kind": { "dropConnection": {} } } }` or `{ "httpStatus": { "_0": 503 } }`

Changes saved through `macover_network_rules` push live into running `builtInMITM` servers immediately without app restart.

## 3. Capture Inspection, Replay, HAR & WebSocket Frames

- **Filter**: `macover_network(op: "list", bundleID: ..., rewrittenOnly: true, limit: 30)`
- **Deep inspection**: `macover_network(op: "detail", id: ...)` returns `queryParams`, `matchedRule`, `appliedMutations`, and original vs final headers.
- **Replay & Edit-and-Resend**: `macover_network(op: "replay", id: ..., overrides: { "method": "POST", "setHeaders": { "X-Debug": "1" }, "body": "{}" })`
- **Export**: `macover_network(op: "curl", id: ...)` and `macover_network(op: "export_har", exportPath: "~/Downloads/MacOver Exports/session.har")` (paths outside `~/Downloads/MacOver Exports/` are rejected).
- **WebSockets**: `macover_network(op: "ws_frames", id: ..., limit: 50)` returns passively tapped RFC 6455 frames.
- **Metrics**: `macover_network(op: "stats")` returns connection, block, rewrite, mock, redirect, replay, WS frame counters, and top hosts.
