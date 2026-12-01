# Compatibility Debugging with MacOver MCP

## Quick Diagnostic Matrix

1. **One-Shot Synthesis (`compat_report`)**:
   - Call `macover_diagnostics(bundleID: ..., sections: ["compat_report"])` first.
   - It combines Safe Mode state, Shield probe intensity & top queried domains, telemetry/Jetsam pressure, MITM error counts, recent crash count/category, and deterministic `recommendations`.
2. **Startup Crash (< 3s) & Safe Mode**:
   - Query `macover_diagnostics(bundleID: ..., sections: ["safemode", "crash", "logs"])`.
   - Reproduce cleanly with `macover_apps(op: "restart", bundleID: ..., safeMode: true)` vs normal `safeMode: false`.
3. **Environment Detection / Anti-Cheat Suspicions**:
   - Inspect `shield` & `telemetry` sections (`svcTrapsPerSec`, `topSvc`, `topSysctl`, `domains`) alongside `strictEmulationMode`, `reportedIOSVersion`, and `interceptInlineSyscalls`.
   - Patch via `macover_settings(op: "patch", bundleID: ..., patch: {...})` and check `restartRequiredChanges` before restarting.
   - Use `debugTrace: true` on `launch`/`restart` only during active diagnosis so `PLAYTOOLS_DEBUG_LOG=1` output is captured.
4. **Network & Certificate Pinning Issues**:
   - Inspect failures via `macover_network(op: "list", host: ..., disposition: "error")` or `op: "stats"`.
   - Use unified rule syntax in `macover_network_rules`:
     - Decrypt a pinned/non-wildcard host: `DOMAIN-SUFFIX,api.example.com,MITM`
     - Bypass interception for certificate-pinned auth/CDN hosts: `DOMAIN-SUFFIX,pinning.example.com,NO-MITM`
   - Dry-run how any URL is routed with `macover_network_rules(op: "test", bundleID: ..., url: ..., method: "GET")`.
   - Verify app Sandboxed Mach-O & `PlayTools.framework` integrity via `macover_diagnostics(sections: ["macho", "runtime"])`.
