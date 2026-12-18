//
//  PTTelemetryShm.c
//  PlayTools
//
//  Pure-C zero-thread stealth telemetry & 4-way cache-line-sharded shield counters.
//

#include "PTTelemetryShm.h"
#include "PTDebugTrace.h"

#include <dispatch/dispatch.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <mach/mach_time.h>
#include <math.h>
#include <os/lock.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

extern void pt_enter_internal_scope(void) __attribute__((visibility("hidden")));
extern void pt_leave_internal_scope(void) __attribute__((visibility("hidden")));
extern int pt_orig_open_nocancel(const char *, int, ...) __asm("_open$NOCANCEL");

#define PT_FRAME_RING_SLOTS 128U
#define PT_INPUT_RING_SLOTS 64U

__attribute__((visibility("hidden"))) pt_shield_shard_t s_pt_shield_shards[PT_SHIELD_SHARD_WAYS];

static _Atomic uint32_t s_svc_sysno_hits[PT_TELEMETRY_SVC_TABLE_CAP];
static _Atomic uint32_t s_sysctl_mib_hits[PT_TELEMETRY_SYSCTL_TABLE_CAP];

static _Atomic(pt_telemetry_shm_v1_t *) s_shm_base = NULL;
static _Atomic bool s_shm_inited = false;
static _Atomic bool s_flush_busy = false;
static _Atomic bool s_telemetry_dirty = false;
static _Atomic uint64_t s_last_flush_ns = 0ULL;
static _Atomic uint64_t s_last_rate_calc_ns = 0ULL;
static dispatch_queue_t s_telemetry_timer_queue = NULL;
static dispatch_source_t s_telemetry_timer = NULL;

static _Atomic uint32_t s_flags = 0U;
static _Atomic uint64_t s_start_ns = 0ULL;
static _Atomic uint64_t s_spoofed_ram_bytes = 0ULL;
static _Atomic uint32_t s_target_fps = 60U;
static _Atomic uint32_t s_svc_patched_sites = 0U;
static char s_coerced_machine[32] = {0};
static char s_coerced_ios_version[16] = {0};

// Frame & GPU timing state (static BSS)
static _Atomic uint64_t s_last_present_ns = 0ULL;
static _Atomic uint32_t s_frame_ring[PT_FRAME_RING_SLOTS];
static _Atomic uint32_t s_frame_ring_idx = 0U;
static _Atomic uint32_t s_hitches_total = 0U;
static _Atomic uint32_t s_drawable_width = 0U;
static _Atomic uint32_t s_drawable_height = 0U;
static _Atomic uint32_t s_drawable_scale_bits = 0x3F800000U; // 1.0f
static _Atomic uint32_t s_logical_width = 0U;
static _Atomic uint32_t s_logical_height = 0U;
static _Atomic bool s_has_metal_drawable = false;

static _Atomic uint64_t s_gpu_sum_us = 0ULL;
static _Atomic uint64_t s_kernel_sum_us = 0ULL;
static _Atomic uint32_t s_gpu_samples = 0U;
static _Atomic uint32_t s_last_gpu_us = 0U;
static _Atomic uint32_t s_last_kernel_us = 0U;

static _Atomic uint32_t s_shader_compile_count = 0U;
static _Atomic uint64_t s_shader_compile_total_us = 0ULL;
static _Atomic uint32_t s_max_single_compile_us = 0U;

static _Atomic uint32_t s_input_ring[PT_INPUT_RING_SLOTS];
static _Atomic uint32_t s_input_ring_idx = 0U;
static _Atomic uint32_t s_input_events_window = 0U;
static _Atomic uint32_t s_last_input_events_per_sec = 0U;

static _Atomic uint64_t s_svc_traps_total = 0ULL;
static _Atomic uint64_t s_prev_svc_traps_total = 0ULL;
static _Atomic uint32_t s_last_svc_traps_per_sec = 0U;
static _Atomic uint64_t s_svc_blocked_count = 0ULL;

static _Atomic uint64_t s_inproc_url_blocked = 0ULL;
static _Atomic uint64_t s_inproc_dns_blocked = 0ULL;
static _Atomic uint64_t s_inproc_mock200 = 0ULL;

static _Atomic uint32_t s_bridge_connected = 0U;
static _Atomic uint32_t s_bridge_rpc_count = 0U;

static os_unfair_lock s_net_flow_lock = OS_UNFAIR_LOCK_INIT;
static pt_telemetry_net_flow_t s_net_flow_ring[PT_TELEMETRY_NET_FLOW_SLOTS];
static uint32_t s_net_flow_head = 0U;
static uint32_t s_net_flow_count = 0U;
static uint64_t s_net_flow_seq = 0ULL;
static uint64_t s_net_flow_dropped = 0ULL;
static _Atomic bool s_net_flow_dirty = false;

static _Atomic uint32_t s_tb_numer = 0U;
static _Atomic uint32_t s_tb_denom = 0U;

__attribute__((visibility("hidden"))) uint64_t pt_telemetry_continuous_ns_now(void) {
    uint32_t denom = atomic_load_explicit(&s_tb_denom, memory_order_acquire);
    uint32_t numer = atomic_load_explicit(&s_tb_numer, memory_order_relaxed);
    if (denom == 0U) {
        mach_timebase_info_data_t tb = {0, 0};
        if (mach_timebase_info(&tb) == KERN_SUCCESS && tb.denom > 0U) {
            numer = tb.numer;
            denom = tb.denom;
        } else {
            numer = 1U;
            denom = 1U;
        }
        atomic_store_explicit(&s_tb_numer, numer, memory_order_relaxed);
        atomic_store_explicit(&s_tb_denom, denom, memory_order_release);
    }
    uint64_t ticks = mach_continuous_time();
    if (numer == denom) {
        return ticks;
    }
    return (ticks / (uint64_t)denom) * (uint64_t)numer +
           ((ticks % (uint64_t)denom) * (uint64_t)numer) / (uint64_t)denom;
}

static inline uint64_t pt_continuous_ns_now(void) {
    return pt_telemetry_continuous_ns_now();
}

static int pt_cmp_u32_asc(const void *a, const void *b) {
    uint32_t va = *(const uint32_t *)a;
    uint32_t vb = *(const uint32_t *)b;
    return (va > vb) - (va < vb);
}

static void pt_compute_percentiles_u32(const uint32_t *vals, size_t count, uint32_t *out_p95, uint32_t *out_p99,
                                       uint32_t *out_avg) {
    if (vals == NULL || count == 0U) {
        if (out_p95 != NULL)
            *out_p95 = 0U;
        if (out_p99 != NULL)
            *out_p99 = 0U;
        if (out_avg != NULL)
            *out_avg = 0U;
        return;
    }
    uint32_t sorted[PT_FRAME_RING_SLOTS];
    size_t n = (count > PT_FRAME_RING_SLOTS) ? PT_FRAME_RING_SLOTS : count;
    uint64_t sum = 0ULL;
    size_t valid = 0U;
    for (size_t i = 0; i < n; i++) {
        uint32_t v = vals[i];
        if (v > 0U) {
            sorted[valid++] = v;
            sum += (uint64_t)v;
        }
    }
    if (valid == 0U) {
        if (out_p95 != NULL)
            *out_p95 = 0U;
        if (out_p99 != NULL)
            *out_p99 = 0U;
        if (out_avg != NULL)
            *out_avg = 0U;
        return;
    }
    qsort(sorted, valid, sizeof(uint32_t), pt_cmp_u32_asc);
    size_t idx95 = (valid * 95U) / 100U;
    size_t idx99 = (valid * 99U) / 100U;
    if (idx95 >= valid)
        idx95 = valid - 1U;
    if (idx99 >= valid)
        idx99 = valid - 1U;
    if (out_p95 != NULL)
        *out_p95 = sorted[idx95];
    if (out_p99 != NULL)
        *out_p99 = sorted[idx99];
    if (out_avg != NULL)
        *out_avg = (uint32_t)(sum / (uint64_t)valid);
}

static void pt_collect_top_k(const _Atomic uint32_t *table, size_t table_len, pt_telemetry_hot_entry_t *out_top) {
    for (size_t k = 0; k < PT_TELEMETRY_TOP_HOT_SLOTS; k++) {
        out_top[k].key_id = 0U;
        out_top[k]._pad = 0U;
        out_top[k].hits = 0ULL;
    }
    for (size_t i = 0; i < table_len; i++) {
        uint32_t h = atomic_load_explicit(&table[i], memory_order_relaxed);
        if (h == 0U) {
            continue;
        }
        size_t pos = PT_TELEMETRY_TOP_HOT_SLOTS;
        for (size_t k = 0; k < PT_TELEMETRY_TOP_HOT_SLOTS; k++) {
            if ((uint64_t)h > out_top[k].hits) {
                pos = k;
                break;
            }
        }
        if (pos < PT_TELEMETRY_TOP_HOT_SLOTS) {
            for (size_t move = PT_TELEMETRY_TOP_HOT_SLOTS - 1U; move > pos; move--) {
                out_top[move] = out_top[move - 1U];
            }
            out_top[pos].key_id = (uint32_t)i;
            out_top[pos]._pad = 0U;
            out_top[pos].hits = (uint64_t)h;
        }
    }
}

static uint64_t pt_shm_seqlock_begin(pt_telemetry_shm_v1_t *shm) {
    uint64_t seq = atomic_load_explicit(&shm->seq, memory_order_relaxed);
    if ((seq & 1ULL) != 0ULL) {
        seq++;
    }
    atomic_store_explicit(&shm->seq, seq + 1ULL, memory_order_release);
    /* Full barrier so payload stores cannot hoist before the odd seq becomes visible to readers. */
    atomic_thread_fence(memory_order_seq_cst);
    return seq;
}

static void pt_shm_seqlock_end(pt_telemetry_shm_v1_t *shm, uint64_t seq) {
    atomic_thread_fence(memory_order_release);
    atomic_store_explicit(&shm->seq, seq + 2ULL, memory_order_release);
}

static void pt_append_ring_event_locked(pt_telemetry_shm_v1_t *shm, uint32_t kind, uint32_t probe_or_id,
                                        uint32_t duration_us, uint64_t detail_u64, uint64_t now_ns) {
    uint32_t head = shm->event_head;
    uint32_t next_head = (head + 1U) % PT_TELEMETRY_EVENT_RING_SLOTS;
    if (next_head == shm->event_tail) {
        shm->event_tail = (shm->event_tail + 1U) % PT_TELEMETRY_EVENT_RING_SLOTS;
        shm->event_dropped++;
    }
    pt_telemetry_event_t *ev = &shm->events[head];
    ev->timestamp_ns = now_ns;
    ev->kind = kind;
    ev->probe_or_id = probe_or_id;
    ev->duration_us = duration_us;
    ev->_pad = 0U;
    ev->detail_u64 = detail_u64;
    shm->event_head = next_head;
}

static void pt_telemetry_flush_internal(uint64_t now_ns, bool force);

static void pt_telemetry_timer_tick(void *ctx) {
    (void)ctx;
    if (atomic_exchange_explicit(&s_telemetry_dirty, false, memory_order_acq_rel)) {
        pt_telemetry_flush_internal(pt_continuous_ns_now(), true);
    }
}

static void pt_telemetry_flush_internal(uint64_t now_ns, bool force) {
    pt_telemetry_shm_v1_t *shm = atomic_load_explicit(&s_shm_base, memory_order_acquire);
    if (shm == NULL) {
        return;
    }
    uint64_t prev_flush = atomic_load_explicit(&s_last_flush_ns, memory_order_relaxed);
    if (!force && prev_flush != 0ULL && now_ns > prev_flush && (now_ns - prev_flush) < 500000000ULL) {
        return;
    }
    if (atomic_exchange_explicit(&s_flush_busy, true, memory_order_acq_rel)) {
        return;
    }

    uint64_t seq = pt_shm_seqlock_begin(shm);

    shm->magic = PT_TELEMETRY_SHM_MAGIC;
    shm->version = PT_TELEMETRY_SHM_VERSION;
    shm->pid = (int32_t)getpid();
    shm->flags = atomic_load_explicit(&s_flags, memory_order_relaxed);
    shm->last_update_continuous_ns = now_ns;
    shm->start_continuous_ns = atomic_load_explicit(&s_start_ns, memory_order_relaxed);
    shm->spoofed_ram_bytes = atomic_load_explicit(&s_spoofed_ram_bytes, memory_order_relaxed);
    shm->target_fps = atomic_load_explicit(&s_target_fps, memory_order_relaxed);
    shm->svc_patched_sites_count = atomic_load_explicit(&s_svc_patched_sites, memory_order_relaxed);
    memcpy(shm->coerced_machine, s_coerced_machine, sizeof(shm->coerced_machine));
    memcpy(shm->coerced_ios_version, s_coerced_ios_version, sizeof(shm->coerced_ios_version));

    // Frame stats
    uint64_t last_pres = atomic_load_explicit(&s_last_present_ns, memory_order_relaxed);
    uint32_t frame_vals[PT_FRAME_RING_SLOTS];
    for (size_t i = 0; i < PT_FRAME_RING_SLOTS; i++) {
        frame_vals[i] = atomic_load_explicit(&s_frame_ring[i], memory_order_relaxed);
    }
    uint32_t f_p95 = 0U, f_p99 = 0U, f_avg = 0U;
    pt_compute_percentiles_u32(frame_vals, PT_FRAME_RING_SLOTS, &f_p95, &f_p99, &f_avg);
    if (f_avg > 0U && last_pres != 0ULL && now_ns >= last_pres && (now_ns - last_pres) < 2500000000ULL) {
        shm->presented_fps = 1000000.0f / (float)f_avg;
    } else {
        shm->presented_fps = 0.0f;
    }
    shm->frame_time_p95_us = f_p95;
    shm->frame_time_p99_us = f_p99;
    shm->hitches_total = atomic_load_explicit(&s_hitches_total, memory_order_relaxed);

    uint32_t gpu_samples = atomic_exchange_explicit(&s_gpu_samples, 0U, memory_order_relaxed);
    uint64_t gpu_sum = atomic_exchange_explicit(&s_gpu_sum_us, 0ULL, memory_order_relaxed);
    uint64_t kernel_sum = atomic_exchange_explicit(&s_kernel_sum_us, 0ULL, memory_order_relaxed);
    if (gpu_samples > 0U) {
        uint32_t avg_gpu = (uint32_t)(gpu_sum / (uint64_t)gpu_samples);
        uint32_t avg_kern = (uint32_t)(kernel_sum / (uint64_t)gpu_samples);
        atomic_store_explicit(&s_last_gpu_us, avg_gpu, memory_order_relaxed);
        atomic_store_explicit(&s_last_kernel_us, avg_kern, memory_order_relaxed);
        shm->gpu_frame_us = avg_gpu;
        shm->kernel_wait_us = avg_kern;
    } else {
        shm->gpu_frame_us = atomic_load_explicit(&s_last_gpu_us, memory_order_relaxed);
        shm->kernel_wait_us = atomic_load_explicit(&s_last_kernel_us, memory_order_relaxed);
    }

    shm->shader_compile_count = atomic_load_explicit(&s_shader_compile_count, memory_order_relaxed);
    shm->shader_compile_total_us = atomic_load_explicit(&s_shader_compile_total_us, memory_order_relaxed);
    shm->max_single_compile_us = atomic_load_explicit(&s_max_single_compile_us, memory_order_relaxed);

    shm->drawable_width = atomic_load_explicit(&s_drawable_width, memory_order_relaxed);
    shm->drawable_height = atomic_load_explicit(&s_drawable_height, memory_order_relaxed);
    uint32_t scale_bits = atomic_load_explicit(&s_drawable_scale_bits, memory_order_relaxed);
    float dscale = 1.0f;
    memcpy(&dscale, &scale_bits, sizeof(float));
    shm->drawable_scale = dscale;
    shm->logical_width = atomic_load_explicit(&s_logical_width, memory_order_relaxed);
    shm->logical_height = atomic_load_explicit(&s_logical_height, memory_order_relaxed);

    uint32_t in_vals[PT_INPUT_RING_SLOTS];
    for (size_t i = 0; i < PT_INPUT_RING_SLOTS; i++) {
        in_vals[i] = atomic_load_explicit(&s_input_ring[i], memory_order_relaxed);
    }
    uint32_t in_p95 = 0U;
    pt_compute_percentiles_u32(in_vals, PT_INPUT_RING_SLOTS, &in_p95, NULL, NULL);
    shm->input_latency_p95_us = in_p95;

    uint64_t prev_rate_ns = atomic_load_explicit(&s_last_rate_calc_ns, memory_order_relaxed);
    uint64_t dt_ns =
        (prev_rate_ns == 0ULL) ? 1000000000ULL : ((now_ns > prev_rate_ns) ? (now_ns - prev_rate_ns) : 0ULL);
    if (dt_ns >= 250000000ULL) {
        uint32_t in_evs = atomic_exchange_explicit(&s_input_events_window, 0U, memory_order_relaxed);
        uint32_t in_rate = (uint32_t)(((uint64_t)in_evs * 1000000000ULL) / dt_ns);
        atomic_store_explicit(&s_last_input_events_per_sec, in_rate, memory_order_relaxed);

        uint64_t cur_svc = atomic_load_explicit(&s_svc_traps_total, memory_order_relaxed);
        uint64_t prev_svc = atomic_exchange_explicit(&s_prev_svc_traps_total, cur_svc, memory_order_relaxed);
        uint64_t dsvc = (cur_svc >= prev_svc) ? (cur_svc - prev_svc) : 0ULL;
        uint32_t svc_rate = (uint32_t)((dsvc * 1000000000ULL) / dt_ns);
        atomic_store_explicit(&s_last_svc_traps_per_sec, svc_rate, memory_order_relaxed);
        atomic_store_explicit(&s_last_rate_calc_ns, now_ns, memory_order_relaxed);
    }
    shm->input_events_per_sec = atomic_load_explicit(&s_last_input_events_per_sec, memory_order_relaxed);
    shm->svc_traps_total = atomic_load_explicit(&s_svc_traps_total, memory_order_relaxed);
    shm->svc_traps_per_sec = atomic_load_explicit(&s_last_svc_traps_per_sec, memory_order_relaxed);
    shm->svc_blocked_syscall_count = atomic_load_explicit(&s_svc_blocked_count, memory_order_relaxed);

    shm->inproc_url_blocked = atomic_load_explicit(&s_inproc_url_blocked, memory_order_relaxed);
    shm->inproc_dns_blocked = atomic_load_explicit(&s_inproc_dns_blocked, memory_order_relaxed);
    shm->inproc_mock200 = atomic_load_explicit(&s_inproc_mock200, memory_order_relaxed);
    shm->bridge_connected = atomic_load_explicit(&s_bridge_connected, memory_order_relaxed);
    shm->bridge_rpc_count = atomic_load_explicit(&s_bridge_rpc_count, memory_order_relaxed);

    // Merge 4-way lock-free shield shards
    for (size_t i = 0; i < PT_SHIELD_PROBE_COUNT; i++) {
        uint64_t total = 0ULL;
        for (size_t s = 0; s < PT_SHIELD_SHARD_WAYS; s++) {
            total += atomic_load_explicit(&s_pt_shield_shards[s].c[i], memory_order_relaxed);
        }
        shm->shield_probes[i] = total;
    }

    pt_collect_top_k(s_svc_sysno_hits, PT_TELEMETRY_SVC_TABLE_CAP, shm->top_svc);
    pt_collect_top_k(s_sysctl_mib_hits, PT_TELEMETRY_SYSCTL_TABLE_CAP, shm->top_sysctl);

    if (atomic_exchange_explicit(&s_net_flow_dirty, false, memory_order_acq_rel)) {
        os_unfair_lock_lock(&s_net_flow_lock);
        shm->net_flow_head = s_net_flow_head;
        shm->net_flow_count = s_net_flow_count;
        shm->net_flow_seq_counter = s_net_flow_seq;
        shm->net_flow_dropped = s_net_flow_dropped;
        memcpy(shm->net_flows, s_net_flow_ring, sizeof(s_net_flow_ring));
        os_unfair_lock_unlock(&s_net_flow_lock);
    }

    pt_shm_seqlock_end(shm, seq);
    atomic_store_explicit(&s_last_flush_ns, now_ns, memory_order_relaxed);
    atomic_store_explicit(&s_flush_busy, false, memory_order_release);
}

static bool pt_is_valid_telemetry_bundle_id(const char *bid) {
    if (bid == NULL || bid[0] == '\0' || bid[0] == '.') {
        return false;
    }
    if (strstr(bid, "..") != NULL) {
        return false;
    }
    for (const char *p = bid; *p != '\0'; p++) {
        unsigned char c = (unsigned char)*p;
        if (!((c >= '0' && c <= '9') || (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || c == '.' || c == '-' ||
              c == '_')) {
            return false;
        }
    }
    return true;
}

__attribute__((visibility("hidden"))) void pt_telemetry_shm_init(const char *bundle_id, const char *user_root,
                                                                 bool export_shm, uint32_t flags,
                                                                 uint64_t spoofed_ram_bytes, uint32_t target_fps,
                                                                 const char *coerced_machine,
                                                                 const char *coerced_ios_version) {
    if (atomic_exchange_explicit(&s_shm_inited, true, memory_order_acq_rel)) {
        return;
    }
    uint64_t now_ns = pt_continuous_ns_now();
    atomic_store_explicit(&s_start_ns, now_ns, memory_order_relaxed);
    atomic_store_explicit(&s_spoofed_ram_bytes, spoofed_ram_bytes, memory_order_relaxed);
    atomic_store_explicit(&s_target_fps, target_fps > 0U ? target_fps : 60U, memory_order_relaxed);
    if (coerced_machine != NULL) {
        strlcpy(s_coerced_machine, coerced_machine, sizeof(s_coerced_machine));
    }
    if (coerced_ios_version != NULL) {
        strlcpy(s_coerced_ios_version, coerced_ios_version, sizeof(s_coerced_ios_version));
    }

    uint32_t init_flags = flags & ~PT_TELEMETRY_FLAG_SHM_ACTIVE;
    pt_telemetry_update_flags(init_flags, PT_TELEMETRY_FLAG_SHM_ACTIVE);
    if (!export_shm || user_root == NULL || user_root[0] != '/' || !pt_is_valid_telemetry_bundle_id(bundle_id)) {
        return;
    }

    char dir_path[PATH_MAX];
    int dn = snprintf(dir_path, sizeof(dir_path), "%s/Library/Containers/app.makedie.MacOver/Telemetry", user_root);
    if (dn <= 0 || (size_t)dn >= sizeof(dir_path)) {
        return;
    }

    char shm_path[PATH_MAX];
    int sn = snprintf(shm_path, sizeof(shm_path), "%s/%s.shm", dir_path, bundle_id);
    if (sn <= 0 || (size_t)sn >= sizeof(shm_path)) {
        return;
    }

    pt_enter_internal_scope();
    bool mapped_ok = false;
    int fd = pt_orig_open_nocancel(shm_path, O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0);
    if (fd < 0 && errno == ENOENT) {
        (void)mkdir(dir_path, 0700);
        fd = pt_orig_open_nocancel(shm_path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0600);
    }
    if (fd >= 0) {
        struct stat st;
        if (fstat(fd, &st) == 0 && S_ISREG(st.st_mode) &&
            (st.st_size == (off_t)PT_TELEMETRY_SHM_SIZE || ftruncate(fd, (off_t)PT_TELEMETRY_SHM_SIZE) == 0)) {
            void *mapped = mmap(NULL, PT_TELEMETRY_SHM_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
            if (mapped != MAP_FAILED && mapped != NULL) {
                memset(mapped, 0, sizeof(pt_telemetry_shm_v1_t));
                pt_telemetry_update_flags(PT_TELEMETRY_FLAG_SHM_ACTIVE, 0U);
                atomic_store_explicit(&s_shm_base, (pt_telemetry_shm_v1_t *)mapped, memory_order_release);
                mapped_ok = true;
            }
        }
        // Immediately close FD so FD scanners / close(3..maxfd) loops see 0 FDs.
        close(fd);
    }
    pt_leave_internal_scope();

    if (mapped_ok) {
        pt_telemetry_flush_internal(now_ns, true);
        s_telemetry_timer_queue = dispatch_queue_create(
            NULL, dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
        if (s_telemetry_timer_queue != NULL) {
            dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, s_telemetry_timer_queue);
            if (timer != NULL) {
                s_telemetry_timer = timer;
                dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 500000000LL), 500000000ULL,
                                          50000000ULL);
                dispatch_source_set_event_handler_f(timer, pt_telemetry_timer_tick);
                dispatch_resume(timer);
            }
        }
        PT_DEBUG_TRACE("telemetry", "initialized stealth shm page=%p flags=0x%x",
                       (void *)atomic_load_explicit(&s_shm_base, memory_order_relaxed),
                       atomic_load_explicit(&s_flags, memory_order_relaxed));
    }
}

__attribute__((visibility("hidden"))) bool pt_telemetry_get_shm_range(uintptr_t *out_base, uintptr_t *out_size) {
    pt_telemetry_shm_v1_t *base = atomic_load_explicit(&s_shm_base, memory_order_acquire);
    if (base == NULL) {
        return false;
    }
    if (out_base != NULL)
        *out_base = (uintptr_t)base;
    if (out_size != NULL)
        *out_size = (uintptr_t)PT_TELEMETRY_SHM_SIZE;
    return true;
}

__attribute__((visibility("hidden"))) void pt_telemetry_update_flags(uint32_t set_mask, uint32_t clear_mask) {
    uint32_t old_v = atomic_load_explicit(&s_flags, memory_order_relaxed);
    uint32_t new_v = (old_v | set_mask) & ~clear_mask;
    while (
        !atomic_compare_exchange_weak_explicit(&s_flags, &old_v, new_v, memory_order_relaxed, memory_order_relaxed)) {
        new_v = (old_v | set_mask) & ~clear_mask;
    }
}

__attribute__((visibility("hidden"))) void pt_telemetry_set_svc_sites_patched(uint32_t count) {
    atomic_store_explicit(&s_svc_patched_sites, count, memory_order_relaxed);
    uintptr_t tp = 0;
#if defined(__arm64__) || defined(__aarch64__)
    __asm__ volatile("mrs %0, tpidrro_el0" : "=r"(tp));
#endif
    (void)tp;
    atomic_store_explicit(&s_pt_shield_shards[0].c[PT_SHIELD_SVC_SITES_PATCHED_GAUGE], (uint64_t)count,
                          memory_order_relaxed);
}

__attribute__((visibility("hidden"))) void pt_telemetry_record_svc_sysno(uint16_t sysno, bool blocked) {
    atomic_fetch_add_explicit(&s_svc_traps_total, 1ULL, memory_order_relaxed);
    if (blocked) {
        atomic_fetch_add_explicit(&s_svc_blocked_count, 1ULL, memory_order_relaxed);
    }
    if ((size_t)sysno < PT_TELEMETRY_SVC_TABLE_CAP) {
        atomic_fetch_add_explicit(&s_svc_sysno_hits[sysno], 1U, memory_order_relaxed);
    }
}

__attribute__((visibility("hidden"))) void pt_telemetry_record_sysctl_mib(uint32_t mib_slot) {
    if (mib_slot < PT_TELEMETRY_SYSCTL_TABLE_CAP) {
        atomic_fetch_add_explicit(&s_sysctl_mib_hits[mib_slot], 1U, memory_order_relaxed);
    }
}

__attribute__((visibility("hidden"))) void
pt_telemetry_record_frame_present(uint64_t now_continuous_ns, uint32_t drawable_width, uint32_t drawable_height,
                                  float drawable_scale, uint32_t logical_width, uint32_t logical_height) {
    uint64_t now_ns = (now_continuous_ns != 0ULL) ? now_continuous_ns : pt_continuous_ns_now();
    uint64_t prev_ns = atomic_exchange_explicit(&s_last_present_ns, now_ns, memory_order_relaxed);
    if (drawable_width > 0U && drawable_height > 0U) {
        atomic_store_explicit(&s_drawable_width, drawable_width, memory_order_relaxed);
        atomic_store_explicit(&s_drawable_height, drawable_height, memory_order_relaxed);
        atomic_store_explicit(&s_has_metal_drawable, true, memory_order_relaxed);
    }
    if (drawable_scale > 0.0f) {
        uint32_t bits = 0U;
        memcpy(&bits, &drawable_scale, sizeof(float));
        atomic_store_explicit(&s_drawable_scale_bits, bits, memory_order_relaxed);
    }
    if (logical_width > 0U && logical_height > 0U) {
        atomic_store_explicit(&s_logical_width, logical_width, memory_order_relaxed);
        atomic_store_explicit(&s_logical_height, logical_height, memory_order_relaxed);
    }

    if (prev_ns != 0ULL && now_ns > prev_ns) {
        uint64_t dt_ns = now_ns - prev_ns;
        if (dt_ns < 5000000000ULL) {
            uint32_t dt_us = (uint32_t)(dt_ns / 1000ULL);
            uint32_t idx = atomic_fetch_add_explicit(&s_frame_ring_idx, 1U, memory_order_relaxed) % PT_FRAME_RING_SLOTS;
            atomic_store_explicit(&s_frame_ring[idx], dt_us, memory_order_relaxed);

            uint32_t target = atomic_load_explicit(&s_target_fps, memory_order_relaxed);
            uint32_t target_interval_us = (target > 0U) ? (1000000U / target) : 16667U;
            uint32_t hitch_thresh_us = (target_interval_us * 18U) / 10U;
            if (hitch_thresh_us < 33333U) {
                hitch_thresh_us = 33333U;
            }
            if (dt_us > hitch_thresh_us) {
                atomic_fetch_add_explicit(&s_hitches_total, 1U, memory_order_relaxed);
                pt_telemetry_shm_v1_t *shm = atomic_load_explicit(&s_shm_base, memory_order_acquire);
                if (shm != NULL && !atomic_exchange_explicit(&s_flush_busy, true, memory_order_acq_rel)) {
                    uint64_t seq = pt_shm_seqlock_begin(shm);
                    pt_append_ring_event_locked(shm, 1U, 0U, dt_us, 0ULL, now_ns);
                    pt_shm_seqlock_end(shm, seq);
                    atomic_store_explicit(&s_flush_busy, false, memory_order_release);
                }
            }
        }
    }

    atomic_store_explicit(&s_telemetry_dirty, true, memory_order_release);
}

__attribute__((visibility("hidden"))) void pt_telemetry_record_gpu_pass_us(uint32_t gpu_us, uint32_t kernel_us) {
    atomic_fetch_add_explicit(&s_gpu_sum_us, (uint64_t)gpu_us, memory_order_relaxed);
    atomic_fetch_add_explicit(&s_kernel_sum_us, (uint64_t)kernel_us, memory_order_relaxed);
    atomic_fetch_add_explicit(&s_gpu_samples, 1U, memory_order_relaxed);
}

__attribute__((visibility("hidden"))) void pt_telemetry_record_shader_compile_us(uint32_t duration_us) {
    atomic_fetch_add_explicit(&s_shader_compile_count, 1U, memory_order_relaxed);
    atomic_fetch_add_explicit(&s_shader_compile_total_us, (uint64_t)duration_us, memory_order_relaxed);
    uint32_t cur_max = atomic_load_explicit(&s_max_single_compile_us, memory_order_relaxed);
    while (duration_us > cur_max &&
           !atomic_compare_exchange_weak_explicit(&s_max_single_compile_us, &cur_max, duration_us, memory_order_relaxed,
                                                  memory_order_relaxed)) {
    }
    if (duration_us >= 16000U) {
        pt_telemetry_shm_v1_t *shm = atomic_load_explicit(&s_shm_base, memory_order_acquire);
        if (shm != NULL && !atomic_exchange_explicit(&s_flush_busy, true, memory_order_acq_rel)) {
            uint64_t seq = pt_shm_seqlock_begin(shm);
            pt_append_ring_event_locked(shm, 2U, 0U, duration_us, 0ULL, pt_continuous_ns_now());
            pt_shm_seqlock_end(shm, seq);
            atomic_store_explicit(&s_flush_busy, false, memory_order_release);
        }
    }
}

__attribute__((visibility("hidden"))) void
pt_telemetry_record_surface_geometry(uint32_t logical_width, uint32_t logical_height, float drawable_scale) {
    if (logical_width == 0U || logical_height == 0U) {
        return;
    }
    float safe_scale = (drawable_scale > 0.0f) ? drawable_scale : 1.0f;
    uint32_t scale_bits = 0U;
    memcpy(&scale_bits, &safe_scale, sizeof(float));

    uint32_t prev_lw = atomic_load_explicit(&s_logical_width, memory_order_relaxed);
    uint32_t prev_lh = atomic_load_explicit(&s_logical_height, memory_order_relaxed);
    uint32_t prev_sb = atomic_load_explicit(&s_drawable_scale_bits, memory_order_relaxed);
    if (prev_lw == logical_width && prev_lh == logical_height && prev_sb == scale_bits) {
        return;
    }

    atomic_store_explicit(&s_logical_width, logical_width, memory_order_relaxed);
    atomic_store_explicit(&s_logical_height, logical_height, memory_order_relaxed);
    atomic_store_explicit(&s_drawable_scale_bits, scale_bits, memory_order_relaxed);
    if (!atomic_load_explicit(&s_has_metal_drawable, memory_order_relaxed)) {
        long dw = lroundf((float)logical_width * safe_scale);
        long dh = lroundf((float)logical_height * safe_scale);
        if (dw > 0L && dh > 0L) {
            atomic_store_explicit(&s_drawable_width, (uint32_t)dw, memory_order_relaxed);
            atomic_store_explicit(&s_drawable_height, (uint32_t)dh, memory_order_relaxed);
        }
    }
    pt_telemetry_maybe_flush_on_hit();
}

__attribute__((visibility("hidden"))) void pt_telemetry_record_input_latency_us(uint32_t latency_us) {
    uint32_t idx = atomic_fetch_add_explicit(&s_input_ring_idx, 1U, memory_order_relaxed) % PT_INPUT_RING_SLOTS;
    atomic_store_explicit(&s_input_ring[idx], latency_us, memory_order_relaxed);
    atomic_fetch_add_explicit(&s_input_events_window, 1U, memory_order_relaxed);
    pt_telemetry_maybe_flush_on_hit();
}

__attribute__((visibility("hidden"))) void pt_telemetry_record_inproc_net(bool url_blocked, bool dns_blocked,
                                                                          bool mock200) {
    bool changed = false;
    if (url_blocked) {
        atomic_fetch_add_explicit(&s_inproc_url_blocked, 1ULL, memory_order_relaxed);
        changed = true;
    }
    if (dns_blocked) {
        atomic_fetch_add_explicit(&s_inproc_dns_blocked, 1ULL, memory_order_relaxed);
        changed = true;
    }
    if (mock200) {
        atomic_fetch_add_explicit(&s_inproc_mock200, 1ULL, memory_order_relaxed);
        changed = true;
    }
    if (changed) {
        pt_telemetry_maybe_flush_on_hit();
    }
}

__attribute__((visibility("hidden"))) void
pt_telemetry_record_net_flow(const char *host, uint16_t port, const char *path, uint8_t proto, uint8_t disposition,
                             uint8_t method_id, uint8_t source_layer, const char *matched_rule) {
    if (host == NULL || host[0] == '\0') {
        return;
    }
    if (!atomic_load_explicit(&s_shm_inited, memory_order_acquire) ||
        atomic_load_explicit(&s_shm_base, memory_order_acquire) == NULL ||
        (atomic_load_explicit(&s_flags, memory_order_relaxed) & PT_TELEMETRY_FLAG_SAFE_MODE) != 0U) {
        return;
    }

    struct timespec ts = {0, 0};
    (void)clock_gettime(CLOCK_REALTIME, &ts);
    uint64_t ts_ms = (ts.tv_sec > 0) ? ((uint64_t)ts.tv_sec * 1000ULL + (uint64_t)(ts.tv_nsec / 1000000L)) : 0ULL;

    os_unfair_lock_lock(&s_net_flow_lock);
    uint32_t slot = s_net_flow_head % PT_TELEMETRY_NET_FLOW_SLOTS;
    pt_telemetry_net_flow_t *entry = &s_net_flow_ring[slot];
    memset(entry, 0, sizeof(*entry));
    entry->flow_seq = ++s_net_flow_seq;
    entry->timestamp_ms = ts_ms;
    entry->port = port;
    entry->proto = proto;
    entry->disposition = disposition;
    entry->method_id = method_id;
    entry->source_layer = source_layer;
    strlcpy(entry->host, host, sizeof(entry->host));
    if (path != NULL && path[0] != '\0') {
        strlcpy(entry->path, path, sizeof(entry->path));
    }
    if (matched_rule != NULL && matched_rule[0] != '\0') {
        strlcpy(entry->matched_rule, matched_rule, sizeof(entry->matched_rule));
    }
    s_net_flow_head = (slot + 1U) % PT_TELEMETRY_NET_FLOW_SLOTS;
    if (s_net_flow_count < PT_TELEMETRY_NET_FLOW_SLOTS) {
        s_net_flow_count++;
    } else {
        s_net_flow_dropped++;
    }
    atomic_store_explicit(&s_net_flow_dirty, true, memory_order_release);
    os_unfair_lock_unlock(&s_net_flow_lock);

    atomic_store_explicit(&s_telemetry_dirty, true, memory_order_release);
}

__attribute__((visibility("hidden"))) void pt_telemetry_record_bridge_state(bool connected, bool increment_rpc) {
    atomic_store_explicit(&s_bridge_connected, connected ? 1U : 0U, memory_order_relaxed);
    if (increment_rpc) {
        atomic_fetch_add_explicit(&s_bridge_rpc_count, 1U, memory_order_relaxed);
    }
}

__attribute__((visibility("hidden"))) void pt_telemetry_maybe_flush_on_hit(void) {
    if (atomic_load_explicit(&s_shm_base, memory_order_relaxed) != NULL) {
        atomic_store_explicit(&s_telemetry_dirty, true, memory_order_release);
    }
}

__attribute__((visibility("hidden"))) void pt_telemetry_flush_now(void) {
    if (atomic_load_explicit(&s_shm_base, memory_order_relaxed) == NULL) {
        return;
    }
    atomic_store_explicit(&s_telemetry_dirty, false, memory_order_release);
    pt_telemetry_flush_internal(pt_continuous_ns_now(), true);
}

__attribute__((destructor)) static void pt_telemetry_shm_destructor(void) {
    if (s_telemetry_timer != NULL) {
        dispatch_source_cancel(s_telemetry_timer);
    }
    pt_telemetry_flush_now();
}
