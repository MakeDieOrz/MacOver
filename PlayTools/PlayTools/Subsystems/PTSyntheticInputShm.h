//
//  PTSyntheticInputShm.h
//  PlayTools
//
//  Stealth lock-free MAP_SHARED synthetic input command ring (Page 0) and
//  Seqlock-protected guest status / payment-guard feedback page (Page 1).
//  Pure C with hidden visibility only; zero ObjC classes or exported symbols.
//

#ifndef PTSyntheticInputShm_h
#define PTSyntheticInputShm_h

#include "CPlayCoverLumineShm.h"

#ifdef __cplusplus
extern "C" {
#endif

#ifndef PT_SYNTH_VISIBILITY
#define PT_SYNTH_VISIBILITY __attribute__((visibility("hidden")))
#endif

PT_SYNTH_VISIBILITY void pt_synthetic_input_shm_init(const char *bundle_id, const char *user_root);
PT_SYNTH_VISIBILITY bool pt_synthetic_input_get_shm_range(uintptr_t *out_base, uintptr_t *out_size);
PT_SYNTH_VISIBILITY bool pt_synthetic_input_poll_slot(pt_synth_input_slot_t *out_slot);
PT_SYNTH_VISIBILITY bool pt_synthetic_input_poll_slot_bytes(uint8_t *out_bytes, size_t capacity);
PT_SYNTH_VISIBILITY bool pt_synthetic_input_poll_slot_fields(uint64_t *out_seq,
                                                              uint32_t *out_flags,
                                                              uint8_t *out_desired_mode,
                                                              uint8_t *out_mouse_buttons,
                                                              float *out_dx,
                                                              float *out_dy,
                                                              float *out_wheel,
                                                              float *out_cursor_x,
                                                              float *out_cursor_y,
                                                              float *out_camera_scale,
                                                              uint8_t *out_key_count,
                                                              uint16_t *out_key_codes);
PT_SYNTH_VISIBILITY bool pt_synthetic_input_is_agent_active(void);
PT_SYNTH_VISIBILITY bool pt_synthetic_input_is_agent_active_at_ns(uint64_t now_ns);
PT_SYNTH_VISIBILITY uint64_t pt_synthetic_input_heartbeat_timeout_ns(void);
PT_SYNTH_VISIBILITY void pt_synthetic_input_publish_status(uint8_t actual_mode,
                                                           bool agent_attached,
                                                           uint64_t last_consumed_seq);
PT_SYNTH_VISIBILITY void pt_synthetic_input_trip_payment_guard(uint32_t reason, const char *detail);
PT_SYNTH_VISIBILITY bool pt_synthetic_input_init_with_buffer_for_testing(void *buffer, size_t length);
PT_SYNTH_VISIBILITY void pt_synthetic_input_reset_for_testing(void);

#ifdef __cplusplus
}
#endif

#endif /* PTSyntheticInputShm_h */
