#ifndef CPlayCoverTelemetryShm_h
#define CPlayCoverTelemetryShm_h

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Atomically snapshots a 16 KB `pt_telemetry_shm_v1_t` mapped buffer using
/// C11 acquire-fenced Seqlock validation. Returns true only when `seq` is
/// even and unchanged across the copy, `magic == 0x4D43544D`, and `version == 1`.
bool pc_telemetry_seqlock_snapshot(const void *mapped_base,
                                   size_t mapped_len,
                                   void *out_copy,
                                   size_t out_len,
                                   int max_attempts);

#ifdef __cplusplus
}
#endif

#endif
