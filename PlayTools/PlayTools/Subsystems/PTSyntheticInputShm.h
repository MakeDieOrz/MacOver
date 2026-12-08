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

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define PT_SYNTH_SHM_MAGIC 0x4D435349U
#define PT_SYNTH_SHM_VERSION 1U
#define PT_SYNTH_SHM_SIZE 8192U
#define PT_SYNTH_PAGE_SIZE 4096U
#define PT_SYNTH_RING_SLOTS 32U
#define PT_SYNTH_MAX_KEYS 16U
#define PT_SYNTH_DETAIL_CAP 128U
#define PT_SYNTH_HEARTBEAT_TIMEOUT_NS 800000000ULL

#define PT_SYNTH_CMD_FLAG_ACTIVE (1U << 0)
#define PT_SYNTH_CMD_FLAG_RELEASE_ALL (1U << 1)
#define PT_SYNTH_CMD_FLAG_LINEAR_CAMERA (1U << 2)
#define PT_SYNTH_CMD_FLAG_HAS_CURSOR_POS (1U << 3)
#define PT_SYNTH_CMD_FLAG_END_CAMERA_SWIPE (1U << 4)

#define PT_SYNTH_MODE_OFF 0U
#define PT_SYNTH_MODE_CAMERA_ROTATE 1U
#define PT_SYNTH_MODE_ARBITRARY_CLICK 2U
#define PT_SYNTH_MODE_TEXT_INPUT 3U
#define PT_SYNTH_MODE_EDITOR 4U

#define PT_SYNTH_GUARD_NONE 0U
#define PT_SYNTH_GUARD_STOREKIT 1U
#define PT_SYNTH_GUARD_APPLE_AUTH 2U
#define PT_SYNTH_GUARD_PAYMENT_WEBVIEW 3U
#define PT_SYNTH_GUARD_HIGH_RISK_ALERT 4U

typedef struct {
    uint64_t seq;
    uint64_t timestamp_ns;
    uint32_t flags;
    uint8_t desired_mode;
    uint8_t mouse_buttons;
    uint8_t key_count;
    uint8_t _pad0;
    float dx;
    float dy;
    float wheel;
    float cursor_norm_x;
    float cursor_norm_y;
    float camera_scale;
    uint16_t key_codes[PT_SYNTH_MAX_KEYS];
    uint32_t generation;
    uint8_t _reserved[12];
} pt_synth_input_slot_t;

_Static_assert(sizeof(pt_synth_input_slot_t) == 96U, "pt_synth_input_slot_t size mismatch");

typedef struct {
    uint32_t magic;
    uint32_t version;
    int32_t host_pid;
    uint32_t active;
    uint64_t write_index;
    uint32_t generation;
    uint32_t _pad_hdr;
    uint64_t heartbeat_ns;
    uint8_t _hdr_reserved[24];
    pt_synth_input_slot_t slots[PT_SYNTH_RING_SLOTS];
    uint8_t _page0_pad[960];
} pt_synth_host_page_t;

_Static_assert(sizeof(pt_synth_host_page_t) == PT_SYNTH_PAGE_SIZE, "pt_synth_host_page_t size mismatch");

typedef struct {
    uint32_t magic;
    uint32_t version;
    int32_t guest_pid;
    uint32_t _pad0;
    uint64_t status_seq;
    uint64_t last_consumed_seq;
    uint64_t last_update_ns;
    uint8_t actual_mode;
    uint8_t agent_attached;
    uint16_t _pad1;
    uint32_t guard_trip_reason;
    uint64_t guard_trip_generation;
    uint64_t guard_trip_timestamp_ns;
    char guard_trip_detail[PT_SYNTH_DETAIL_CAP];
    uint8_t _page1_pad[3904];
} pt_synth_guest_page_t;

_Static_assert(sizeof(pt_synth_guest_page_t) == PT_SYNTH_PAGE_SIZE, "pt_synth_guest_page_t size mismatch");

typedef struct {
    pt_synth_host_page_t host;
    pt_synth_guest_page_t guest;
} pt_synth_shm_v1_t;

_Static_assert(sizeof(pt_synth_shm_v1_t) == PT_SYNTH_SHM_SIZE, "pt_synth_shm_v1_t size mismatch");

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
