#include "CPlayCoverLumineShm.h"

#include <errno.h>
#include <sched.h>
#include <stdatomic.h>
#include <stddef.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

static uint64_t pc_lumine_monotonic_ns_now(void) {
    return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
}

pt_synth_shm_v1_t *pc_lumine_shm_map(int fd) {
    if (fd < 0) {
        return NULL;
    }
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size < (off_t)PT_SYNTH_SHM_SIZE) {
        return NULL;
    }
    void *mapped = mmap(NULL, PT_SYNTH_SHM_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (mapped == MAP_FAILED || mapped == NULL) {
        return NULL;
    }
    return (pt_synth_shm_v1_t *)mapped;
}

void pc_lumine_shm_unmap(pt_synth_shm_v1_t *mapped) {
    if (mapped != NULL) {
        (void)munmap(mapped, PT_SYNTH_SHM_SIZE);
    }
}

bool pc_lumine_shm_init_mapped(pt_synth_shm_v1_t *mapped, int32_t host_pid, uint32_t generation) {
    if (mapped == NULL) {
        return false;
    }
    memset(&mapped->host, 0, sizeof(mapped->host));
    mapped->host.host_pid = host_pid;
    mapped->host.active = 0U;
    mapped->host.write_index = 0ULL;
    mapped->host.generation = generation;
    atomic_thread_fence(memory_order_release);
    mapped->host.magic = PT_SYNTH_SHM_MAGIC;
    mapped->host.version = PT_SYNTH_SHM_VERSION;
    atomic_thread_fence(memory_order_release);
    return true;
}

bool pc_lumine_shm_write_slot_mapped(pt_synth_shm_v1_t *mapped, const pt_synth_input_slot_t *slot, bool set_active) {
    if (mapped == NULL || slot == NULL || slot->seq == 0ULL) {
        return false;
    }
    if (mapped->host.magic != PT_SYNTH_SHM_MAGIC || mapped->host.version != PT_SYNTH_SHM_VERSION) {
        return false;
    }

    uint64_t slot_index = (slot->seq - 1ULL) & (uint64_t)(PT_SYNTH_RING_SLOTS - 1U);
    mapped->host.slots[slot_index] = *slot;
    atomic_thread_fence(memory_order_release);

    mapped->host.generation = slot->generation;
    mapped->host.write_index = slot->seq;
    mapped->host.heartbeat_ns = set_active ? pc_lumine_monotonic_ns_now() : 0ULL;
    atomic_thread_fence(memory_order_release);
    mapped->host.active = set_active ? 1U : 0U;
    atomic_thread_fence(memory_order_release);
    return true;
}

bool pc_lumine_shm_set_active_mapped(pt_synth_shm_v1_t *mapped, bool set_active) {
    if (mapped == NULL) {
        return false;
    }
    if (mapped->host.magic != PT_SYNTH_SHM_MAGIC || mapped->host.version != PT_SYNTH_SHM_VERSION) {
        return false;
    }

    if (set_active) {
        mapped->host.heartbeat_ns = pc_lumine_monotonic_ns_now();
        atomic_thread_fence(memory_order_release);
        mapped->host.active = 1U;
        atomic_thread_fence(memory_order_release);
        return true;
    }

    mapped->host.active = 0U;
    atomic_thread_fence(memory_order_release);
    mapped->host.heartbeat_ns = 0ULL;
    atomic_thread_fence(memory_order_release);
    return true;
}

bool pc_lumine_shm_touch_heartbeat_mapped(pt_synth_shm_v1_t *mapped) {
    if (mapped == NULL) {
        return false;
    }
    if (mapped->host.magic != PT_SYNTH_SHM_MAGIC || mapped->host.version != PT_SYNTH_SHM_VERSION ||
        mapped->host.active == 0U) {
        return false;
    }
    mapped->host.heartbeat_ns = pc_lumine_monotonic_ns_now();
    atomic_thread_fence(memory_order_release);
    return true;
}

bool pc_lumine_shm_read_guest_status_mapped(const pt_synth_shm_v1_t *mapped, pt_synth_guest_page_t *out_guest,
                                            int max_attempts) {
    if (mapped == NULL || out_guest == NULL) {
        return false;
    }

    const volatile pt_synth_guest_page_t *vg = (const volatile pt_synth_guest_page_t *)&mapped->guest;
    const size_t copy_bytes = offsetof(pt_synth_guest_page_t, _page1_pad);
    int attempts = (max_attempts < 1) ? 1 : ((max_attempts > 16) ? 16 : max_attempts);

    for (int i = 0; i < attempts; i++) {
        uint64_t seq1 = vg->status_seq;
        atomic_thread_fence(memory_order_acquire);
        if ((seq1 & 1ULL) != 0ULL || seq1 == 0ULL) {
            sched_yield();
            continue;
        }

        pt_synth_guest_page_t candidate;
        memset(&candidate, 0, sizeof(candidate));
        memcpy(&candidate, (const void *)&mapped->guest, copy_bytes);
        atomic_thread_fence(memory_order_acquire);

        uint64_t seq2 = vg->status_seq;
        if (seq1 == seq2 && candidate.status_seq == seq1) {
            if (candidate.magic == PT_SYNTH_SHM_MAGIC && candidate.version == PT_SYNTH_SHM_VERSION) {
                candidate.guard_trip_detail[PT_SYNTH_DETAIL_CAP - 1U] = '\0';
                *out_guest = candidate;
                return true;
            }
            return false;
        }
        sched_yield();
    }
    return false;
}

#define PC_CS_OPS_CDHASH 5U
extern int csops(pid_t pid, unsigned int ops, void *useraddr, size_t usersize);

bool pc_lumine_process_cdhash(int32_t pid, uint8_t out_cdhash[20]) {
    if (pid <= 0 || out_cdhash == NULL) {
        return false;
    }
    uint8_t buf[20];
    memset(buf, 0, sizeof(buf));
    if (csops((pid_t)pid, PC_CS_OPS_CDHASH, buf, sizeof(buf)) != 0) {
        return false;
    }
    memcpy(out_cdhash, buf, sizeof(buf));
    return true;
}
