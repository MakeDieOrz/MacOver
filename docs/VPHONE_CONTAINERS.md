# Dual-Engine Runtime & vphone Containers (`MacOver 1.2`)

[English README](../README.md) · [简体中文 README](../README.zh-CN.md) · [日本語 README](../README.ja.md)

Starting in **MacOver 1.2**, MacOver pairs its native **Mac Catalyst + `PlayTools`** runtime with an optional hardware-virtualized **iOS Container Engine (`MacOverVPhone`)** powered by an external `VPhone.bundle` / `vphone-launchpad` toolchain on Apple Silicon Macs running **macOS 26.0 Tahoe or newer**.

---

## Dual-Engine Overview

| Capability | Native Engine (`Mac Catalyst + PlayTools`) | Container Engine (`MacOverVPhone + VPhone.bundle`) |
| --- | --- | --- |
| **Execution Model** | Runs decrypted ARM64 iOS binaries natively on macOS via Mac Catalyst + `PlayTools` injection | Boots full iOS virtual machines via Apple `Virtualization.framework` (`vphone-cli` / `vphone-vm`) |
| **Host Requirements** | Standard Apple Silicon Mac (macOS 26+) | Physical Apple Silicon Mac + external `VPhone.bundle` + Research Guests / debug policy |
| **Multi-Instance Isolation** | Single system container per `CFBundleIdentifier` | Shared primary container or dedicated per-app isolated VM container (`APFS` cloning) |
| **Runtime Hardening** | Deep in-process hardening (`PTDyldVirtualizer`, `PTFSVirtualizer`, `PTSystemSpoofer`, `PTSvcInterceptor`) | Full iOS framework fidelity (`vphoned` guest agent + system environment patches) |

> **Coexistence with Anti-Injection Apps**: vphone guest environments rely on `launchdhook-vphone.dylib` injecting `DYLD_INSERT_LIBRARIES=/usr/lib/SystemHook-vphone.dylib` (and helper patches such as `VPSignInFix`) to adapt real iOS firmware inside a VM. Apps with strict runtime injection checks (for example, enterprise financial apps checking `getenv("DYLD_INSERT_LIBRARIES")`) may flag the container environment as modified; use the Native runtime or physical hardware for those apps.

---

## Host Prerequisites & Preflight Inspector

MacOver 1.2 retires legacy PlaySign / `nvram boot-args` host mutation in favor of the read-only **Dual-Engine Runtime Preflight Inspector** (`MCHostPreflightView`).

### 1. External `VPhone.bundle` Discovery

MacOver never modifies host SIP, boot-args, or AMFI state and does not bundle private firmware images. It locates an external `VPhone.bundle` in priority order:

1. `MACOVER_VPHONE_BUNDLE` environment override
2. Explicitly selected bundle persisted under MacOver runtime storage
3. MacOver-managed bundles directory (`~/Library/Containers/app.makedie.MacOver/VPhoneRuntime/bundles`)
4. `vphone-launchpad` bundle locations (`~/Library/Application Support/vphone-launchpad/bundles` and `/Library/Application Support/vphone-launchpad/Bundles`)
5. Standard `/Applications` and `PATH` locations (`vphone-cli` / `VPhone.bundle`)

MacOver verifies `vphone-cli` with SHA-256 and checks that the active bundle and runtime storage reside on the same APFS volume for copy-on-write cloning.

### 2. Recovery OS Commands (Read-Only Guidance)

Booting research iOS guests via `Virtualization.framework` requires Apple's documented Recovery OS policies on a **physical** Apple Silicon Mac (nested VMs are not supported):

```sh
csrutil enable --without debug
csrutil allow-research-guests enable
```

You can inspect live preflight status (`Apple Silicon`, `Research Guests`, `AMFI Policy`, `VPhone.bundle`, runtime root) in **Settings -> Runtime**, the **Rail footer capsule**, or the **Containers** module.

---

## Unified App Library & Container Workflow

- **Adaptive Import Actions**: When no `VPhone.bundle` is detected, MacOver keeps container install prompts hidden and preserves a clean Native-only library experience. Once `VPhone.bundle` is configured, both **Install Native** and **Install to Container** actions become available.
- **Shared or Dedicated Placement**: Choose between installing into a reusable shared primary container or provisioning a dedicated isolated container per app (`MCContainerInstallPlacement`).
- **Side-by-Side Library Display**: Native and container apps share the unified Card Grid (`StudioAppCard` / `StudioContainerAppCard`) and Telemetry Table (`StudioTelemetryTable`) with `Native` / `Container` scope filters and a `Runtime` column—even when the same `CFBundleIdentifier` is installed in both runtimes.
- **Host-Side IPA Optimization (`MCIPASliceNormalizer`)**: Multi-architecture Fat binaries are thinned to 64-bit `arm64` on the host before streaming upload, nested 32-bit WatchKit sub-bundles are stripped, and Simulator-only IPAs are rejected up front.
- **Interactive GUI App Launch**: Launching a container app automatically boots or switches the container into `.gui` mode with `--unlock-at-startup on`, skips pending Setup Assistant (`setup.status` / `setup.skip`), unlocks the guest screen (`screen.unlock` with `vphone.sock` hardware `home` fallback), sets iOS Auto-Lock to Never (`display.auto_lock.set {seconds: 0}`), verifies foreground focus via `apps.foreground`, and activates the `vphone-vm` window on macOS.
- **Graceful Lifecycle Shutdown**: Quitting `MacOver.app` cleanly stops active containers (`stopContainersOnQuit`, enabled by default in **Settings -> Runtime**). You can also monitor or stop all containers from the **Menu Bar** extra, and stopping an app installed in a dedicated container stops its backing VM.

---

## Bundled `macover` CLI

`MacOver.app` embeds the `macover-cli` binary at:

```sh
/Applications/MacOver.app/Contents/MacOS/macover-cli
```

Optionally install via Homebrew Cask (`brew install --cask MakeDieOrz/tap/macover`, which exposes `macover` on `PATH` automatically), link it from **Settings -> Runtime** / **Containers -> Toolchain**, or invoke it directly via MCP (`macover_cli`) alongside the symlinked `cover-use` skill (`/Applications/MacOver.app/Contents/Resources/Skills/cover-use`):

```sh
sudo ln -sf "/Applications/MacOver.app/Contents/MacOS/macover-cli" /usr/local/bin/macover
```

### Command Reference (`--format table|json`)

```sh
# Host & bundle toolchain
macover host preflight
macover bundle ls|use|verify

# Image & Coverfile management
macover image ls|pull|tag|save|load|rm|prune
macover build -t <name:tag> [-f Coverfile] [--no-cache] <context-dir>

# Container lifecycle & inspection
macover run [-d|--gui] [--rm] [--name <n>] [--cpu N] [--memory MB] [--disk GB] [--isolated-keys] [--ipa <path>] <image>
macover create|start|stop|pause|unpause|rm|ps|inspect
macover commit <container> <new-image:tag>
macover checkpoint create|ls|restore|rm <container> [snapshot]

# Guest execution, files, logs & apps
macover exec <container> -- <cmd...>
macover cp <local> <container>:<guest-path> | <container>:<guest-path> <local>
macover logs [--crashes] [--seconds N] <container>
macover app ls|refresh|install|launch|stop|uninstall <container> [arg]
```

---

## `Coverfile` Reference

`MCCoverfileParser` and `MCCoverfileBuilder` support reproducible layered container images with cached steps from a declarative `Coverfile`:

| Instruction | Arguments | Description |
| --- | --- | --- |
| `FROM` | `<image[:tag]>` | Base image or pull spec (for example `ios:base` or `default`) |
| `DEVICE` | `<model>` | Target virtual device identifier (for example `iPhone17,3`) |
| `RESOURCES` | `cpu=<n> memory=<mb> disk=<gb>` | Default vCPU, RAM (MB), and disk (GB) allocation |
| `CA_TRUST` | `<relative-cert-path>` | Install a custom root certificate from build context |
| `IPA` | `<relative-ipa-path>` | Pre-install an IPA from build context (normalized via `MCIPASliceNormalizer`) |
| `COPY` | `<src> <guest-dst>` | Copy a file from build context into guest storage |
| `SETTING` | `<domain> <key> <value>` | Configure a guest defaults preference |
| `RUN` | `<shell-command>` | Execute a guest command via `vphoned` / `vphone.sock` |
| `LABEL` | `<k=v ...>` | Attach metadata labels to the output image |
| `ENTRYPOINT_APP` | `<bundle-id>` | Default guest bundle identifier for `macover run` |

Example `Coverfile`:

```dockerfile
FROM ios:base
DEVICE iPhone17,3
RESOURCES cpu=6 memory=6144 disk=64
CA_TRUST certs/proxy-ca.pem
IPA ./artifacts/MyApp.ipa
LABEL env=staging owner=qa
ENTRYPOINT_APP com.example.myapp
```
