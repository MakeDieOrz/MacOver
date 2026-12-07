# `vphone` Containers & `macover` CLI Reference

MacOver ships an integrated container runtime CLI (`macover`) for creating, scripting, snapshotting, and automating isolated iOS `vphone` VMs. You can invoke it either through the **`macover_cli` MCP tool** (available even when `MacOver.app` is closed) or directly in a shell.

## 1. Invoking the CLI

### Option A: Via MCP (`macover_cli`)
- Call `macover_cli(args: ["ps", "-a"])` — `format: "json"` is applied automatically unless `--format` or `format: "table"` is specified.
- Parsed JSON output is returned under `data` (`{ "exitCode": 0, "data": ... }`); plain-text outputs (like `logs` or `--version`) return `stdout`.
- When `MacOver.app` is running, mutating CLI commands automatically reload the Studio Runtime view snapshots.

### Option B: Direct Shell Execution
Resolve the binary in order:
1. `macover` on `PATH` (`/opt/homebrew/bin/macover` or `/usr/local/bin/macover` via Homebrew Cask `MakeDieOrz/tap/macover` or Runtime CLI setup).
2. `/Applications/MacOver.app/Contents/MacOS/macover-cli` (direct bundled fallback).

Pass `--format json` when parsing results from scripts or agents:
```bash
CLI="$(command -v macover || echo /Applications/MacOver.app/Contents/MacOS/macover-cli)"
"$CLI" --format json ps -a
```

## 2. Command Cheat Sheet

| Category | Command | Purpose |
| :--- | :--- | :--- |
| Host & Toolchain | `host preflight` | Verify Apple Silicon, Research Guests, AMFI policy, `VPhone.bundle`, APFS root |
| | `bundle ls` / `bundle use <path-or-ver>` / `bundle verify [path]` | List, select, or verify `VPhone.bundle` toolchains |
| Images & Build | `image ls` (`images`) | List local base & committed images |
| | `image pull <spec> [--tag <name:tag>] [--device <model>]` | Prepare base VM image |
| | `image tag <src> <dst>` | Tag an image |
| | `image save <image> -o <file.tzst> [--max]` / `image load -i <archive.tzst> [-t <name:tag>]` | Export / import compressed image archive |
| | `build -t <name:tag> [-f Coverfile] [--no-cache] <context-dir>` | Build reproducible image from a `Coverfile` |
| | `image rm [-f] <image...>` / `image prune` *(confirm)* | Remove unused or dangling images |
| Containers | `ps [-a]` / `inspect <container>` | List containers or inspect full container JSON |
| | `run [-d\|--gui] [--rm] [--name <n>] [--cpu N] [--memory MB] [--disk GB] [--isolated-keys] [--ipa <path>] <image>` | Create, start, optionally install/launch IPA |
| | `create [flags] <image>` | Create a stopped container |
| | `start [--headless\|--gui] <container>` | Boot an existing container |
| | `stop <container>` / `pause <container>` / `unpause <container>` | Change container run state |
| | `commit <container> <new-image:tag>` | Snapshot container into a new reusable image |
| | `rm [-f] <container...>` *(confirm)* | Delete container and VM state |
| Checkpoints | `checkpoint ls <container>` / `checkpoint create <container> <snapshot>` | List or create APFS VM snapshots |
| | `checkpoint restore <container> <snapshot>` / `checkpoint rm <container> <snapshot>` *(confirm)* | Revert or delete VM snapshots |
| Guest Apps | `app ls <container>` / `app refresh <container>` | List or refresh installed guest iOS apps |
| | `app install <container> <local.ipa>` | Install IPA into a running container |
| | `app launch <container> <bundleID>` / `app stop <container> <bundleID>` | Launch or terminate a guest app |
| | `app uninstall <container> <bundleID>` *(confirm)* | Remove a guest app from the container |
| Files, Logs, Exec | `logs [--crashes] [--seconds N] <container>` | Stream recent syslog lines or guest crash logs |
| | `cp <local> <container>:<guest-path>` \| `<container>:<guest-path> <local>` | Copy files to/from guest |
| | `exec <container> -- <cmd...>` *(confirm)* | Execute a command inside the guest via `vphoned` |

## 3. Combining CLI Lifecycle with Unified UI Automation

1. Use `macover_cli` to inspect or prepare the container environment (`host preflight`, `ps -a`, `start`, `app install <ctr> app.ipa`, `checkpoint create <ctr> clean`).
2. Call `macover_apps(op: "list")` to see running Native and `container` apps with their `containerID`.
3. Target UI tools unambiguously with `"<bundleID>@<containerID>"` (or `containerID` on `macover_apps`) across `macover_ui_snapshot`, `macover_act`, `macover_wait`, `macover_screenshot`, and `macover_diagnostics`.
4. Revert to a clean state between test runs via `macover_cli(args: ["checkpoint", "restore", "<ctr>", "clean"], confirmed: true)` after confirming with the user.

## 4. Safety & Confirmation Boundaries

- Inside `macover_cli`, destructive or guest-shell operations (`rm`, `image rm`, `image prune`, `checkpoint restore`, `checkpoint rm`, `app uninstall`, `exec`) are blocked unless `confirmed: true` is passed.
- Always confirm destructive container/snapshot/image deletion or arbitrary `exec` commands with the user first.
- Long-running image/build/boot/checkpoint operations automatically receive extended MCP timeouts (`300s`), whereas inspection calls use `120s`.
