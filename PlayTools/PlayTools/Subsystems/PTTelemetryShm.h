//
//  PTTelemetryShm.h
//  PlayTools
//
//  Stealth lock-free MAP_SHARED Seqlock telemetry & 64-probe shield counters.
//  Pure C with hidden visibility only; zero ObjC classes or exported symbols.
//

#ifndef PTTelemetryShm_h
#define PTTelemetryShm_h

#include <stdatomic.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define PT_TELEMETRY_SHM_MAGIC 0x4D43544DU
#define PT_TELEMETRY_SHM_VERSION 1U
#define PT_TELEMETRY_SHM_SIZE 16384U
#define PT_SHIELD_PROBE_COUNT 64U
#define PT_SHIELD_SHARD_WAYS 4U
#define PT_TELEMETRY_TOP_HOT_SLOTS 8U
#define PT_TELEMETRY_EVENT_RING_SLOTS 32U
#define PT_TELEMETRY_NET_FLOW_SLOTS 48U
#define PT_TELEMETRY_SVC_TABLE_CAP 560U
#define PT_TELEMETRY_SYSCTL_TABLE_CAP 96U

#define PT_NET_FLOW_PROTO_HTTP 1U
#define PT_NET_FLOW_PROTO_HTTPS 2U
#define PT_NET_FLOW_PROTO_WS 3U
#define PT_NET_FLOW_PROTO_WSS 4U
#define PT_NET_FLOW_PROTO_TCP 5U
#define PT_NET_FLOW_PROTO_UDP 6U
#define PT_NET_FLOW_PROTO_QUIC 7U

#define PT_NET_FLOW_DISP_DIRECT 0U
#define PT_NET_FLOW_DISP_BLOCKED 1U
#define PT_NET_FLOW_DISP_MOCK200 2U
#define PT_NET_FLOW_DISP_ERROR 3U

#define PT_NET_FLOW_METHOD_CONNECT 0U
#define PT_NET_FLOW_METHOD_GET 1U
#define PT_NET_FLOW_METHOD_POST 2U
#define PT_NET_FLOW_METHOD_PUT 3U
#define PT_NET_FLOW_METHOD_DELETE 4U
#define PT_NET_FLOW_METHOD_HEAD 5U
#define PT_NET_FLOW_METHOD_PATCH 6U
#define PT_NET_FLOW_METHOD_OPTIONS 7U
#define PT_NET_FLOW_METHOD_UDP 8U

#define PT_NET_FLOW_SRC_URLSESSION 1U
#define PT_NET_FLOW_SRC_NWCONN 2U
#define PT_NET_FLOW_SRC_SOCKET 3U
#define PT_NET_FLOW_SRC_DNS 4U

#define PT_TELEMETRY_FLAG_SHM_ACTIVE (1U << 0)
#define PT_TELEMETRY_FLAG_BYPASS_ENABLED (1U << 1)
#define PT_TELEMETRY_FLAG_SVC_ACTIVE (1U << 2)
#define PT_TELEMETRY_FLAG_NET_RULES (1U << 3)
#define PT_TELEMETRY_FLAG_STRICT_MODE (1U << 4)
#define PT_TELEMETRY_FLAG_BRIDGE_ACTIVE (1U << 5)
#define PT_TELEMETRY_FLAG_SAFE_MODE (1U << 6)

typedef enum {
    // Domain 0: SYSCTL
    PT_SHIELD_SYSCTL_HW_CPU = 0,
    PT_SHIELD_SYSCTL_MACOS_CLOAK = 1,
    PT_SHIELD_SYSCTL_PTRACED = 2,

    // Domain 1: MIG_MACHVM
    PT_SHIELD_MIG_TASK_VM_JETSAM = 3,
    PT_SHIELD_MACH_VM_REGION_CLOAK = 4,
    PT_SHIELD_LIBC_SYSCALL_INDIRECT = 5,
    PT_SHIELD_ANTI_DEBUG_PTRACE_EXC = 6,

    // Domain 2: IOKIT_MG
    PT_SHIELD_IOREG_SPOOFED = 7,
    PT_SHIELD_IOREG_MAC_BLOCKED = 8,
    PT_SHIELD_MOBILEGESTALT_SPOOFED = 9,

    // Domain 3: DYLD_OBJC
    PT_SHIELD_DYLD_IMAGE_CLOAK = 10,
    PT_SHIELD_DLOPEN_DLSYM_FILTERED = 11,
    PT_SHIELD_OBJC_INTROSPECTION_CLOAK = 12,
    PT_SHIELD_PROCESSINFO_THERMAL_SPOOF = 13,

    // Domain 4: FS_PROC
    PT_SHIELD_FS_CONTAINER_REDIRECT = 14,
    PT_SHIELD_FS_JAILBREAK_HOST_BLOCKED = 15,
    PT_SHIELD_PROC_PIDINFO_CLOAK = 16,
    PT_SHIELD_STATFS_GID_SANITIZED = 17,

    // Domain 5: SVC_INLINE
    PT_SHIELD_SVC_SITES_PATCHED_GAUGE = 18,
    PT_SHIELD_SVC_TRAMPOLINE = 19,
    PT_SHIELD_SVC_EXC_FALLBACK = 20,

    // Domain 6: METAL_DISPLAY
    PT_SHIELD_METAL_GPU_SPOOF = 21,
    PT_SHIELD_DISPLAY_SCALE_VIRT = 22,
    PT_SHIELD_DESKTOP_FONT_FILTERED = 23,

    // Domain 7: WEBKIT_JSC
    PT_SHIELD_WK_UA_SPOOF = 24,
    PT_SHIELD_WK_VFILE_SERVED = 25,
    PT_SHIELD_WK_SANDBOX_BLOCKED = 26,

    // Domain 8: ENTITLEMENTS_CS
    PT_SHIELD_CSOPS_FLAGS_SPOOF = 27,
    PT_SHIELD_SECTASK_ENTITLEMENT_CLOAK = 28,
    PT_SHIELD_MOBILEPROVISION_SPOOF = 29,

    // Domain 9: NETWORK_CLOAK
    PT_SHIELD_CFNET_PROXY_CLOAK = 30,
    PT_SHIELD_IFADDRS_UTUN_CLOAK = 31,
    PT_SHIELD_INPROC_NET_RULE = 32,

    // Domain 10: SENSORS_INPUT
    PT_SHIELD_COREMOTION_SYNTH = 33,
    PT_SHIELD_AUDIO_ROUTE_SPOOF = 34,
    PT_SHIELD_GC_MOUSE_KBD_CLOAK = 35
} pt_shield_probe_id_t;

typedef struct {
    uint32_t key_id;
    uint32_t _pad;
    uint64_t hits;
} pt_telemetry_hot_entry_t;

typedef struct {
    uint64_t timestamp_ns;
    uint32_t kind; // 1=hitch, 2=shader_stutter, 3=shield_burst
    uint32_t probe_or_id;
    uint32_t duration_us;
    uint32_t _pad;
    uint64_t detail_u64;
} pt_telemetry_event_t;

typedef struct {
    uint64_t flow_seq;
    uint64_t timestamp_ms;
    uint16_t port;
    uint8_t proto;
    uint8_t disposition;
    uint8_t method_id;
    uint8_t source_layer;
    uint16_t _pad;
    char host[96];
    char path[96];
    char matched_rule[32];
} pt_telemetry_net_flow_t;

_Static_assert(sizeof(pt_telemetry_net_flow_t) == 248U, "pt_telemetry_net_flow_t size mismatch");

typedef struct {
    uint32_t magic;
    uint32_t version;
    int32_t pid;
    uint32_t flags;
    _Atomic uint64_t seq;
    uint64_t last_update_continuous_ns;
    uint64_t start_continuous_ns;
    uint64_t spoofed_ram_bytes;
    uint32_t target_fps;
    uint32_t svc_patched_sites_count;
    char coerced_machine[32];
    char coerced_ios_version[16];
    float presented_fps;
    uint32_t frame_time_p95_us;
    uint32_t frame_time_p99_us;
    uint32_t hitches_total;
    uint32_t gpu_frame_us;
    uint32_t kernel_wait_us;
    uint32_t shader_compile_count;
    uint32_t max_single_compile_us;
    uint64_t shader_compile_total_us;
    uint32_t drawable_width;
    uint32_t drawable_height;
    float drawable_scale;
    uint32_t logical_width;
    uint32_t logical_height;
    uint32_t input_latency_p95_us;
    uint32_t input_events_per_sec;
    uint32_t svc_traps_per_sec;
    uint64_t svc_traps_total;
    uint64_t svc_blocked_syscall_count;
    uint64_t inproc_url_blocked;
    uint64_t inproc_dns_blocked;
    uint64_t inproc_mock200;
    uint32_t bridge_connected;
    uint32_t bridge_rpc_count;
    uint64_t _reserved_scalars[4];

    uint64_t shield_probes[PT_SHIELD_PROBE_COUNT];
    pt_telemetry_hot_entry_t top_svc[PT_TELEMETRY_TOP_HOT_SLOTS];
    pt_telemetry_hot_entry_t top_sysctl[PT_TELEMETRY_TOP_HOT_SLOTS];

    uint32_t event_head;
    uint32_t event_tail;
    uint64_t event_dropped;
    uint64_t _event_reserved[6];
    pt_telemetry_event_t events[PT_TELEMETRY_EVENT_RING_SLOTS];

    uint32_t net_flow_head;
    uint32_t net_flow_count;
    uint64_t net_flow_seq_counter;
    uint64_t net_flow_dropped;
    uint64_t _net_flow_reserved;
    pt_telemetry_net_flow_t net_flows[PT_TELEMETRY_NET_FLOW_SLOTS];
    uint8_t _tail_reserved[2336];
} pt_telemetry_shm_v1_t;

_Static_assert(offsetof(pt_telemetry_shm_v1_t, shield_probes) == 256U, "shield_probes offset mismatch");
_Static_assert(offsetof(pt_telemetry_shm_v1_t, top_svc) == 768U, "top_svc offset mismatch");
_Static_assert(offsetof(pt_telemetry_shm_v1_t, top_sysctl) == 896U, "top_sysctl offset mismatch");
_Static_assert(offsetof(pt_telemetry_shm_v1_t, event_head) == 1024U, "event_head offset mismatch");
_Static_assert(offsetof(pt_telemetry_shm_v1_t, net_flow_head) == 2112U, "net_flow_head offset mismatch");
_Static_assert(offsetof(pt_telemetry_shm_v1_t, net_flows) == 2144U, "net_flows offset mismatch");
_Static_assert(sizeof(pt_telemetry_shm_v1_t) == PT_TELEMETRY_SHM_SIZE, "pt_telemetry_shm_v1_t size mismatch");

typedef struct {
    _Alignas(128) _Atomic uint64_t c[PT_SHIELD_PROBE_COUNT];
} pt_shield_shard_t;

extern __attribute__((visibility("hidden"))) pt_shield_shard_t s_pt_shield_shards[PT_SHIELD_SHARD_WAYS];
extern __attribute__((visibility("hidden"))) _Atomic uint64_t s_pt_shield_flush_tick;

__attribute__((visibility("hidden"))) void pt_telemetry_maybe_flush_on_hit(void);

static inline void pt_shield_hit(pt_shield_probe_id_t id) {
    if ((uint32_t)id >= PT_SHIELD_PROBE_COUNT) {
        return;
    }
    uintptr_t tp = 0;
#if defined(__arm64__) || defined(__aarch64__)
    __asm__ volatile("mrs %0, tpidrro_el0" : "=r"(tp));
#endif
    uint32_t shard = (uint32_t)(((tp >> 6) ^ (tp >> 14)) & (PT_SHIELD_SHARD_WAYS - 1U));
    atomic_fetch_add_explicit(&s_pt_shield_shards[shard].c[(uint32_t)id], 1ULL, memory_order_relaxed);
    uint64_t tick = atomic_fetch_add_explicit(&s_pt_shield_flush_tick, 1ULL, memory_order_relaxed);
    if ((tick & 15ULL) == 15ULL) {
        pt_telemetry_maybe_flush_on_hit();
    }
}

__attribute__((visibility("hidden"))) uint64_t pt_telemetry_continuous_ns_now(void);

__attribute__((visibility("hidden"))) void pt_telemetry_shm_init(const char *bundle_id, const char *user_root,
                                                                 bool export_shm, uint32_t flags,
                                                                 uint64_t spoofed_ram_bytes, uint32_t target_fps,
                                                                 const char *coerced_machine,
                                                                 const char *coerced_ios_version);

__attribute__((visibility("hidden"))) bool pt_telemetry_get_shm_range(uintptr_t *out_base, uintptr_t *out_size);

__attribute__((visibility("hidden"))) void pt_telemetry_update_flags(uint32_t set_mask, uint32_t clear_mask);

__attribute__((visibility("hidden"))) void pt_telemetry_set_svc_sites_patched(uint32_t count);

__attribute__((visibility("hidden"))) void pt_telemetry_record_svc_sysno(uint16_t sysno, bool blocked);

__attribute__((visibility("hidden"))) void pt_telemetry_record_sysctl_mib(uint32_t mib_slot);

__attribute__((visibility("hidden"))) void
pt_telemetry_record_frame_present(uint64_t now_continuous_ns, uint32_t drawable_width, uint32_t drawable_height,
                                  float drawable_scale, uint32_t logical_width, uint32_t logical_height);

__attribute__((visibility("hidden"))) void
pt_telemetry_record_surface_geometry(uint32_t logical_width, uint32_t logical_height, float drawable_scale);

__attribute__((visibility("hidden"))) void pt_telemetry_record_gpu_pass_us(uint32_t gpu_us, uint32_t kernel_us);

__attribute__((visibility("hidden"))) void pt_telemetry_record_shader_compile_us(uint32_t duration_us);

__attribute__((visibility("hidden"))) void pt_telemetry_record_input_latency_us(uint32_t latency_us);

__attribute__((visibility("hidden"))) void pt_telemetry_record_inproc_net(bool url_blocked, bool dns_blocked,
                                                                          bool mock200);

__attribute__((visibility("hidden"))) void pt_telemetry_record_net_flow(const char *host, uint16_t port,
                                                                        const char *path, uint8_t proto,
                                                                        uint8_t disposition, uint8_t method_id,
                                                                        uint8_t source_layer, const char *matched_rule);

__attribute__((visibility("hidden"))) void pt_telemetry_record_bridge_state(bool connected, bool increment_rpc);

__attribute__((visibility("hidden"))) void pt_telemetry_flush_now(void);

#ifdef __cplusplus
}
#endif

#endif /* PTTelemetryShm_h */
