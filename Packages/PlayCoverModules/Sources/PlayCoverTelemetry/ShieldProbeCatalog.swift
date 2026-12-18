import Foundation

public enum ShieldProbeCatalog {
    public struct ProbeDefinition: Sendable {
        public let id: Int
        public let domainID: Int
        public let name: String
        public let isSecurityProbe: Bool
    }

    public struct DomainDefinition: Sendable {
        public let id: Int
        public let code: String
    }

    public static let domains: [DomainDefinition] = [
        DomainDefinition(id: 0, code: "SYSCTL"),
        DomainDefinition(id: 1, code: "MIG_MACHVM"),
        DomainDefinition(id: 2, code: "IOKIT_MG"),
        DomainDefinition(id: 3, code: "DYLD_OBJC"),
        DomainDefinition(id: 4, code: "FS_PROC"),
        DomainDefinition(id: 5, code: "SVC_INLINE"),
        DomainDefinition(id: 6, code: "METAL_DISPLAY"),
        DomainDefinition(id: 7, code: "WEBKIT_JSC"),
        DomainDefinition(id: 8, code: "ENTITLEMENTS_CS"),
        DomainDefinition(id: 9, code: "NETWORK_CLOAK"),
        DomainDefinition(id: 10, code: "SENSORS_INPUT")
    ]

    public static let probes: [ProbeDefinition] = [
        ProbeDefinition(id: 0, domainID: 0, name: "sysctl_hw_cpu_spoofed", isSecurityProbe: false),
        ProbeDefinition(id: 1, domainID: 0, name: "sysctl_macos_vm_kern_cloaked", isSecurityProbe: true),
        ProbeDefinition(id: 2, domainID: 0, name: "sysctl_p_traced_stripped", isSecurityProbe: true),
        ProbeDefinition(id: 3, domainID: 1, name: "mig_task_vm_jetsam_spoofed", isSecurityProbe: false),
        ProbeDefinition(id: 4, domainID: 1, name: "mach_vm_region_cloaked", isSecurityProbe: true),
        ProbeDefinition(id: 5, domainID: 1, name: "libc_syscall_indirect", isSecurityProbe: true),
        ProbeDefinition(id: 6, domainID: 1, name: "anti_debug_ptrace_exc_ports", isSecurityProbe: true),
        ProbeDefinition(id: 7, domainID: 2, name: "ioreg_key_spoofed", isSecurityProbe: false),
        ProbeDefinition(id: 8, domainID: 2, name: "ioreg_mac_key_blocked", isSecurityProbe: true),
        ProbeDefinition(id: 9, domainID: 2, name: "mobilegestalt_spoofed", isSecurityProbe: false),
        ProbeDefinition(id: 10, domainID: 3, name: "dyld_image_cloaked", isSecurityProbe: true),
        ProbeDefinition(id: 11, domainID: 3, name: "dlopen_dlsym_filtered", isSecurityProbe: true),
        ProbeDefinition(id: 12, domainID: 3, name: "objc_introspection_cloaked", isSecurityProbe: true),
        ProbeDefinition(id: 13, domainID: 3, name: "processinfo_thermal_spoofed", isSecurityProbe: false),
        ProbeDefinition(id: 14, domainID: 4, name: "fs_container_redirected", isSecurityProbe: false),
        ProbeDefinition(id: 15, domainID: 4, name: "fs_jailbreak_host_blocked", isSecurityProbe: true),
        ProbeDefinition(id: 16, domainID: 4, name: "proc_pidinfo_cloaked", isSecurityProbe: true),
        ProbeDefinition(id: 17, domainID: 4, name: "statfs_gid_sanitized", isSecurityProbe: true),
        ProbeDefinition(id: 18, domainID: 5, name: "svc_sites_patched_gauge", isSecurityProbe: false),
        ProbeDefinition(id: 19, domainID: 5, name: "svc_trampoline_hits", isSecurityProbe: true),
        ProbeDefinition(id: 20, domainID: 5, name: "svc_exception_fallbacks", isSecurityProbe: true),
        ProbeDefinition(id: 21, domainID: 6, name: "metal_gpu_spoofed", isSecurityProbe: false),
        ProbeDefinition(id: 22, domainID: 6, name: "display_scale_virtualized", isSecurityProbe: false),
        ProbeDefinition(id: 23, domainID: 6, name: "desktop_font_filtered", isSecurityProbe: true),
        ProbeDefinition(id: 24, domainID: 7, name: "wk_ua_spoofed", isSecurityProbe: false),
        ProbeDefinition(id: 25, domainID: 7, name: "wk_vfile_served", isSecurityProbe: false),
        ProbeDefinition(id: 26, domainID: 7, name: "wk_sandbox_blocked", isSecurityProbe: true),
        ProbeDefinition(id: 27, domainID: 8, name: "csops_flags_spoofed", isSecurityProbe: true),
        ProbeDefinition(id: 28, domainID: 8, name: "sectask_entitlement_cloaked", isSecurityProbe: true),
        ProbeDefinition(id: 29, domainID: 8, name: "mobileprovision_spoofed", isSecurityProbe: false),
        ProbeDefinition(id: 30, domainID: 9, name: "cfnetwork_proxy_cloaked", isSecurityProbe: true),
        ProbeDefinition(id: 31, domainID: 9, name: "ifaddrs_utun_cloaked", isSecurityProbe: true),
        ProbeDefinition(id: 32, domainID: 9, name: "inproc_net_rule_hits", isSecurityProbe: false),
        ProbeDefinition(id: 33, domainID: 10, name: "coremotion_synthesized", isSecurityProbe: false),
        ProbeDefinition(id: 34, domainID: 10, name: "audio_route_spoofed", isSecurityProbe: false),
        ProbeDefinition(id: 35, domainID: 10, name: "gc_mouse_kbd_cloaked", isSecurityProbe: true)
    ]

    /// Matches the exact order of `s_sysctl_mibs[0..84]` + `kExtraSysctlNames[85..94]`
    /// in `PlayTools/PlayTools/Subsystems/PTSystemSpooferSysctl.m`.
    public static let sysctlNames: [String] = [
        "hw.targettype",
        "hw.jetsam_properties_product_type",
        "machdep.cpu.brand_string",
        "machdep.cpu.core_count",
        "machdep.cpu.cores_per_package",
        "machdep.cpu.thread_count",
        "machdep.cpu.logical_per_package",
        "machdep.cpu.vendor",
        "hw.activecpu",
        "hw.physicalcpu",
        "hw.physicalcpu_max",
        "hw.logicalcpu",
        "hw.logicalcpu_max",
        "hw.memsize_usable",
        "hw.cpufamily",
        "hw.cputype",
        "hw.cpusubtype",
        "hw.cpusubfamily",
        "hw.nperflevels",
        "hw.perflevel0.physicalcpu",
        "hw.perflevel0.physicalcpu_max",
        "hw.perflevel0.logicalcpu",
        "hw.perflevel0.logicalcpu_max",
        "hw.perflevel0.cpusperl2",
        "hw.perflevel0.l1icachesize",
        "hw.perflevel0.l1dcachesize",
        "hw.perflevel0.l2cachesize",
        "hw.perflevel0.name",
        "hw.perflevel1.physicalcpu",
        "hw.perflevel1.physicalcpu_max",
        "hw.perflevel1.logicalcpu",
        "hw.perflevel1.logicalcpu_max",
        "hw.perflevel1.cpusperl2",
        "hw.perflevel1.l1icachesize",
        "hw.perflevel1.l1dcachesize",
        "hw.perflevel1.l2cachesize",
        "hw.perflevel1.name",
        "hw.l1icachesize",
        "hw.l1dcachesize",
        "hw.l2cachesize",
        "hw.cacheconfig",
        "hw.cachesize",
        "hw.packages",
        "hw.use_kernelmanagerd",
        "hw.features.allows_security_research",
        "hw.ephemeral_storage",
        "hw.use_recovery_securityd",
        "vm.swapusage",
        "vm.swapfileprefix",
        "vm.swap_enabled",
        "vm.darkwake_mode",
        "vm.compressor_mode",
        "vm.compressor.mode",
        "vm.compressor.config.swap_present",
        "vm.compressor.config.swap_active",
        "kern.iossupportversion",
        "kern.osproductversion",
        "kern.coredump",
        "kern.corefile",
        "kern.bootargs",
        "kern.wakereason",
        "kern.hibernatefile",
        "kern.hibernatewakenotification",
        "kern.hibernatemode",
        "kern.hibernatestatistics",
        "kern.hibernategraphicsready",
        "kern.hibernatelockscreenready",
        "kern.hibernatehidready",
        "kern.hibernatecount",
        "kern.hibernatepreview",
        "kern.osproductversioncompat",
        "kern.osvariant_status",
        "kern.osbuildconfig",
        "kern.hv_support",
        "kern.hv_vmm_present",
        "kern.singleuser",
        "kern.safeboot",
        "kern.willshutdown",
        "kern.waketime",
        "kern.sleeptime",
        "kern.secure_kernel",
        "security.mac.amfi.developer_mode_status",
        "sysctl.proc_translated",
        "sysctl.proc_native",
        "sysctl.proc_cputype",
        "hw.machine",
        "hw.memsize",
        "hw.model",
        "hw.product",
        "hw.target",
        "hw.ncpu",
        "kern.ostype",
        "kern.osrelease",
        "kern.osversion",
        "kern.version"
    ]

    public static func sysctlName(for slot: UInt32) -> String {
        let idx = Int(slot)
        if idx >= 0 && idx < sysctlNames.count {
            return sysctlNames[idx]
        }
        return "sysctl#\(slot)"
    }

    public static func syscallName(for number: UInt32) -> String {
        switch number {
        case 3: return "read"
        case 4: return "write"
        case 5: return "open"
        case 6: return "close"
        case 18: return "getfsstat"
        case 20: return "getpid"
        case 24: return "getuid"
        case 26: return "ptrace"
        case 27: return "mach_msg_trap"
        case 31: return "mach_msg_trap"
        case 32: return "mach_msg_overwrite_trap"
        case 47: return "mach_msg2_trap"
        case 58: return "readlink"
        case 73: return "munmap"
        case 92: return "fcntl"
        case 116: return "gettimeofday"
        case 169: return "csops"
        case 170: return "csops_audittoken"
        case 188: return "stat"
        case 189: return "fstat"
        case 190: return "lstat"
        case 197: return "mmap"
        case 202: return "sysctl"
        case 220: return "getattrlist"
        case 274: return "sysctlbyname"
        case 336: return "proc_info"
        case 338: return "stat64"
        case 339: return "fstat64"
        case 340: return "lstat64"
        case 344: return "getdirentries64"
        case 345: return "statfs64"
        case 372: return "thread_selfid"
        case 398: return "open_nocancel"
        case 429: return "fstatat64"
        case 463: return "openat"
        default: return "svc#\(number)"
        }
    }

    private static func saturatingAdd(_ lhs: UInt64, _ rhs: UInt64) -> UInt64 {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? UInt64.max : sum
    }

    public static func summarizeDomains(
        probes: [UInt64],
        previousProbes: [UInt64]?,
        elapsedSeconds: Double
    ) -> (domains: [ShieldDomainSummary], totalHits: UInt64, securityPerSec: Double, intensity: ProbeIntensityBand) {
        var routineByDomain = [UInt64](repeating: 0, count: domains.count)
        var securityByDomain = [UInt64](repeating: 0, count: domains.count)
        var deltaByDomain = [UInt64](repeating: 0, count: domains.count)
        var securityDeltaTotal: UInt64 = 0
        let safeElapsed = max(0.25, elapsedSeconds)

        for def in Self.probes {
            guard def.id < probes.count, def.domainID < domains.count else { continue }
            let val = probes[def.id]
            // Probe 18 is a gauge (patched site count), not a cumulative hit counter.
            if def.id == 18 {
                routineByDomain[def.domainID] = saturatingAdd(routineByDomain[def.domainID], val)
                continue
            }
            if def.isSecurityProbe {
                securityByDomain[def.domainID] = saturatingAdd(securityByDomain[def.domainID], val)
            } else {
                routineByDomain[def.domainID] = saturatingAdd(routineByDomain[def.domainID], val)
            }
            if let prev = previousProbes, def.id < prev.count, val >= prev[def.id] {
                let d = val - prev[def.id]
                deltaByDomain[def.domainID] = saturatingAdd(deltaByDomain[def.domainID], d)
                if def.isSecurityProbe {
                    securityDeltaTotal = saturatingAdd(securityDeltaTotal, d)
                }
            }
        }

        let secPerSec = Double(securityDeltaTotal) / safeElapsed
        let hasSecurityHits = securityByDomain.contains { $0 > 0 }
        let intensity: ProbeIntensityBand
        if secPerSec >= 25.0 {
            intensity = .activeAntiCheat
        } else if secPerSec >= 1.0 || hasSecurityHits {
            intensity = .standardSDK
        } else {
            intensity = .quiet
        }

        var grandTotal: UInt64 = 0
        var summaries: [ShieldDomainSummary] = []
        summaries.reserveCapacity(domains.count)
        for dom in domains {
            let r = routineByDomain[dom.id]
            let s = securityByDomain[dom.id]
            let t = saturatingAdd(r, s)
            grandTotal = saturatingAdd(grandTotal, t)
            summaries.append(ShieldDomainSummary(
                domainID: dom.id,
                code: dom.code,
                routineHits: r,
                securityHits: s,
                totalHits: t,
                deltaPerSec: Double(deltaByDomain[dom.id]) / safeElapsed
            ))
        }
        return (summaries, grandTotal, secPerSec, intensity)
    }
}
