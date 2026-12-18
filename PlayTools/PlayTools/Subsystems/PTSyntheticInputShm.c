//
//  PTSyntheticInputShm.c
//  PlayTools
//
//  Pure-C zero-FD stealth shared-memory synthetic input transport & payment guard.
//

#include "PTSyntheticInputShm.h"
#include "PTDebugTrace.h"

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#ifdef PT_UNIT_TEST
static inline void pt_enter_internal_scope(void) {}
static inline void pt_leave_internal_scope(void) {}
#define pt_orig_open_nocancel open
#else
extern void pt_enter_internal_scope(void) __attribute__((visibility("hidden")));
extern void pt_leave_internal_scope(void) __attribute__((visibility("hidden")));
extern int pt_orig_open_nocancel(const char *, int, ...) __asm("_open$NOCANCEL");
#endif

static _Atomic(pt_synth_shm_v1_t *) s_synth_shm_base = NULL;
static _Atomic bool s_synth_inited = false;
static os_unfair_lock s_synth_path_lock = OS_UNFAIR_LOCK_INIT;
static char s_synth_shm_path[PATH_MAX] = {0};
static _Atomic uint64_t s_last_attach_attempt_ns = 0ULL;
static _Atomic uint64_t s_last_consumed_seq = 0ULL;
static _Atomic bool s_payment_guard_tripped = false;
static _Atomic uint32_t s_guard_tripped_generation = 0U;
static _Atomic uint64_t s_status_seq = 2ULL;

static uint64_t pt_synth_continuous_ns_now(void) {
    return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
}

static bool pt_is_valid_synth_bundle_id(const char *bundle_id) {
    if (bundle_id == NULL || bundle_id[0] == '\0' || bundle_id[0] == '.') {
        return false;
    }
    size_t len = strlen(bundle_id);
    if (len > 128U) {
        return false;
    }
    for (size_t i = 0; i < len; i++) {
        unsigned char ch = (unsigned char)bundle_id[i];
        bool ok = ((ch >= 'A' && ch <= 'Z') || (ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9') || ch == '.' ||
                   ch == '_' || ch == '-');
        if (!ok) {
            return false;
        }
        if (ch == '.' && i + 1 < len && bundle_id[i + 1] == '.') {
            return false;
        }
    }
    return true;
}

static void pt_synth_init_guest_page(pt_synth_shm_v1_t *base) {
    if (base == NULL) {
        return;
    }
    memset(&base->guest, 0, sizeof(base->guest));
    base->guest.magic = PT_SYNTH_SHM_MAGIC;
    base->guest.version = PT_SYNTH_SHM_VERSION;
    base->guest.guest_pid = (int32_t)getpid();
    base->guest.actual_mode = PT_SYNTH_MODE_OFF;
    base->guest.agent_attached = 0U;
    atomic_store_explicit(&s_status_seq, 2ULL, memory_order_release);
    atomic_thread_fence(memory_order_release);
    base->guest.status_seq = 2ULL;
}

__attribute__((visibility("hidden"))) bool pt_synthetic_input_try_attach(void) {
    if (atomic_load_explicit(&s_synth_shm_base, memory_order_acquire) != NULL) {
        return true;
    }
    char shm_path[PATH_MAX] = {0};
    os_unfair_lock_lock(&s_synth_path_lock);
    strlcpy(shm_path, s_synth_shm_path, sizeof(shm_path));
    os_unfair_lock_unlock(&s_synth_path_lock);
    if (shm_path[0] != '/') {
        return false;
    }

    pt_enter_internal_scope();
    bool mapped_ok = false;
    int fd = pt_orig_open_nocancel(shm_path, O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0);
    if (fd >= 0) {
        struct stat st;
        if (fstat(fd, &st) == 0 && S_ISREG(st.st_mode) && st.st_size >= (off_t)PT_SYNTH_SHM_SIZE) {
            void *mapped = mmap(NULL, PT_SYNTH_SHM_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
            if (mapped != MAP_FAILED && mapped != NULL) {
                pt_synth_shm_v1_t *base = (pt_synth_shm_v1_t *)mapped;
                pt_synth_init_guest_page(base);
                pt_synth_shm_v1_t *expected = NULL;
                if (atomic_compare_exchange_strong_explicit(&s_synth_shm_base, &expected, base, memory_order_release,
                                                            memory_order_relaxed)) {
                    mapped_ok = true;
                } else {
                    (void)munmap(mapped, PT_SYNTH_SHM_SIZE);
                    mapped_ok = true;
                }
            }
        }
        // Close immediately so FD enumeration sees zero extra file descriptors.
        close(fd);
    }
    pt_leave_internal_scope();

    if (mapped_ok) {
        PT_DEBUG_TRACE("synthetic_input", "attached stealth shm page=%p",
                       (void *)atomic_load_explicit(&s_synth_shm_base, memory_order_relaxed));
    }
    return mapped_ok;
}

__attribute__((visibility("hidden"))) void pt_synthetic_input_shm_init(const char *bundle_id, const char *user_root) {
    if (atomic_exchange_explicit(&s_synth_inited, true, memory_order_acq_rel)) {
        return;
    }
    if (user_root == NULL || user_root[0] != '/' || !pt_is_valid_synth_bundle_id(bundle_id)) {
        return;
    }

    char shm_path[PATH_MAX];
    int sn = snprintf(shm_path, sizeof(shm_path), "%s/Library/Containers/app.makedie.MacOver/SyntheticInput/%s.shm",
                      user_root, bundle_id);
    if (sn <= 0 || (size_t)sn >= sizeof(shm_path)) {
        return;
    }

    os_unfair_lock_lock(&s_synth_path_lock);
    strlcpy(s_synth_shm_path, shm_path, sizeof(s_synth_shm_path));
    os_unfair_lock_unlock(&s_synth_path_lock);
    atomic_store_explicit(&s_last_attach_attempt_ns, pt_synth_continuous_ns_now(), memory_order_relaxed);
    (void)pt_synthetic_input_try_attach();
}

__attribute__((visibility("hidden"))) bool pt_synthetic_input_get_shm_range(uintptr_t *out_base, uintptr_t *out_size) {
    pt_synth_shm_v1_t *base = atomic_load_explicit(&s_synth_shm_base, memory_order_acquire);
    if (base == NULL) {
        return false;
    }
    if (out_base != NULL) {
        *out_base = (uintptr_t)base;
    }
    if (out_size != NULL) {
        *out_size = (uintptr_t)PT_SYNTH_SHM_SIZE;
    }
    return true;
}

__attribute__((visibility("hidden"))) bool pt_synthetic_input_poll_slot(pt_synth_input_slot_t *out_slot) {
    if (out_slot == NULL) {
        return false;
    }
    pt_synth_shm_v1_t *base = atomic_load_explicit(&s_synth_shm_base, memory_order_acquire);
    if (base == NULL) {
        return false;
    }

    uint32_t magic = base->host.magic;
    uint32_t version = base->host.version;
    if (magic != PT_SYNTH_SHM_MAGIC || version != PT_SYNTH_SHM_VERSION) {
        return false;
    }

    atomic_thread_fence(memory_order_acquire);
    uint64_t write_idx = base->host.write_index;
    uint64_t last_seen = atomic_load_explicit(&s_last_consumed_seq, memory_order_relaxed);
    if (write_idx == 0ULL || write_idx == last_seen) {
        return false;
    }

    uint64_t slot_index = (write_idx - 1ULL) & (uint64_t)(PT_SYNTH_RING_SLOTS - 1U);
    pt_synth_input_slot_t candidate;
    memcpy(&candidate, &base->host.slots[slot_index], sizeof(candidate));
    atomic_thread_fence(memory_order_acquire);

    if (candidate.seq != write_idx) {
        return false;
    }

    // Re-arm if host started a newer generation after a previous guard trip.
    if (atomic_load_explicit(&s_payment_guard_tripped, memory_order_acquire)) {
        uint32_t tripped_gen = atomic_load_explicit(&s_guard_tripped_generation, memory_order_relaxed);
        if (candidate.generation != tripped_gen && (candidate.flags & PT_SYNTH_CMD_FLAG_ACTIVE) != 0U) {
            atomic_store_explicit(&s_payment_guard_tripped, false, memory_order_release);
            uint64_t next_even = atomic_fetch_add_explicit(&s_status_seq, 2ULL, memory_order_acq_rel) + 2ULL;
            base->guest.status_seq = next_even - 1ULL;
            atomic_thread_fence(memory_order_release);
            base->guest.guard_trip_reason = PT_SYNTH_GUARD_NONE;
            memset(base->guest.guard_trip_detail, 0, sizeof(base->guest.guard_trip_detail));
            atomic_thread_fence(memory_order_release);
            base->guest.status_seq = next_even;
        }
    }

    atomic_store_explicit(&s_last_consumed_seq, write_idx, memory_order_relaxed);
    *out_slot = candidate;
    return true;
}

__attribute__((visibility("hidden"))) bool pt_synthetic_input_poll_slot_bytes(uint8_t *out_bytes, size_t capacity) {
    if (out_bytes == NULL || capacity < sizeof(pt_synth_input_slot_t)) {
        return false;
    }
    pt_synth_input_slot_t slot;
    if (!pt_synthetic_input_poll_slot(&slot)) {
        return false;
    }
    memcpy(out_bytes, &slot, sizeof(slot));
    return true;
}

__attribute__((visibility("hidden"))) bool
pt_synthetic_input_poll_slot_fields(uint64_t *out_seq, uint32_t *out_flags, uint8_t *out_desired_mode,
                                    uint8_t *out_mouse_buttons, float *out_dx, float *out_dy, float *out_wheel,
                                    float *out_cursor_x, float *out_cursor_y, float *out_camera_scale,
                                    uint8_t *out_key_count, uint16_t *out_key_codes) {
    pt_synth_input_slot_t slot;
    if (!pt_synthetic_input_poll_slot(&slot)) {
        return false;
    }
    if (out_seq != NULL) {
        *out_seq = slot.seq;
    }
    if (out_flags != NULL) {
        *out_flags = slot.flags;
    }
    if (out_desired_mode != NULL) {
        *out_desired_mode = slot.desired_mode;
    }
    if (out_mouse_buttons != NULL) {
        *out_mouse_buttons = slot.mouse_buttons;
    }
    if (out_dx != NULL) {
        *out_dx = slot.dx;
    }
    if (out_dy != NULL) {
        *out_dy = slot.dy;
    }
    if (out_wheel != NULL) {
        *out_wheel = slot.wheel;
    }
    if (out_cursor_x != NULL) {
        *out_cursor_x = slot.cursor_norm_x;
    }
    if (out_cursor_y != NULL) {
        *out_cursor_y = slot.cursor_norm_y;
    }
    if (out_camera_scale != NULL) {
        *out_camera_scale = slot.camera_scale;
    }
    uint8_t count = slot.key_count <= PT_SYNTH_MAX_KEYS ? slot.key_count : (uint8_t)PT_SYNTH_MAX_KEYS;
    if (out_key_count != NULL) {
        *out_key_count = count;
    }
    if (out_key_codes != NULL && count > 0U) {
        memcpy(out_key_codes, slot.key_codes, (size_t)count * sizeof(uint16_t));
    }
    return true;
}

__attribute__((visibility("hidden"))) uint64_t pt_synthetic_input_heartbeat_timeout_ns(void) {
    return PT_SYNTH_HEARTBEAT_TIMEOUT_NS;
}

__attribute__((visibility("hidden"))) bool pt_synthetic_input_is_agent_active_at_ns(uint64_t now_ns) {
    pt_synth_shm_v1_t *base = atomic_load_explicit(&s_synth_shm_base, memory_order_acquire);
    if (base == NULL) {
        if (atomic_load_explicit(&s_synth_inited, memory_order_acquire)) {
            uint64_t last_ns = atomic_load_explicit(&s_last_attach_attempt_ns, memory_order_relaxed);
            if (now_ns >= last_ns + 1000000000ULL &&
                atomic_compare_exchange_strong_explicit(&s_last_attach_attempt_ns, &last_ns, now_ns,
                                                        memory_order_relaxed, memory_order_relaxed)) {
                (void)pt_synthetic_input_try_attach();
                base = atomic_load_explicit(&s_synth_shm_base, memory_order_acquire);
            }
        }
        if (base == NULL) {
            return false;
        }
    }
    if (base->host.magic != PT_SYNTH_SHM_MAGIC || base->host.version != PT_SYNTH_SHM_VERSION) {
        return false;
    }
    atomic_thread_fence(memory_order_acquire);
    if (base->host.active == 0U) {
        return false;
    }
    if (atomic_load_explicit(&s_payment_guard_tripped, memory_order_acquire)) {
        uint32_t tripped_gen = atomic_load_explicit(&s_guard_tripped_generation, memory_order_relaxed);
        if (base->host.generation == tripped_gen) {
            return false;
        }
    }
    uint64_t hb_ns = base->host.heartbeat_ns;
    if (hb_ns == 0ULL) {
        return false;
    }
    uint64_t elapsed_ns = (now_ns > hb_ns) ? (now_ns - hb_ns) : 0ULL;
    if (elapsed_ns > PT_SYNTH_HEARTBEAT_TIMEOUT_NS) {
        return false;
    }
    return true;
}

__attribute__((visibility("hidden"))) bool pt_synthetic_input_is_agent_active(void) {
    return pt_synthetic_input_is_agent_active_at_ns(pt_synth_continuous_ns_now());
}

__attribute__((visibility("hidden"))) void pt_synthetic_input_publish_status(uint8_t actual_mode, bool agent_attached,
                                                                             uint64_t last_consumed_seq) {
    pt_synth_shm_v1_t *base = atomic_load_explicit(&s_synth_shm_base, memory_order_acquire);
    if (base == NULL) {
        return;
    }

    uint64_t next_even = atomic_fetch_add_explicit(&s_status_seq, 2ULL, memory_order_acq_rel) + 2ULL;
    base->guest.status_seq = next_even - 1ULL;
    atomic_thread_fence(memory_order_release);

    base->guest.magic = PT_SYNTH_SHM_MAGIC;
    base->guest.version = PT_SYNTH_SHM_VERSION;
    base->guest.guest_pid = (int32_t)getpid();
    base->guest.last_consumed_seq = last_consumed_seq;
    base->guest.last_update_ns = pt_synth_continuous_ns_now();
    base->guest.actual_mode = actual_mode;
    base->guest.agent_attached = agent_attached ? 1U : 0U;

    atomic_thread_fence(memory_order_release);
    base->guest.status_seq = next_even;
}

__attribute__((visibility("hidden"))) void pt_synthetic_input_trip_payment_guard(uint32_t reason, const char *detail) {
    pt_synth_shm_v1_t *base = atomic_load_explicit(&s_synth_shm_base, memory_order_acquire);
    if (base == NULL) {
        return;
    }

    uint32_t current_gen = base->host.generation;
    atomic_store_explicit(&s_guard_tripped_generation, current_gen, memory_order_relaxed);
    atomic_store_explicit(&s_payment_guard_tripped, true, memory_order_release);

    uint64_t next_even = atomic_fetch_add_explicit(&s_status_seq, 2ULL, memory_order_acq_rel) + 2ULL;
    base->guest.status_seq = next_even - 1ULL;
    atomic_thread_fence(memory_order_release);

    base->guest.magic = PT_SYNTH_SHM_MAGIC;
    base->guest.version = PT_SYNTH_SHM_VERSION;
    base->guest.guest_pid = (int32_t)getpid();
    base->guest.guard_trip_reason = reason;
    base->guest.guard_trip_generation = (uint64_t)current_gen;
    base->guest.guard_trip_timestamp_ns = pt_synth_continuous_ns_now();
    memset(base->guest.guard_trip_detail, 0, sizeof(base->guest.guard_trip_detail));
    if (detail != NULL) {
        strlcpy(base->guest.guard_trip_detail, detail, sizeof(base->guest.guard_trip_detail));
    }

    atomic_thread_fence(memory_order_release);
    base->guest.status_seq = next_even;
    PT_DEBUG_TRACE("synthetic_input", "payment guard tripped reason=%u detail=%s", reason,
                   detail != NULL ? detail : "");
}

__attribute__((visibility("hidden"))) bool pt_synthetic_input_init_with_buffer_for_testing(void *buffer,
                                                                                           size_t length) {
    if (buffer == NULL || length < PT_SYNTH_SHM_SIZE) {
        return false;
    }
    pt_synth_shm_v1_t *base = (pt_synth_shm_v1_t *)buffer;
    pt_synth_init_guest_page(base);
    atomic_store_explicit(&s_last_consumed_seq, 0ULL, memory_order_release);
    atomic_store_explicit(&s_payment_guard_tripped, false, memory_order_release);
    atomic_store_explicit(&s_guard_tripped_generation, 0U, memory_order_release);
    atomic_store_explicit(&s_synth_shm_base, base, memory_order_release);
    atomic_store_explicit(&s_synth_inited, true, memory_order_release);
    return true;
}

__attribute__((visibility("hidden"))) void pt_synthetic_input_reset_for_testing(void) {
    atomic_store_explicit(&s_synth_shm_base, NULL, memory_order_release);
    atomic_store_explicit(&s_synth_inited, false, memory_order_release);
    os_unfair_lock_lock(&s_synth_path_lock);
    s_synth_shm_path[0] = '\0';
    os_unfair_lock_unlock(&s_synth_path_lock);
    atomic_store_explicit(&s_last_attach_attempt_ns, 0ULL, memory_order_release);
    atomic_store_explicit(&s_last_consumed_seq, 0ULL, memory_order_release);
    atomic_store_explicit(&s_payment_guard_tripped, false, memory_order_release);
    atomic_store_explicit(&s_guard_tripped_generation, 0U, memory_order_release);
    atomic_store_explicit(&s_status_seq, 2ULL, memory_order_release);
}
