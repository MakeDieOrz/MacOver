#ifndef CPlayCoverLumineShm_h
#define CPlayCoverLumineShm_h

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

bool pc_lumine_shm_init_file(int fd, int32_t host_pid, uint32_t generation);
bool pc_lumine_shm_write_slot(int fd, const pt_synth_input_slot_t *slot, bool set_active);
bool pc_lumine_shm_set_active(int fd, bool set_active);
bool pc_lumine_shm_touch_heartbeat(int fd);
bool pc_lumine_shm_read_guest_status(int fd, pt_synth_guest_page_t *out_guest, int max_attempts);

pt_synth_shm_v1_t *pc_lumine_shm_map(int fd);
void pc_lumine_shm_unmap(pt_synth_shm_v1_t *mapped);
bool pc_lumine_shm_init_mapped(pt_synth_shm_v1_t *mapped, int32_t host_pid, uint32_t generation);
bool pc_lumine_shm_write_slot_mapped(pt_synth_shm_v1_t *mapped, const pt_synth_input_slot_t *slot, bool set_active);
bool pc_lumine_shm_set_active_mapped(pt_synth_shm_v1_t *mapped, bool set_active);
bool pc_lumine_shm_touch_heartbeat_mapped(pt_synth_shm_v1_t *mapped);
bool pc_lumine_shm_read_guest_status_mapped(const pt_synth_shm_v1_t *mapped, pt_synth_guest_page_t *out_guest,
                                            int max_attempts);

bool pc_lumine_process_cdhash(int32_t pid, uint8_t out_cdhash[20]);

#ifdef __cplusplus
}
#endif

#endif /* CPlayCoverLumineShm_h */
