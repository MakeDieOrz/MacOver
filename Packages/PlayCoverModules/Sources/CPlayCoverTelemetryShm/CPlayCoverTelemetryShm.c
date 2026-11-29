#include "CPlayCoverTelemetryShm.h"
#include <stdatomic.h>
#include <string.h>

#define PC_TELEMETRY_SHM_MAGIC 0x4D43544DU
#define PC_TELEMETRY_SHM_VERSION 1U
#define PC_TELEMETRY_SHM_SIZE 16384U
#define PC_TELEMETRY_SEQ_OFFSET 16U

bool pc_telemetry_seqlock_snapshot(const void *mapped_base,
                                   size_t mapped_len,
                                   void *out_copy,
                                   size_t out_len,
                                   int max_attempts) {
    if (mapped_base == NULL || out_copy == NULL ||
        mapped_len < PC_TELEMETRY_SHM_SIZE || out_len < PC_TELEMETRY_SHM_SIZE) {
        return false;
    }
    const _Atomic uint64_t *seq_ptr =
        (const _Atomic uint64_t *)((const uint8_t *)mapped_base + PC_TELEMETRY_SEQ_OFFSET);
    int attempts = (max_attempts > 0) ? max_attempts : 5;
    for (int i = 0; i < attempts; i++) {
        uint64_t seq1 = atomic_load_explicit(seq_ptr, memory_order_acquire);
        if ((seq1 & 1ULL) != 0ULL || seq1 == 0ULL) {
            continue;
        }
        memcpy(out_copy, mapped_base, PC_TELEMETRY_SHM_SIZE);
        atomic_thread_fence(memory_order_acquire);
        uint64_t seq2 = atomic_load_explicit(seq_ptr, memory_order_acquire);
        if (seq1 == seq2) {
            uint32_t magic = 0U;
            uint32_t version = 0U;
            memcpy(&magic, (const uint8_t *)out_copy, sizeof(uint32_t));
            memcpy(&version, (const uint8_t *)out_copy + 4U, sizeof(uint32_t));
            return (magic == PC_TELEMETRY_SHM_MAGIC && version == PC_TELEMETRY_SHM_VERSION);
        }
    }
    return false;
}
