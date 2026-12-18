//
//  PTSystemSpooferMachVM.m
//  PlayTools
//

#import "PTSystemSpooferInternal.h"
#import "PTFSInternal.h"
#import "PTDyldInternal.h"
#import "PTSvcInternal.h"
#include <mach/mach_vm.h>
#include <sys/mman.h>

extern size_t os_proc_available_memory(void);

static uint64_t pt_compute_spoofed_available_memory_with_footprint(uint64_t footprint) {
    uint64_t limit = (pt_get_spoofed_physical_memory() * 65ULL) / 100ULL;
    limit &= ~(16384ULL - 1ULL);
    uint64_t floor_bytes = 128ULL << 20;
    if (limit > footprint + floor_bytes) {
        return (limit - footprint) & ~(16384ULL - 1ULL);
    }
    return floor_bytes;
}

__attribute__((visibility("hidden"))) uint64_t pt_compute_spoofed_available_memory(void) {
    uint64_t limit = ((pt_get_spoofed_physical_memory() * 65ULL) / 100ULL) & ~(16384ULL - 1ULL);
    task_vm_info_data_t vm_info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vm_info, &count) == KERN_SUCCESS &&
        count >= TASK_VM_INFO_REV1_COUNT) {
        return pt_compute_spoofed_available_memory_with_footprint((uint64_t)vm_info.phys_footprint);
    }
    return (limit / 2ULL) & ~(16384ULL - 1ULL);
}

static size_t pt_os_proc_available_memory(void) {
    if (pt_is_bypass_enabled() &&
        !pt_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return (size_t)pt_compute_spoofed_available_memory();
    }
    return os_proc_available_memory();
}

#define PT_SHADOW_DYLD_SLAB_COUNT 32
#define PT_SHADOW_DYLD_MIN_CAP 1024U
#define PT_SHADOW_DYLD_RETIRED_CAP 128U

static os_unfair_lock s_shadow_dyld_lock = OS_UNFAIR_LOCK_INIT;
static struct dyld_all_image_infos s_shadow_dyld_infos;
static uint32_t s_shadow_dyld_real_count = 0;
static uintptr_t s_shadow_dyld_real_uuid_count = 0;
static uint64_t s_shadow_dyld_real_ts = 0;
static struct dyld_image_info *s_shadow_dyld_slabs[PT_SHADOW_DYLD_SLAB_COUNT] = {0};
static size_t s_shadow_dyld_slab_caps[PT_SHADOW_DYLD_SLAB_COUNT] = {0};
static struct dyld_uuid_info *s_shadow_uuid_slabs[PT_SHADOW_DYLD_SLAB_COUNT] = {0};
static size_t s_shadow_uuid_slab_caps[PT_SHADOW_DYLD_SLAB_COUNT] = {0};
static uint32_t s_shadow_dyld_slab_idx = 0;
static uint32_t s_shadow_dyld_max_count = 0;
static uintptr_t s_shadow_uuid_max_count = 0;
static BOOL s_shadow_dyld_initialized = NO;
static _Atomic bool s_shadow_dyld_ready_atomic = false;
static _Atomic uint32_t s_pt_suspended_other_threads = 0;

__attribute__((visibility("hidden")))
BOOL pt_other_threads_may_be_suspended(void) {
    return atomic_load_explicit(&s_pt_suspended_other_threads, memory_order_acquire) > 0U;
}

static os_unfair_lock s_suspended_threads_lock = OS_UNFAIR_LOCK_INIT;
#define PT_SUSPENDED_THREADS_CAP 256U
typedef struct {
    thread_act_t port;
    uint32_t count;
} pt_suspended_thread_slot_t;
static pt_suspended_thread_slot_t s_suspended_thread_slots[PT_SUSPENDED_THREADS_CAP] = {0};

static void pt_recount_suspended_threads_locked(void) {
    uint32_t total = 0U;
    mach_port_t self_task = mach_task_self();
    for (size_t i = 0; i < PT_SUSPENDED_THREADS_CAP; i++) {
        if (s_suspended_thread_slots[i].count == 0U) {
            continue;
        }
        mach_port_type_t ptype = 0;
        if (mach_port_type(self_task, s_suspended_thread_slots[i].port, &ptype) != KERN_SUCCESS ||
            (ptype & MACH_PORT_TYPE_DEAD_NAME) != 0 ||
            (ptype & MACH_PORT_TYPE_SEND) == 0) {
            s_suspended_thread_slots[i].port = MACH_PORT_NULL;
            s_suspended_thread_slots[i].count = 0U;
            continue;
        }
        total += s_suspended_thread_slots[i].count;
    }
    atomic_store_explicit(&s_pt_suspended_other_threads, total, memory_order_release);
}

static void pt_track_suspended_thread(thread_act_t target_act, int delta, BOOL remove_all) {
    if (!MACH_PORT_VALID(target_act)) {
        return;
    }
    os_unfair_lock_lock(&s_suspended_threads_lock);
    ssize_t match = -1;
    ssize_t free_idx = -1;
    for (size_t i = 0; i < PT_SUSPENDED_THREADS_CAP; i++) {
        if (s_suspended_thread_slots[i].count == 0U) {
            if (free_idx < 0) {
                free_idx = (ssize_t)i;
            }
        } else if (s_suspended_thread_slots[i].port == target_act) {
            match = (ssize_t)i;
            break;
        }
    }
    if (match >= 0) {
        if (remove_all) {
            s_suspended_thread_slots[match].port = MACH_PORT_NULL;
            s_suspended_thread_slots[match].count = 0U;
        } else if (delta > 0) {
            s_suspended_thread_slots[match].count++;
        } else if (delta < 0) {
            if (s_suspended_thread_slots[match].count > 0U) {
                s_suspended_thread_slots[match].count--;
            }
            if (s_suspended_thread_slots[match].count == 0U) {
                s_suspended_thread_slots[match].port = MACH_PORT_NULL;
            }
        }
    } else if (!remove_all && delta > 0 && free_idx >= 0) {
        s_suspended_thread_slots[free_idx].port = target_act;
        s_suspended_thread_slots[free_idx].count = 1U;
    }
    pt_recount_suspended_threads_locked();
    os_unfair_lock_unlock(&s_suspended_threads_lock);
}

static kern_return_t pt_thread_suspend(thread_act_t target_act) {
    thread_act_t self_thr = pthread_mach_thread_np(pthread_self());
    BOOL is_other = (MACH_PORT_VALID(target_act) && target_act != self_thr);
    if (is_other) {
        pt_track_suspended_thread(target_act, +1, NO);
    }
    kern_return_t kr = thread_suspend(target_act);
    if (is_other && kr != KERN_SUCCESS) {
        pt_track_suspended_thread(target_act, -1, NO);
    }
    return kr;
}

static kern_return_t pt_thread_resume(thread_act_t target_act) {
    thread_act_t self_thr = pthread_mach_thread_np(pthread_self());
    BOOL is_other = (MACH_PORT_VALID(target_act) && target_act != self_thr);
    kern_return_t kr = thread_resume(target_act);
    if (is_other && kr == KERN_SUCCESS) {
        pt_track_suspended_thread(target_act, -1, NO);
    }
    return kr;
}

static kern_return_t pt_thread_terminate(thread_act_t target_act) {
    thread_act_t self_thr = pthread_mach_thread_np(pthread_self());
    if (MACH_PORT_VALID(target_act) && target_act != self_thr) {
        pt_track_suspended_thread(target_act, 0, YES);
    }
    return thread_terminate(target_act);
}
static uint64_t s_shadow_dyld_reg_gen = UINT64_MAX;
static void *s_shadow_dyld_retired_bufs[PT_SHADOW_DYLD_RETIRED_CAP] = {0};
static uint32_t s_shadow_dyld_retired_count = 0;
static uint32_t s_shadow_dyld_retired_ring_idx = 0;

static inline void pt_retire_shadow_dyld_buf(void *buf) {
    if (buf == NULL) {
        return;
    }
    if (s_shadow_dyld_retired_count < PT_SHADOW_DYLD_RETIRED_CAP) {
        s_shadow_dyld_retired_bufs[s_shadow_dyld_retired_count++] = buf;
    } else {
        free(s_shadow_dyld_retired_bufs[s_shadow_dyld_retired_ring_idx]);
        s_shadow_dyld_retired_bufs[s_shadow_dyld_retired_ring_idx] = buf;
        s_shadow_dyld_retired_ring_idx =
            (s_shadow_dyld_retired_ring_idx + 1U) % PT_SHADOW_DYLD_RETIRED_CAP;
    }
}

static inline size_t pt_round_up_dyld_cap(size_t needed) {
    size_t cap = PT_SHADOW_DYLD_MIN_CAP;
    while (cap < needed && cap <= (SIZE_MAX / 2U)) {
        cap <<= 1U;
    }
    return (cap < needed) ? needed : cap;
}

static inline natural_t pt_scale_vm_page_count(natural_t count, uint64_t spoof_pages, uint64_t total_pages) {
    uint64_t scaled = ((uint64_t)count * spoof_pages) / total_pages;
    return (scaled > UINT32_MAX) ? UINT32_MAX : (natural_t)scaled;
}

static inline uint64_t pt_scale_vm_page_count64(uint64_t count, uint64_t spoof_pages, uint64_t total_pages) {
    __uint128_t scaled = ((__uint128_t)count * (__uint128_t)spoof_pages) / (__uint128_t)total_pages;
    return (scaled > UINT64_MAX) ? UINT64_MAX : (uint64_t)scaled;
}

#define PT_FIELD_FITS(T, f, bytes) ((bytes) >= offsetof(T, f) + sizeof(((T *)0)->f))
#define PT_SET_IF_FITS(ptr, T, f, bytes, val) do { if (PT_FIELD_FITS(T, f, bytes)) { (ptr)->f = (val); } } while (0)
#define PT_SCALE_IF_FITS(ptr, T, f, bytes, sp, tp) do { \
    if (PT_FIELD_FITS(T, f, bytes)) { (ptr)->f = pt_scale_vm_page_count((ptr)->f, (sp), (tp)); } \
} while (0)
#define PT_SCALE_COMMON_VM_STATS(T, v, bytes, sp, tp) do { \
    (v)->free_count = pt_scale_vm_page_count((v)->free_count, (sp), (tp)); \
    (v)->active_count = pt_scale_vm_page_count((v)->active_count, (sp), (tp)); \
    (v)->inactive_count = pt_scale_vm_page_count((v)->inactive_count, (sp), (tp)); \
    (v)->wire_count = pt_scale_vm_page_count((v)->wire_count, (sp), (tp)); \
    PT_SCALE_IF_FITS((v), T, purgeable_count, (bytes), (sp), (tp)); \
    PT_SCALE_IF_FITS((v), T, speculative_count, (bytes), (sp), (tp)); \
} while (0)

static BOOL pt_vm_stats_calc_pages(natural_t f, natural_t a, natural_t i, natural_t w,
                                   uint64_t extra_pages,
                                   uint64_t *out_spoof, uint64_t *out_total) {
    uint64_t page_sz = (vm_page_size > 0) ? (uint64_t)vm_page_size : 16384ULL;
    uint64_t spoof_pages = pt_get_active_device_profile()->ram_bytes / page_sz;
    uint64_t total_pages = (uint64_t)f + (uint64_t)a + (uint64_t)i + (uint64_t)w + extra_pages;
    if (out_spoof != NULL) *out_spoof = spoof_pages;
    if (out_total != NULL) *out_total = total_pages;
    return (spoof_pages > 0 && total_pages > 0 && total_pages != spoof_pages);
}

__attribute__((visibility("hidden"))) void pt_sanitize_host_basic_info_buf(host_basic_info_data_t *info, size_t out_bytes) {
    if (info == NULL) {
        return;
    }
    const pt_device_profile_t *profile = pt_get_active_device_profile();
    integer_t spoof_cores = (integer_t)profile->cores;
    uint64_t spoof_ram = profile->ram_bytes;
    natural_t mem32 = (natural_t)((spoof_ram > 0x80000000ULL) ? 0x80000000ULL : spoof_ram);
    PT_SET_IF_FITS(info, host_basic_info_data_t, max_cpus, out_bytes, spoof_cores);
    PT_SET_IF_FITS(info, host_basic_info_data_t, avail_cpus, out_bytes, spoof_cores);
    PT_SET_IF_FITS(info, host_basic_info_data_t, memory_size, out_bytes, mem32);
    PT_SET_IF_FITS(info, host_basic_info_data_t, cpu_subtype, out_bytes, pt_get_spoofed_cpu_subtype(profile));
    PT_SET_IF_FITS(info, host_basic_info_data_t, physical_cpu, out_bytes, spoof_cores);
    PT_SET_IF_FITS(info, host_basic_info_data_t, physical_cpu_max, out_bytes, spoof_cores);
    PT_SET_IF_FITS(info, host_basic_info_data_t, logical_cpu, out_bytes, spoof_cores);
    PT_SET_IF_FITS(info, host_basic_info_data_t, logical_cpu_max, out_bytes, spoof_cores);
    PT_SET_IF_FITS(info, host_basic_info_data_t, max_mem, out_bytes, spoof_ram);
}

__attribute__((visibility("hidden"))) void pt_sanitize_host_preferred_user_arch_buf(host_preferred_user_arch_data_t *info, size_t out_bytes) {
    if (info == NULL) {
        return;
    }
    PT_SET_IF_FITS(info, host_preferred_user_arch_data_t, cpu_type, out_bytes, CPU_TYPE_ARM64);
    PT_SET_IF_FITS(info, host_preferred_user_arch_data_t, cpu_subtype, out_bytes,
                   pt_get_spoofed_cpu_subtype(pt_get_active_device_profile()));
}

static kern_return_t pt_host_info(host_t host,
                                  host_flavor_t flavor,
                                  host_info_t host_info_out,
                                  mach_msg_type_number_t *host_info_outCnt) {
    kern_return_t kr = host_info(host, flavor, host_info_out, host_info_outCnt);
    if (kr == KERN_SUCCESS &&
        host_info_out != NULL &&
        host_info_outCnt != NULL &&
        pt_is_bypass_enabled() &&
        !pt_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        size_t out_bytes = (size_t)(*host_info_outCnt) * sizeof(integer_t);
        if (flavor == HOST_BASIC_INFO) {
            pt_sanitize_host_basic_info_buf((host_basic_info_data_t *)host_info_out, out_bytes);
        } else if (flavor == HOST_PREFERRED_USER_ARCH) {
            pt_sanitize_host_preferred_user_arch_buf((host_preferred_user_arch_data_t *)host_info_out, out_bytes);
        }
    }
    return kr;
}

static kern_return_t pt_host_kernel_version(host_t host, kernel_version_t out_version) {
    kern_return_t kr = host_kernel_version(host, out_version);
    if (kr == KERN_SUCCESS &&
        out_version != NULL &&
        pt_is_bypass_enabled() &&
        !pt_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        memset(out_version, 0, sizeof(kernel_version_t));
        pt_format_kernel_version(pt_get_active_device_profile(), out_version, sizeof(kernel_version_t));
    }
    return kr;
}

__attribute__((visibility("hidden")))
BOOL pt_resize_processor_info_array(natural_t *inout_proc_cnt,
                                    void **inout_info_buf,
                                    mach_msg_type_number_t *inout_info_cnt,
                                    BOOL zero_pad_always) {
    natural_t spoof_cores = (natural_t)pt_get_active_device_profile()->cores;
    BOOL resized = NO;
    if (inout_proc_cnt != NULL && spoof_cores > 0U) {
        natural_t real_cores = *inout_proc_cnt;
        if (real_cores > spoof_cores) {
            if (inout_info_cnt != NULL && (*inout_info_cnt % real_cores) == 0U) {
                *inout_info_cnt = (*inout_info_cnt / real_cores) * spoof_cores;
            }
            *inout_proc_cnt = spoof_cores;
            resized = YES;
        } else if (real_cores > 0U && real_cores < spoof_cores &&
                   inout_info_buf != NULL && *inout_info_buf != NULL &&
                   inout_info_cnt != NULL && (*inout_info_cnt % real_cores) == 0U) {
            mach_msg_type_number_t per_core = *inout_info_cnt / real_cores;
            mach_msg_type_number_t new_cnt = per_core * spoof_cores;
            vm_size_t old_bytes = (vm_size_t)(*inout_info_cnt) * sizeof(integer_t);
            vm_size_t new_bytes = (vm_size_t)new_cnt * sizeof(integer_t);
            vm_address_t new_addr = 0;
            if (per_core > 0U &&
                vm_allocate(mach_task_self(), &new_addr, new_bytes, VM_FLAGS_ANYWHERE) == KERN_SUCCESS) {
                const integer_t *src = (const integer_t *)(*inout_info_buf);
                integer_t *dst = (integer_t *)new_addr;
                memcpy(dst, src, old_bytes);
                for (natural_t i = real_cores; i < spoof_cores; i++) {
                    memcpy(dst + (size_t)i * per_core,
                           src + (size_t)(i % real_cores) * per_core,
                           (size_t)per_core * sizeof(integer_t));
                }
                vm_deallocate(mach_task_self(), (vm_address_t)(*inout_info_buf), old_bytes);
                *inout_info_buf = (void *)new_addr;
                *inout_info_cnt = new_cnt;
                *inout_proc_cnt = spoof_cores;
                resized = YES;
            }
        }
    }
    if ((zero_pad_always || resized) &&
        inout_info_buf != NULL && *inout_info_buf != NULL &&
        inout_info_cnt != NULL && *inout_info_cnt > 0 && vm_page_size > 0) {
        size_t used_bytes = (size_t)(*inout_info_cnt) * sizeof(integer_t);
        size_t page_sz = (size_t)vm_page_size;
        size_t alloc_bytes = ((used_bytes + page_sz - 1U) / page_sz) * page_sz;
        if (alloc_bytes > used_bytes) {
            memset((uint8_t *)(*inout_info_buf) + used_bytes, 0, alloc_bytes - used_bytes);
        }
    }
    return resized;
}

static kern_return_t pt_host_processor_info(host_t host,
                                            processor_flavor_t flavor,
                                            natural_t *out_processor_count,
                                            processor_info_array_t *out_processor_info,
                                            mach_msg_type_number_t *out_processor_infoCnt) {
    kern_return_t kr = host_processor_info(host, flavor, out_processor_count, out_processor_info, out_processor_infoCnt);
    if (kr == KERN_SUCCESS &&
        pt_is_bypass_enabled() &&
        !pt_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        void *info_buf = (out_processor_info != NULL) ? (void *)(*out_processor_info) : NULL;
        (void)pt_resize_processor_info_array(
            out_processor_count,
            (out_processor_info != NULL) ? &info_buf : NULL,
            out_processor_infoCnt,
            YES);
        if (out_processor_info != NULL) {
            *out_processor_info = (processor_info_array_t)info_buf;
        }
    }
    return kr;
}

__attribute__((visibility("hidden"))) void pt_sanitize_host_vm_info_buf(vm_statistics_data_t *v, size_t out_bytes) {
    if (v == NULL || !PT_FIELD_FITS(vm_statistics_data_t, wire_count, out_bytes)) {
        return;
    }
    uint64_t extra = PT_FIELD_FITS(vm_statistics_data_t, speculative_count, out_bytes)
        ? (uint64_t)v->speculative_count
        : 0ULL;
    uint64_t spoof_pages = 0, total_pages = 0;
    if (pt_vm_stats_calc_pages(v->free_count, v->active_count, v->inactive_count, v->wire_count,
                               extra, &spoof_pages, &total_pages)) {
        PT_SCALE_COMMON_VM_STATS(vm_statistics_data_t, v, out_bytes, spoof_pages, total_pages);
    }
}

__attribute__((visibility("hidden"))) void pt_sanitize_host_vm_info64_buf(vm_statistics64_data_t *v, size_t out_bytes, BOOL clear_swaps) {
    if (v == NULL || !PT_FIELD_FITS(vm_statistics64_data_t, wire_count, out_bytes)) {
        return;
    }
    uint64_t extra = 0ULL;
    if (PT_FIELD_FITS(vm_statistics64_data_t, speculative_count, out_bytes)) {
        extra += (uint64_t)v->speculative_count;
    }
    if (PT_FIELD_FITS(vm_statistics64_data_t, compressor_page_count, out_bytes)) {
        extra += (uint64_t)v->compressor_page_count;
    }
    if (PT_FIELD_FITS(vm_statistics64_data_t, throttled_count, out_bytes)) {
        extra += (uint64_t)v->throttled_count;
    }
    uint64_t spoof_pages = 0, total_pages = 0;
    if (pt_vm_stats_calc_pages(v->free_count, v->active_count, v->inactive_count, v->wire_count,
                               extra, &spoof_pages, &total_pages)) {
        PT_SCALE_COMMON_VM_STATS(vm_statistics64_data_t, v, out_bytes, spoof_pages, total_pages);
        if (PT_FIELD_FITS(vm_statistics64_data_t, total_uncompressed_pages_in_compressor, out_bytes)) {
            v->total_uncompressed_pages_in_compressor = pt_scale_vm_page_count64(
                v->total_uncompressed_pages_in_compressor, spoof_pages, total_pages);
        }
        PT_SCALE_IF_FITS(v, vm_statistics64_data_t, compressor_page_count, out_bytes, spoof_pages, total_pages);
        PT_SCALE_IF_FITS(v, vm_statistics64_data_t, throttled_count, out_bytes, spoof_pages, total_pages);
        PT_SCALE_IF_FITS(v, vm_statistics64_data_t, external_page_count, out_bytes, spoof_pages, total_pages);
        PT_SCALE_IF_FITS(v, vm_statistics64_data_t, internal_page_count, out_bytes, spoof_pages, total_pages);
    }
    if (spoof_pages > 0) {
        PT_SET_IF_FITS(v, vm_statistics64_data_t, max_mem_count, out_bytes, spoof_pages);
    }
    if (clear_swaps) {
        PT_SET_IF_FITS(v, vm_statistics64_data_t, swapins, out_bytes, 0);
        PT_SET_IF_FITS(v, vm_statistics64_data_t, swapouts, out_bytes, 0);
        PT_SET_IF_FITS(v, vm_statistics64_data_t, swapped_count, out_bytes, 0);
        PT_SET_IF_FITS(v, vm_statistics64_data_t, swap_count, out_bytes, 0);
    }
}

static kern_return_t pt_host_statistics(host_t host,
                                        host_flavor_t flavor,
                                        host_info_t host_info_out,
                                        mach_msg_type_number_t *host_info_outCnt) {
    kern_return_t kr = host_statistics(host, flavor, host_info_out, host_info_outCnt);
    if (kr == KERN_SUCCESS &&
        flavor == HOST_VM_INFO &&
        host_info_out != NULL &&
        host_info_outCnt != NULL &&
        pt_is_bypass_enabled() &&
        !pt_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        size_t out_bytes = (size_t)(*host_info_outCnt) * sizeof(integer_t);
        pt_sanitize_host_vm_info_buf((vm_statistics_data_t *)host_info_out, out_bytes);
    }
    return kr;
}

static kern_return_t pt_host_statistics64(host_t host,
                                          host_flavor_t flavor,
                                          host_info64_t host_info64_out,
                                          mach_msg_type_number_t *host_info64_outCnt) {
    kern_return_t kr = host_statistics64(host, flavor, host_info64_out, host_info64_outCnt);
    if (kr == KERN_SUCCESS &&
        host_info64_out != NULL &&
        host_info64_outCnt != NULL &&
        pt_is_bypass_enabled() &&
        !pt_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        size_t out_bytes = (size_t)(*host_info64_outCnt) * sizeof(integer_t);
        if (flavor == HOST_VM_INFO64) {
            pt_sanitize_host_vm_info64_buf((vm_statistics64_data_t *)host_info64_out, out_bytes, YES);
        } else if (flavor == HOST_VM_INFO) {
            pt_sanitize_host_vm_info_buf((vm_statistics_data_t *)host_info64_out, out_bytes);
        }
    }
    return kr;
}

__attribute__((visibility("hidden"))) void pt_sanitize_task_vm_info_buf(task_vm_info_data_t *vm, size_t out_bytes) {
    if (vm == NULL) {
        return;
    }
    PT_SET_IF_FITS(vm, task_vm_info_data_t, limit_bytes_remaining, out_bytes,
                   (mach_vm_size_t)pt_compute_spoofed_available_memory_with_footprint((uint64_t)vm->phys_footprint));
    PT_SET_IF_FITS(vm, task_vm_info_data_t, ledger_swapins, out_bytes, 0);
}

__attribute__((visibility("hidden"))) void pt_sanitize_task_audit_token_buf(audit_token_t *tok, size_t out_bytes) {
    if (tok != NULL && out_bytes >= sizeof(audit_token_t)) {
        tok->val[0] = (uint32_t)pt_map_spoofed_uid((uid_t)tok->val[0]);
        tok->val[1] = (uint32_t)pt_map_spoofed_uid((uid_t)tok->val[1]);
        tok->val[3] = (uint32_t)pt_map_spoofed_uid((uid_t)tok->val[3]);
        if (tok->val[2] == 20U) {
            tok->val[2] = 501U;
        }
        if (tok->val[4] == 20U) {
            tok->val[4] = 501U;
        }
    }
}

__attribute__((visibility("hidden"))) void pt_sanitize_task_security_token_buf(security_token_t *tok, size_t out_bytes) {
    if (tok != NULL && out_bytes >= sizeof(security_token_t)) {
        tok->val[0] = (uint32_t)pt_map_spoofed_uid((uid_t)tok->val[0]);
        if (tok->val[1] == 20U) {
            tok->val[1] = 501U;
        }
    }
}

static void *pt_grow_dyld_slab_locked(void *cur_buf, size_t *io_cap,
                                       size_t min_needed, size_t max_cap, size_t elem_size) {
    if (min_needed == 0U) {
        min_needed = 1U;
    }
    size_t needed_cap = pt_round_up_dyld_cap(min_needed);
    if (needed_cap > max_cap) {
        needed_cap = min_needed;
    }
    if (cur_buf != NULL && *io_cap >= needed_cap) {
        return cur_buf;
    }
    void *grown = calloc(needed_cap, elem_size);
    if (grown == NULL) {
        return NULL;
    }
    pt_retire_shadow_dyld_buf(cur_buf);
    *io_cap = needed_cap;
    return grown;
}

#define PT_REL_STORE(field, val) __atomic_store_n(&s_shadow_dyld_infos.field, (val), __ATOMIC_RELEASE)

__attribute__((visibility("hidden"))) void pt_sanitize_task_dyld_info_buf(task_dyld_info_data_t *dyld_info, size_t out_bytes) {
    if (dyld_info == NULL || out_bytes < sizeof(task_dyld_info_data_t)) {
        return;
    }
    if (dyld_info->all_image_info_addr != 0 &&
        (dyld_info->all_image_info_format == TASK_DYLD_ALL_IMAGE_INFO_64 ||
         dyld_info->all_image_info_format == TASK_DYLD_ALL_IMAGE_INFO_32)) {
        if (pt_other_threads_may_be_suspended()) {
            if (atomic_load_explicit(&s_shadow_dyld_ready_atomic, memory_order_acquire) &&
                s_shadow_dyld_infos.infoArray != NULL) {
                dyld_info->all_image_info_addr = (mach_vm_address_t)(uintptr_t)&s_shadow_dyld_infos;
                dyld_info->all_image_info_size = sizeof(s_shadow_dyld_infos);
            }
            return;
        }
        const struct dyld_all_image_infos *real_infos =
            (const struct dyld_all_image_infos *)(uintptr_t)dyld_info->all_image_info_addr;
        os_unfair_lock_lock(&s_shadow_dyld_lock);
            uint32_t cur_real_count = __atomic_load_n(&real_infos->infoArrayCount, __ATOMIC_ACQUIRE);
            uint64_t cur_real_ts = __atomic_load_n(&real_infos->infoArrayChangeTimestamp, __ATOMIC_ACQUIRE);
            const struct dyld_image_info *cur_real_arr = __atomic_load_n(&real_infos->infoArray, __ATOMIC_ACQUIRE);
            uintptr_t cur_uuid_cnt = __atomic_load_n(&real_infos->uuidArrayCount, __ATOMIC_ACQUIRE);
            uint64_t cur_reg_gen = pt_hidden_registry_generation();
            if (cur_real_arr != NULL &&
                (!s_shadow_dyld_initialized ||
                 s_shadow_dyld_infos.infoArray == NULL ||
                 s_shadow_dyld_reg_gen != cur_reg_gen ||
                 s_shadow_dyld_real_count != cur_real_count ||
                 s_shadow_dyld_real_uuid_count != cur_uuid_cnt ||
                 s_shadow_dyld_real_ts != cur_real_ts)) {
                uint32_t next_slot = (s_shadow_dyld_slab_idx + 1U) & (PT_SHADOW_DYLD_SLAB_COUNT - 1U);
                for (int attempt = 0; attempt < 4; attempt++) {
                    uint64_t ts_before = __atomic_load_n(&real_infos->infoArrayChangeTimestamp, __ATOMIC_ACQUIRE);
                    uint32_t real_count = __atomic_load_n(&real_infos->infoArrayCount, __ATOMIC_ACQUIRE);
                    const struct dyld_image_info *real_arr = __atomic_load_n(&real_infos->infoArray, __ATOMIC_ACQUIRE);
                    uintptr_t real_uuid_cnt = __atomic_load_n(&real_infos->uuidArrayCount, __ATOMIC_ACQUIRE);
                    const struct dyld_uuid_info *real_uuid_arr = __atomic_load_n(&real_infos->uuidArray, __ATOMIC_ACQUIRE);
                    if (real_arr == NULL) {
                        break;
                    }

                    uint32_t min_needed = (real_count > s_shadow_dyld_max_count) ? real_count : s_shadow_dyld_max_count;
                    struct dyld_image_info *filtered = pt_grow_dyld_slab_locked(
                        s_shadow_dyld_slabs[next_slot], &s_shadow_dyld_slab_caps[next_slot],
                        (size_t)min_needed, (size_t)UINT32_MAX, sizeof(struct dyld_image_info));
                    if (filtered == NULL) {
                        break;
                    }
                    s_shadow_dyld_slabs[next_slot] = filtered;
                    size_t slab_cap = s_shadow_dyld_slab_caps[next_slot];

                    uintptr_t min_uuid_needed =
                        (real_uuid_cnt > s_shadow_uuid_max_count) ? real_uuid_cnt : s_shadow_uuid_max_count;
                    struct dyld_uuid_info *filtered_uuids = pt_grow_dyld_slab_locked(
                        s_shadow_uuid_slabs[next_slot], &s_shadow_uuid_slab_caps[next_slot],
                        (size_t)min_uuid_needed, SIZE_MAX, sizeof(struct dyld_uuid_info));
                    if (filtered_uuids == NULL) {
                        break;
                    }
                    s_shadow_uuid_slabs[next_slot] = filtered_uuids;
                    size_t uuid_slab_cap = s_shadow_uuid_slab_caps[next_slot];

                    const struct mach_header *hidden_mhs[128];
                    size_t hidden_mh_count = 0;
                    uint32_t write_idx = 0;
                    for (uint32_t i = 0; i < real_count; i++) {
                        const char *img_path = real_arr[i].imageFilePath;
                        if (pt_should_hide_dyld_image(img_path) ||
                            pt_is_hidden_dyld_image_header(real_arr[i].imageLoadAddress)) {
                            if (real_arr[i].imageLoadAddress != NULL &&
                                hidden_mh_count < sizeof(hidden_mhs) / sizeof(hidden_mhs[0])) {
                                hidden_mhs[hidden_mh_count++] = real_arr[i].imageLoadAddress;
                            }
                            continue;
                        }
                        filtered[write_idx] = real_arr[i];
                        if (img_path != NULL) {
                            filtered[write_idx].imageFilePath = pt_sanitize_image_path_for_app(img_path);
                        }
                        write_idx++;
                    }
                    if ((size_t)write_idx < slab_cap) {
                        memset(&filtered[write_idx], 0, (slab_cap - (size_t)write_idx) * sizeof(struct dyld_image_info));
                    }

                    uintptr_t uuid_write_idx = 0;
                    if (real_uuid_arr != NULL && real_uuid_cnt > 0) {
                        for (uintptr_t j = 0; j < real_uuid_cnt; j++) {
                            const struct mach_header *umh = real_uuid_arr[j].imageLoadAddress;
                            BOOL hide_uuid = NO;
                            for (size_t k = 0; k < hidden_mh_count; k++) {
                                if (hidden_mhs[k] == umh) {
                                    hide_uuid = YES;
                                    break;
                                }
                            }
                            if (!hide_uuid && umh != NULL && pt_is_hidden_dyld_image_header(umh)) {
                                hide_uuid = YES;
                            }
                            if (!hide_uuid) {
                                filtered_uuids[uuid_write_idx++] = real_uuid_arr[j];
                            }
                        }
                    }
                    if ((size_t)uuid_write_idx < uuid_slab_cap) {
                        memset(&filtered_uuids[uuid_write_idx], 0,
                               (uuid_slab_cap - (size_t)uuid_write_idx) * sizeof(struct dyld_uuid_info));
                    }

                    uint64_t ts_after = __atomic_load_n(&real_infos->infoArrayChangeTimestamp, __ATOMIC_ACQUIRE);
                    if (ts_after != ts_before ||
                        __atomic_load_n(&real_infos->infoArrayCount, __ATOMIC_ACQUIRE) != real_count ||
                        __atomic_load_n(&real_infos->uuidArrayCount, __ATOMIC_ACQUIRE) != real_uuid_cnt) {
                        continue;
                    }

                    s_shadow_dyld_slab_idx = next_slot;
                    if (real_count > s_shadow_dyld_max_count) s_shadow_dyld_max_count = real_count;
                    if (real_uuid_cnt > s_shadow_uuid_max_count) s_shadow_uuid_max_count = real_uuid_cnt;

                    if (!s_shadow_dyld_initialized) {
                        struct dyld_all_image_infos tmp_infos;
                        memset(&tmp_infos, 0, sizeof(tmp_infos));
                        size_t copy_bytes = sizeof(tmp_infos);
                        if (dyld_info->all_image_info_size > 0 && (size_t)dyld_info->all_image_info_size < copy_bytes) {
                            copy_bytes = (size_t)dyld_info->all_image_info_size;
                        }
                        memcpy(&tmp_infos, real_infos, copy_bytes);
                        tmp_infos.infoArrayCount = write_idx;
                        tmp_infos.infoArray = filtered;
                        tmp_infos.uuidArrayCount = uuid_write_idx;
                        tmp_infos.uuidArray = (uuid_write_idx > 0) ? filtered_uuids : NULL;
                        tmp_infos.dyldAllImageInfosAddress = &s_shadow_dyld_infos;
                        if (tmp_infos.initialImageCount > write_idx) tmp_infos.initialImageCount = write_idx;
                        if (tmp_infos.dyldPath != NULL) tmp_infos.dyldPath = "/usr/lib/dyld";
                        if (tmp_infos.version >= 16) tmp_infos.platform = PLATFORM_IOS;
                        if (pt_is_compat13_7_active()) {
                            tmp_infos.version = 16;
                            tmp_infos.dyldVersion = "750.6";
                        }
                        tmp_infos.errorMessage = NULL;
                        tmp_infos.errorKind = 0;
                        tmp_infos.errorClientOfDylibPath = NULL;
                        tmp_infos.errorTargetDylibPath = NULL;
                        tmp_infos.errorSymbol = NULL;
                        tmp_infos.compact_dyld_image_info_addr = 0;
                        tmp_infos.compact_dyld_image_info_size = 0;
                        tmp_infos.aotInfoCount = 0;
                        tmp_infos.aotInfoArray = NULL;
                        tmp_infos.aotInfoArrayChangeTimestamp = 0;
                        tmp_infos.aotSharedCacheBaseAddress = 0;
                        memset(tmp_infos.aotSharedCacheUUID, 0, sizeof(tmp_infos.aotSharedCacheUUID));
                        tmp_infos.infoArrayChangeTimestamp = ts_after;
                        atomic_thread_fence(memory_order_release);
                        memcpy(&s_shadow_dyld_infos, &tmp_infos, sizeof(s_shadow_dyld_infos));
                        atomic_thread_fence(memory_order_release);
                        s_shadow_dyld_initialized = YES;
                        atomic_store_explicit(&s_shadow_dyld_ready_atomic, true, memory_order_release);
                    } else {
                        atomic_thread_fence(memory_order_release);
                        if (write_idx < s_shadow_dyld_infos.infoArrayCount) {
                            PT_REL_STORE(infoArrayCount, write_idx);
                            atomic_thread_fence(memory_order_release);
                        }
                        PT_REL_STORE(infoArray, filtered);
                        atomic_thread_fence(memory_order_release);
                        PT_REL_STORE(infoArrayCount, write_idx);

                        if (uuid_write_idx < s_shadow_dyld_infos.uuidArrayCount) {
                            PT_REL_STORE(uuidArrayCount, uuid_write_idx);
                            atomic_thread_fence(memory_order_release);
                        }
                        PT_REL_STORE(uuidArray, (uuid_write_idx > 0) ? filtered_uuids : NULL);
                        atomic_thread_fence(memory_order_release);
                        PT_REL_STORE(uuidArrayCount, uuid_write_idx);

                        uintptr_t real_init = real_infos->initialImageCount;
                        PT_REL_STORE(initialImageCount, (real_init > write_idx) ? (uintptr_t)write_idx : real_init);
                        PT_REL_STORE(compact_dyld_image_info_addr, (uintptr_t)0);
                        PT_REL_STORE(compact_dyld_image_info_size, (size_t)0);
                        PT_REL_STORE(aotInfoCount, (uint32_t)0);
                        PT_REL_STORE(aotInfoArray, (const struct dyld_aot_image_info *)NULL);
                        PT_REL_STORE(aotInfoArrayChangeTimestamp, (uint64_t)0);
                        PT_REL_STORE(aotSharedCacheBaseAddress, (uintptr_t)0);
                        PT_REL_STORE(errorMessage, (const char *)NULL);
                        PT_REL_STORE(errorKind, (uintptr_t)0);
                        PT_REL_STORE(errorClientOfDylibPath, (const char *)NULL);
                        PT_REL_STORE(errorTargetDylibPath, (const char *)NULL);
                        PT_REL_STORE(errorSymbol, (const char *)NULL);
                        PT_REL_STORE(infoArrayChangeTimestamp, ts_after);
                        if (pt_is_compat13_7_active()) {
                            PT_REL_STORE(version, (uint32_t)16);
                            PT_REL_STORE(dyldVersion, (const char *)"750.6");
                        }
                    }
                    s_shadow_dyld_reg_gen = cur_reg_gen;
                    s_shadow_dyld_real_count = real_count;
                    s_shadow_dyld_real_uuid_count = real_uuid_cnt;
                    s_shadow_dyld_real_ts = ts_after;
                    break;
                }
            }
            if (s_shadow_dyld_initialized && s_shadow_dyld_infos.infoArray != NULL) {
                dyld_info->all_image_info_addr = (mach_vm_address_t)(uintptr_t)&s_shadow_dyld_infos;
                dyld_info->all_image_info_size = sizeof(s_shadow_dyld_infos);
            }
            os_unfair_lock_unlock(&s_shadow_dyld_lock);
    }
}

#undef PT_REL_STORE

static _Thread_local int s_tls_force_task_dyld_sanitize = 0;

__attribute__((visibility("hidden")))
void pt_dyld_set_force_task_dyld_sanitize(BOOL active) {
    if (active) {
        s_tls_force_task_dyld_sanitize++;
    } else if (s_tls_force_task_dyld_sanitize > 0) {
        s_tls_force_task_dyld_sanitize--;
    }
}

__attribute__((visibility("hidden")))
BOOL pt_dyld_is_force_task_dyld_sanitize(void) {
    return (s_tls_force_task_dyld_sanitize > 0);
}

__attribute__((visibility("hidden"))) void pt_prewarm_shadow_dyld_info(void) {
    task_dyld_info_data_t info;
    mach_msg_type_number_t cnt = TASK_DYLD_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_DYLD_INFO, (task_info_t)&info, &cnt) == KERN_SUCCESS) {
        pt_sanitize_task_dyld_info_buf(&info, (size_t)cnt * sizeof(natural_t));
    }
}

static kern_return_t pt_task_info(task_name_t target_task,
                                  task_flavor_t flavor,
                                  task_info_t task_info_out,
                                  mach_msg_type_number_t *task_info_outCnt) {
    kern_return_t kr = task_info(target_task, flavor, task_info_out, task_info_outCnt);
    BOOL handled_flavor = (flavor == TASK_VM_INFO ||
                           flavor == TASK_VM_INFO_PURGEABLE ||
                           flavor == TASK_AUDIT_TOKEN ||
                           flavor == TASK_SECURITY_TOKEN ||
                           flavor == TASK_DYLD_INFO);
    BOOL force_dyld = (flavor == TASK_DYLD_INFO && pt_dyld_is_force_task_dyld_sanitize());
    if (kr != KERN_SUCCESS ||
        !handled_flavor ||
        target_task != mach_task_self() ||
        task_info_out == NULL ||
        task_info_outCnt == NULL ||
        !pt_is_bypass_enabled() ||
        (!force_dyld && pt_is_effective_system_or_playtools_caller(__builtin_return_address(0)))) {
        return kr;
    }

    size_t out_bytes = (size_t)(*task_info_outCnt) * sizeof(natural_t);
    if (flavor == TASK_VM_INFO || flavor == TASK_VM_INFO_PURGEABLE) {
        pt_sanitize_task_vm_info_buf((task_vm_info_data_t *)task_info_out, out_bytes);
    } else if (flavor == TASK_AUDIT_TOKEN) {
        pt_sanitize_task_audit_token_buf((audit_token_t *)task_info_out, out_bytes);
    } else if (flavor == TASK_SECURITY_TOKEN) {
        pt_sanitize_task_security_token_buf((security_token_t *)task_info_out, out_bytes);
    } else if (flavor == TASK_DYLD_INFO) {
        pt_sanitize_task_dyld_info_buf((task_dyld_info_data_t *)task_info_out, out_bytes);
    }
    return kr;
}

extern kern_return_t pt_orig_vm_region_64(vm_map_read_t, vm_address_t *, vm_size_t *, vm_region_flavor_t, vm_region_info_t, mach_msg_type_number_t *, mach_port_t *) __asm("_vm_region_64");
extern kern_return_t pt_orig_vm_region_recurse_64(vm_map_read_t, vm_address_t *, vm_size_t *, natural_t *, vm_region_recurse_info_t, mach_msg_type_number_t *) __asm("_vm_region_recurse_64");
extern kern_return_t pt_orig_mach_vm_region(vm_map_read_t, mach_vm_address_t *, mach_vm_size_t *, vm_region_flavor_t, vm_region_info_t, mach_msg_type_number_t *, mach_port_t *) __asm("_mach_vm_region");
extern kern_return_t pt_orig_mach_vm_region_recurse(vm_map_read_t, mach_vm_address_t *, mach_vm_size_t *, natural_t *, vm_region_recurse_info_t, mach_msg_type_number_t *) __asm("_mach_vm_region_recurse");
extern kern_return_t pt_orig_vm_read_overwrite(vm_map_read_t, vm_address_t, vm_size_t, vm_address_t, vm_size_t *) __asm("_vm_read_overwrite");
extern kern_return_t pt_orig_mach_vm_read_overwrite(vm_map_read_t, mach_vm_address_t, mach_vm_size_t, mach_vm_address_t, mach_vm_size_t *) __asm("_mach_vm_read_overwrite");
extern kern_return_t pt_orig_vm_read(vm_map_read_t, vm_address_t, vm_size_t, vm_offset_t *, mach_msg_type_number_t *) __asm("_vm_read");
extern kern_return_t pt_orig_mach_vm_read(vm_map_read_t, mach_vm_address_t, mach_vm_size_t, vm_offset_t *, mach_msg_type_number_t *) __asm("_mach_vm_read");
extern kern_return_t pt_orig_vm_copy(vm_map_t, vm_address_t, vm_size_t, vm_address_t) __asm("_vm_copy");
extern kern_return_t pt_orig_mach_vm_copy(vm_map_t, mach_vm_address_t, mach_vm_size_t, mach_vm_address_t) __asm("_mach_vm_copy");
extern kern_return_t pt_orig_vm_read_list(vm_map_read_t, vm_read_entry_t, natural_t) __asm("_vm_read_list");
extern kern_return_t pt_orig_mach_vm_read_list(vm_map_read_t, mach_vm_read_entry_t, natural_t) __asm("_mach_vm_read_list");

static vm_prot_t pt_extract_vm_region_prot(vm_region_flavor_t flavor,
                                           const void *info,
                                           mach_msg_type_number_t infoCnt,
                                           BOOL is_recurse) {
    if (info == NULL) return 0;
    if (is_recurse) {
        return (infoCnt >= VM_REGION_SUBMAP_SHORT_INFO_COUNT_64)
            ? ((const vm_region_submap_short_info_data_64_t *)info)->protection : 0;
    }
    switch (flavor) {
        case VM_REGION_BASIC_INFO_64:
            return (infoCnt >= VM_REGION_BASIC_INFO_COUNT_64)
                ? ((const vm_region_basic_info_data_64_t *)info)->protection : 0;
        case VM_REGION_BASIC_INFO:
            return (infoCnt >= VM_REGION_BASIC_INFO_COUNT)
                ? ((const vm_region_basic_info_data_t *)info)->protection : 0;
        case VM_REGION_EXTENDED_INFO:
            return (infoCnt >= VM_REGION_EXTENDED_INFO_COUNT)
                ? ((const vm_region_extended_info_data_t *)info)->protection : 0;
        default:
            return 0;
    }
}

#define PT_CPU_TYPE_APPLE_GPU ((cpu_type_t)0x01000013)

static inline BOOL pt_is_sanitizable_macho_cputype(cpu_type_t ct) {
    return (ct == CPU_TYPE_ARM64 || ct == PT_CPU_TYPE_APPLE_GPU);
}

static inline BOOL pt_is_valid_sanitizable_mach_header64(const struct mach_header_64 *h) {
    return (h->magic == MH_MAGIC_64 &&
            pt_is_sanitizable_macho_cputype(h->cputype) &&
            h->ncmds > 0 && h->ncmds <= 4096U &&
            h->sizeofcmds > 0 && h->sizeofcmds <= (1U << 20));
}

__attribute__((visibility("hidden")))
BOOL pt_is_hidden_unregistered_macho_region(uintptr_t addr, uintptr_t size, vm_prot_t prot) {
    if ((prot & (VM_PROT_READ | VM_PROT_EXECUTE)) != (VM_PROT_READ | VM_PROT_EXECUTE) ||
        addr == 0 ||
        size < sizeof(struct mach_header_64)) {
        return NO;
    }
    if (pt_other_threads_may_be_suspended()) {
        return NO;
    }
    if (dyld_image_header_containing_address((const void *)addr) != NULL) {
        return NO;
    }
    struct mach_header_64 hdr;
    memset(&hdr, 0, sizeof(hdr));
    mach_vm_size_t out_sz = 0;
    kern_return_t kr = pt_orig_mach_vm_read_overwrite(
        mach_task_self(),
        (mach_vm_address_t)addr,
        sizeof(hdr),
        (mach_vm_address_t)(uintptr_t)&hdr,
        &out_sz);
    if (kr != KERN_SUCCESS || out_sz != sizeof(hdr)) {
        return NO;
    }
    return (hdr.magic == MH_MAGIC_64 &&
            hdr.cputype == CPU_TYPE_ARM64 &&
            hdr.sizeofcmds > 0 &&
            hdr.sizeofcmds <= (1U << 20) &&
            (hdr.filetype == MH_DYLIB || hdr.filetype == MH_BUNDLE || hdr.filetype == MH_DYLINKER));
}

static uint8_t *pt_vm_alloc_scratch(size_t need, uint8_t *stack_buf, size_t stack_cap, BOOL *out_mapped) {
    if (out_mapped != NULL) {
        *out_mapped = NO;
    }
    if (need == 0) {
        return NULL;
    }
    if (stack_buf != NULL && need <= stack_cap) {
        return stack_buf;
    }
    void *p = mmap(NULL, need, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (p == MAP_FAILED) {
        return NULL;
    }
    if (out_mapped != NULL) {
        *out_mapped = YES;
    }
    return (uint8_t *)p;
}

static void pt_vm_free_scratch(uint8_t *buf, size_t len, BOOL mapped) {
    if (mapped && buf != NULL && len > 0) {
        (void)munmap(buf, len);
    }
}

__attribute__((noinline))
static void pt_sanitize_main_mh_backup_overlap(uint8_t *dst,
                                               size_t dst_off,
                                               size_t rel_off,
                                               size_t ov_len,
                                               const uint8_t *backup_hdr,
                                               size_t backup_len) {
    const uint8_t *copy_src = backup_hdr;
    uint8_t stack_bkp[4096];
    BOOL bkp_mapped = NO;
    uint8_t *work_bkp = NULL;
    if (pt_get_compat_version_clamp() != 0) {
        work_bkp = pt_vm_alloc_scratch(backup_len, stack_bkp, sizeof(stack_bkp), &bkp_mapped);
        if (work_bkp != NULL &&
            pt_build_sanitized_mach_header_copy((const struct mach_header_64 *)backup_hdr,
                                                work_bkp, backup_len, NULL)) {
            copy_src = work_bkp;
        }
    }
    if (rel_off < backup_len) {
        size_t copy_len = ov_len;
        if (copy_len > backup_len - rel_off) {
            copy_len = backup_len - rel_off;
        }
        memcpy(dst + dst_off, copy_src + rel_off, copy_len);
        if (copy_len < ov_len) {
            memset(dst + dst_off + copy_len, 0, ov_len - copy_len);
        }
    } else {
        memset(dst + dst_off, 0, ov_len);
    }
    pt_vm_free_scratch(work_bkp, backup_len, bkp_mapped);
}

__attribute__((noinline))
static void pt_sanitize_main_mh_direct_overlap(uint8_t *dst,
                                               size_t dst_off,
                                               size_t rel_off,
                                               size_t ov_len,
                                               const struct mach_header_64 *main_mh64,
                                               size_t real_hdr_total) {
    uint8_t stack_buf[4096];
    BOOL buf_mapped = NO;
    uint8_t *work_buf = pt_vm_alloc_scratch(real_hdr_total, stack_buf, sizeof(stack_buf), &buf_mapped);
    if (work_buf != NULL &&
        pt_build_sanitized_mach_header_copy(main_mh64, work_buf, real_hdr_total, NULL)) {
        memcpy(dst + dst_off, work_buf + rel_off, ov_len);
    }
    pt_vm_free_scratch(work_buf, real_hdr_total, buf_mapped);
}

__attribute__((noinline))
static void pt_sanitize_nonmain_mh_overlap(uintptr_t read_start,
                                           uintptr_t read_end,
                                           uint8_t *dst,
                                           uintptr_t cand_base,
                                           size_t real_hdr_total,
                                           uintptr_t ov_start,
                                           uintptr_t ov_end) {
    uintptr_t cand_end = cand_base + real_hdr_total;
    uint8_t stack_raw[4096];
    uint8_t stack_san[4096];
    BOOL raw_mapped = NO;
    BOOL san_mapped = NO;
    const uint8_t *src_ptr = NULL;
    uint8_t *raw_hdr = NULL;
    if (cand_base >= read_start && cand_end <= read_end) {
        src_ptr = dst + (cand_base - read_start);
    } else {
        raw_hdr = pt_vm_alloc_scratch(real_hdr_total, stack_raw, sizeof(stack_raw), &raw_mapped);
        if (raw_hdr != NULL) {
            mach_vm_size_t full_out = 0;
            kern_return_t fkr = pt_orig_mach_vm_read_overwrite(
                mach_task_self(),
                (mach_vm_address_t)cand_base,
                (mach_vm_size_t)real_hdr_total,
                (mach_vm_address_t)(uintptr_t)raw_hdr,
                &full_out);
            if (fkr == KERN_SUCCESS && full_out == real_hdr_total) {
                src_ptr = raw_hdr;
            }
        }
    }
    uint8_t *san_hdr = (src_ptr != NULL)
        ? pt_vm_alloc_scratch(real_hdr_total, stack_san, sizeof(stack_san), &san_mapped)
        : NULL;
    if (src_ptr != NULL && san_hdr != NULL &&
        pt_build_sanitized_mach_header_copy((const struct mach_header_64 *)src_ptr,
                                            san_hdr,
                                            real_hdr_total,
                                            NULL)) {
        size_t dst_off = (size_t)(ov_start - read_start);
        size_t rel_off = (size_t)(ov_start - cand_base);
        size_t ov_len = (size_t)(ov_end - ov_start);
        memcpy(dst + dst_off, san_hdr + rel_off, ov_len);
    }
    pt_vm_free_scratch(raw_hdr, real_hdr_total, raw_mapped);
    pt_vm_free_scratch(san_hdr, real_hdr_total, san_mapped);
}

__attribute__((visibility("hidden"))) void pt_sanitize_vm_read_buffer(uintptr_t read_start, uint8_t *dst, size_t copied) {
    if (dst == NULL || copied == 0 || read_start > UINTPTR_MAX - copied) {
        return;
    }
    pt_svc_restore_patched_bytes_in_buffer(read_start, dst, copied);
    uintptr_t read_end = read_start + copied;

    // 1. Lock-free fast path for cached main executable header (avoids dyld locks & malloc while threads may be suspended).
    const struct mach_header *main_mh = pt_get_main_executable_header();
    if (main_mh != NULL && pt_is_valid_user_pointer((const void *)main_mh)) {
        const struct mach_header_64 *main_mh64 = (const struct mach_header_64 *)main_mh;
        if (main_mh64->magic == MH_MAGIC_64 &&
            main_mh64->sizeofcmds > 0 &&
            main_mh64->sizeofcmds <= (1U << 20)) {
            uintptr_t mh_base = (uintptr_t)main_mh64;
            size_t real_hdr_total = sizeof(struct mach_header_64) + (size_t)main_mh64->sizeofcmds;
            size_t backup_len = 0;
            const uint8_t *backup_hdr = pt_try_get_cached_backup_main_mach_header_lockfree(&backup_len);
            size_t eff_hdr_total = (backup_hdr != NULL && backup_len >= sizeof(struct mach_header_64) && backup_len > real_hdr_total)
                ? backup_len
                : real_hdr_total;
            if (mh_base <= UINTPTR_MAX - eff_hdr_total) {
                uintptr_t mh_end = mh_base + eff_hdr_total;
                if (read_start < mh_end && read_end > mh_base) {
                    uintptr_t ov_start = (read_start > mh_base) ? read_start : mh_base;
                    uintptr_t ov_end = (read_end < mh_end) ? read_end : mh_end;
                    size_t dst_off = (size_t)(ov_start - read_start);
                    size_t rel_off = (size_t)(ov_start - mh_base);
                    size_t ov_len = (size_t)(ov_end - ov_start);
                    BOOL handled_hdr = NO;

                    if (backup_hdr != NULL && backup_len >= sizeof(struct mach_header_64)) {
                        pt_sanitize_main_mh_backup_overlap(dst, dst_off, rel_off, ov_len, backup_hdr, backup_len);
                        handled_hdr = YES;
                    }

                    if (!handled_hdr) {
                        pt_sanitize_main_mh_direct_overlap(dst, dst_off, rel_off, ov_len, main_mh64, real_hdr_total);
                    }
                    return;
                }
            }
        }
    }

    // 2. Lock-free kernel-trap probing for non-main-executable Mach-O headers (no dyld locks, no malloc).
    struct mach_header_64 hdr_copy;
    memset(&hdr_copy, 0, sizeof(hdr_copy));
    uintptr_t cand_base = 0;
    if (copied >= sizeof(struct mach_header_64)) {
        memcpy(&hdr_copy, dst, sizeof(hdr_copy));
        if (pt_is_valid_sanitizable_mach_header64(&hdr_copy)) {
            cand_base = read_start;
        }
    }
    if (cand_base == 0 && copied > sizeof(struct mach_header_64)) {
        uintptr_t next_page = (read_start + (uintptr_t)0x3FFFU) & ~(uintptr_t)0x3FFFU;
        if (next_page > read_start && next_page + sizeof(struct mach_header_64) <= read_end) {
            memcpy(&hdr_copy, dst + (next_page - read_start), sizeof(hdr_copy));
            if (pt_is_valid_sanitizable_mach_header64(&hdr_copy)) {
                cand_base = next_page;
            }
        }
    }
    if (cand_base == 0) {
        uintptr_t cur_page = read_start & ~(uintptr_t)0x3FFFU;
        for (int p = 0; p < 4; p++) {
            if (p > 0) {
                if (cur_page < (uintptr_t)0x4000U) {
                    break;
                }
                cur_page -= (uintptr_t)0x4000U;
            }
            if (cur_page == read_start && copied >= sizeof(struct mach_header_64)) {
                continue;
            }
            if (read_start < cur_page || (read_start - cur_page) > 65536U) {
                break;
            }
            mach_vm_size_t hdr_out = 0;
            kern_return_t hkr = pt_orig_mach_vm_read_overwrite(
                mach_task_self(),
                (mach_vm_address_t)cur_page,
                sizeof(hdr_copy),
                (mach_vm_address_t)(uintptr_t)&hdr_copy,
                &hdr_out);
            if (hkr == KERN_SUCCESS && hdr_out == sizeof(hdr_copy) &&
                pt_is_valid_sanitizable_mach_header64(&hdr_copy)) {
                size_t cand_total = sizeof(struct mach_header_64) + (size_t)hdr_copy.sizeofcmds;
                if (cur_page <= UINTPTR_MAX - cand_total && read_start < cur_page + cand_total) {
                    cand_base = cur_page;
                    break;
                }
            }
        }
    }
    if (cand_base == 0) {
        return;
    }
    size_t real_hdr_total = sizeof(struct mach_header_64) + (size_t)hdr_copy.sizeofcmds;
    if (cand_base > UINTPTR_MAX - real_hdr_total) {
        return;
    }

    uintptr_t cand_end = cand_base + real_hdr_total;
    uintptr_t ov_start = (read_start > cand_base) ? read_start : cand_base;
    uintptr_t ov_end = (read_end < cand_end) ? read_end : cand_end;
    if (ov_start >= ov_end) {
        return;
    }
    pt_sanitize_nonmain_mh_overlap(read_start, read_end, dst, cand_base, real_hdr_total, ov_start, ov_end);
}

#define PT_VM_SHOULD_SANITIZE_SELF(target_task) \
    ((target_task) == mach_task_self() && pt_is_bypass_enabled() && \
     !pt_is_cached_system_or_playtools_caller_lockfree(__builtin_return_address(0)))

#define PT_DEF_VM_READ_OVERWRITE(fn, orig_fn, addr_t, size_t_vm) \
static kern_return_t fn(vm_map_read_t target_task, addr_t address, size_t_vm size, addr_t data, size_t_vm *outsize) { \
    kern_return_t kr = orig_fn(target_task, address, size, data, outsize); \
    if (kr == KERN_SUCCESS && outsize != NULL && *outsize > 0 && data != 0 && PT_VM_SHOULD_SANITIZE_SELF(target_task)) { \
        pt_sanitize_vm_read_buffer((uintptr_t)address, (uint8_t *)(uintptr_t)data, (size_t)*outsize); \
    } \
    return kr; \
}

#define PT_DEF_VM_READ(fn, orig_fn, addr_t, size_t_vm) \
static kern_return_t fn(vm_map_read_t target_task, addr_t address, size_t_vm size, vm_offset_t *data, mach_msg_type_number_t *dataCnt) { \
    kern_return_t kr = orig_fn(target_task, address, size, data, dataCnt); \
    if (kr == KERN_SUCCESS && data != NULL && *data != 0 && dataCnt != NULL && *dataCnt > 0 && PT_VM_SHOULD_SANITIZE_SELF(target_task)) { \
        pt_sanitize_vm_read_buffer((uintptr_t)address, (uint8_t *)(uintptr_t)(*data), (size_t)(*dataCnt)); \
    } \
    return kr; \
}

#define PT_DEF_VM_COPY(fn, orig_fn, addr_t, size_t_vm) \
static kern_return_t fn(vm_map_t target_task, addr_t source_address, size_t_vm size, addr_t dest_address) { \
    kern_return_t kr = orig_fn(target_task, source_address, size, dest_address); \
    if (kr == KERN_SUCCESS && size > 0 && dest_address != 0 && PT_VM_SHOULD_SANITIZE_SELF(target_task)) { \
        pt_sanitize_vm_read_buffer((uintptr_t)source_address, (uint8_t *)(uintptr_t)dest_address, (size_t)size); \
    } \
    return kr; \
}

#define PT_DEF_VM_READ_LIST(fn, orig_fn, addr_t, entry_t) \
static kern_return_t fn(vm_map_read_t target_task, entry_t data_list, natural_t count) { \
    addr_t orig_addrs[VM_MAP_ENTRY_MAX]; \
    natural_t clamped = (data_list != NULL && count <= VM_MAP_ENTRY_MAX) ? count : 0U; \
    for (natural_t i = 0; i < clamped; i++) { orig_addrs[i] = data_list[i].address; } \
    kern_return_t kr = orig_fn(target_task, data_list, count); \
    if (kr == KERN_SUCCESS && clamped > 0U && PT_VM_SHOULD_SANITIZE_SELF(target_task)) { \
        for (natural_t i = 0; i < clamped; i++) { \
            if (orig_addrs[i] != 0 && data_list[i].address != 0 && data_list[i].size > 0) { \
                pt_sanitize_vm_read_buffer((uintptr_t)orig_addrs[i], (uint8_t *)(uintptr_t)data_list[i].address, (size_t)data_list[i].size); \
            } \
        } \
    } \
    return kr; \
}

PT_DEF_VM_READ_OVERWRITE(pt_vm_read_overwrite, pt_orig_vm_read_overwrite, vm_address_t, vm_size_t)
PT_DEF_VM_READ_OVERWRITE(pt_mach_vm_read_overwrite, pt_orig_mach_vm_read_overwrite, mach_vm_address_t, mach_vm_size_t)
PT_DEF_VM_READ(pt_vm_read, pt_orig_vm_read, vm_address_t, vm_size_t)
PT_DEF_VM_READ(pt_mach_vm_read, pt_orig_mach_vm_read, mach_vm_address_t, mach_vm_size_t)
PT_DEF_VM_COPY(pt_vm_copy, pt_orig_vm_copy, vm_address_t, vm_size_t)
PT_DEF_VM_COPY(pt_mach_vm_copy, pt_orig_mach_vm_copy, mach_vm_address_t, mach_vm_size_t)
PT_DEF_VM_READ_LIST(pt_vm_read_list, pt_orig_vm_read_list, vm_address_t, vm_read_entry_t)
PT_DEF_VM_READ_LIST(pt_mach_vm_read_list, pt_orig_mach_vm_read_list, mach_vm_address_t, mach_vm_read_entry_t)

#undef PT_DEF_VM_READ_LIST
#undef PT_DEF_VM_COPY
#undef PT_DEF_VM_READ
#undef PT_DEF_VM_READ_OVERWRITE
#undef PT_VM_SHOULD_SANITIZE_SELF

static BOOL pt_vm_region_should_probe_path(vm_region_flavor_t flavor,
                                           const void *info,
                                           mach_msg_type_number_t infoCnt,
                                           BOOL is_recurse) {
    if (info == NULL) return NO;
    if (is_recurse) {
        if (infoCnt >= VM_REGION_SUBMAP_SHORT_INFO_COUNT_64) {
            const vm_region_submap_short_info_data_64_t *si = (const vm_region_submap_short_info_data_64_t *)info;
            return (si->external_pager != 0 || si->share_mode == SM_SHARED || si->share_mode == SM_COW);
        }
        return NO;
    }
    switch (flavor) {
        case VM_REGION_EXTENDED_INFO:
            if (infoCnt >= VM_REGION_EXTENDED_INFO_COUNT) {
                const vm_region_extended_info_data_t *ei = (const vm_region_extended_info_data_t *)info;
                return (ei->external_pager != 0 || ei->share_mode == SM_SHARED || ei->share_mode == SM_COW);
            }
            return NO;
        case VM_REGION_BASIC_INFO_64:
            if (infoCnt >= VM_REGION_BASIC_INFO_COUNT_64) {
                const vm_region_basic_info_data_64_t *bi = (const vm_region_basic_info_data_64_t *)info;
                return (bi->shared != 0 || (bi->protection & VM_PROT_READ) != 0);
            }
            return NO;
        case VM_REGION_BASIC_INFO:
            if (infoCnt >= VM_REGION_BASIC_INFO_COUNT) {
                const vm_region_basic_info_data_t *bi = (const vm_region_basic_info_data_t *)info;
                return (bi->shared != 0 || (bi->protection & VM_PROT_READ) != 0);
            }
            return NO;
        default:
            return NO;
    }
}

#define PT_VM_REGION_MAX_SKIPS 4096

__attribute__((visibility("hidden")))
BOOL pt_vm_region_should_hide_range(uintptr_t cur_addr,
                                    uintptr_t cur_size,
                                    vm_region_flavor_t flavor,
                                    const void *info,
                                    mach_msg_type_number_t infoCnt,
                                    BOOL is_recurse,
                                    const void *caller) {
    vm_prot_t prot = pt_extract_vm_region_prot(flavor, info, infoCnt, is_recurse);
    BOOL path_hidden = NO;
    if (!pt_other_threads_may_be_suspended() &&
        pt_vm_region_should_probe_path(flavor, info, infoCnt, is_recurse) &&
        dyld_image_header_containing_address((const void *)cur_addr) == NULL) {
        path_hidden = pt_fs_probe_hidden_region_path(cur_addr, caller);
    }
    return (path_hidden ||
            pt_is_hidden_vm_region_range(cur_addr, cur_size) ||
            pt_is_hidden_unregistered_macho_region(cur_addr, cur_size, prot));
}

static _Atomic uintptr_t s_main_linkedit_start = 0;
static _Atomic uintptr_t s_main_linkedit_end = 0;
static _Atomic BOOL s_main_linkedit_resolved = NO;

static BOOL pt_get_main_linkedit_range(uintptr_t *out_start, uintptr_t *out_end) {
    if (!atomic_load_explicit(&s_main_linkedit_resolved, memory_order_acquire)) {
        const struct mach_header *mh = pt_get_main_executable_header();
        if (mh == NULL) {
            mh = _dyld_get_image_header(0);
        }
        if (mh != NULL && pt_is_valid_user_pointer(mh)) {
            const struct mach_header_64 *mh64 = (const struct mach_header_64 *)mh;
            if (mh64->magic == MH_MAGIC_64 &&
                mh64->sizeofcmds > 0U &&
                mh64->sizeofcmds <= (1U << 20)) {
                const uint8_t *base = (const uint8_t *)mh64;
                size_t total_hdr = sizeof(struct mach_header_64) + (size_t)mh64->sizeofcmds;
                size_t off = sizeof(struct mach_header_64);
                uint64_t text_vmaddr = 0;
                BOOL has_text = NO;
                struct segment_command_64 linkedit = {0};
                BOOL has_linkedit = NO;
                for (uint32_t i = 0; i < mh64->ncmds && off + sizeof(struct load_command) <= total_hdr; i++) {
                    const struct load_command *lc = (const struct load_command *)(base + off);
                    if (lc->cmdsize < sizeof(struct load_command) || off + lc->cmdsize > total_hdr) {
                        break;
                    }
                    if (lc->cmd == LC_SEGMENT_64 && lc->cmdsize >= sizeof(struct segment_command_64)) {
                        const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
                        if (strncmp(seg->segname, "__TEXT", 16) == 0) {
                            text_vmaddr = seg->vmaddr;
                            has_text = YES;
                        } else if (strncmp(seg->segname, "__LINKEDIT", 16) == 0) {
                            linkedit = *seg;
                            has_linkedit = YES;
                        }
                    }
                    off += lc->cmdsize;
                }
                if (has_text && has_linkedit && linkedit.vmsize > 0ULL) {
                    uintptr_t mh_addr = (uintptr_t)mh64;
                    if (mh_addr >= (uintptr_t)text_vmaddr) {
                        uintptr_t slide = mh_addr - (uintptr_t)text_vmaddr;
                        if ((uint64_t)linkedit.vmaddr <= (uint64_t)UINTPTR_MAX - slide) {
                            uintptr_t start = (uintptr_t)linkedit.vmaddr + slide;
                            uintptr_t span = (uintptr_t)linkedit.vmsize;
                            if (span <= UINTPTR_MAX - start) {
                                atomic_store_explicit(&s_main_linkedit_start, start, memory_order_relaxed);
                                atomic_store_explicit(&s_main_linkedit_end, start + span, memory_order_relaxed);
                            }
                        }
                    }
                }
            }
            atomic_store_explicit(&s_main_linkedit_resolved, YES, memory_order_release);
        }
    }
    uintptr_t start = atomic_load_explicit(&s_main_linkedit_start, memory_order_relaxed);
    uintptr_t end = atomic_load_explicit(&s_main_linkedit_end, memory_order_relaxed);
    if (end <= start) {
        return NO;
    }
    if (out_start != NULL) {
        *out_start = start;
    }
    if (out_end != NULL) {
        *out_end = end;
    }
    return YES;
}

extern __attribute__((visibility("hidden")))
BOOL pt_is_sanitized_mach_header_cow_range(uintptr_t cur_addr, uintptr_t cur_size);

#define PT_VM_IS_PRIVATE_SHARE(m) \
    ((m) == SM_COW || (m) == SM_PRIVATE || (m) == SM_PRIVATE_ALIASED)
#define PT_VM_FIX_PROT_ONLY(p) do { \
    if (overlaps_hdr_cow) { (p)->protection = ((p)->protection | VM_PROT_READ | VM_PROT_EXECUTE) & ~VM_PROT_WRITE; } \
} while (0)
#define PT_VM_FIX_PROT_AND_MAX(p) do { \
    PT_VM_FIX_PROT_ONLY(p); \
    if (overlaps_hdr_cow) { (p)->max_protection |= (VM_PROT_READ | VM_PROT_EXECUTE); } \
    (p)->max_protection &= ~VM_PROT_WRITE; \
} while (0)
#define PT_VM_FIX_SHARE(p) do { \
    if (PT_VM_IS_PRIVATE_SHARE((p)->share_mode)) { (p)->share_mode = SM_SHARED; (p)->shadow_depth = 0; } \
} while (0)

__attribute__((visibility("hidden")))
BOOL pt_sanitize_vm_region_info(uintptr_t cur_addr,
                                uintptr_t cur_size,
                                vm_region_flavor_t flavor,
                                vm_region_info_t info,
                                mach_msg_type_number_t infoCnt,
                                BOOL is_recurse) {
    if (info == NULL || cur_size == 0U || cur_addr > UINTPTR_MAX - cur_size) {
        return NO;
    }
    uintptr_t cur_end = cur_addr + cur_size;
    uintptr_t link_start = 0, link_end = 0;
    BOOL overlaps_linkedit = pt_get_main_linkedit_range(&link_start, &link_end) &&
                             (cur_end > link_start && cur_addr < link_end);
    BOOL overlaps_hdr_cow = pt_is_sanitized_mach_header_cow_range(cur_addr, cur_size);
    if (!overlaps_linkedit && !overlaps_hdr_cow) {
        return NO;
    }
    if (is_recurse) {
        if (infoCnt == VM_REGION_SUBMAP_SHORT_INFO_COUNT_64) {
            vm_region_submap_short_info_data_64_t *si = (vm_region_submap_short_info_data_64_t *)info;
            PT_VM_FIX_PROT_AND_MAX(si);
            PT_VM_FIX_SHARE(si);
            return YES;
        }
        mach_msg_type_number_t min_full =
            (mach_msg_type_number_t)(offsetof(vm_region_submap_info_data_64_t, is_submap) / sizeof(natural_t));
        if (infoCnt >= min_full) {
            vm_region_submap_info_data_64_t *si = (vm_region_submap_info_data_64_t *)info;
            PT_VM_FIX_PROT_AND_MAX(si);
            si->pages_dirtied = 0;
            si->pages_shared_now_private = 0;
            PT_VM_FIX_SHARE(si);
            return YES;
        }
        return NO;
    }
    switch (flavor) {
        case VM_REGION_BASIC_INFO_64:
            if (infoCnt >= VM_REGION_BASIC_INFO_COUNT_64) {
                vm_region_basic_info_data_64_t *bi = (vm_region_basic_info_data_64_t *)info;
                PT_VM_FIX_PROT_AND_MAX(bi);
                bi->shared = TRUE;
                return YES;
            }
            return NO;
        case VM_REGION_BASIC_INFO:
            if (infoCnt >= VM_REGION_BASIC_INFO_COUNT) {
                vm_region_basic_info_data_t *bi = (vm_region_basic_info_data_t *)info;
                PT_VM_FIX_PROT_AND_MAX(bi);
                bi->shared = TRUE;
                return YES;
            }
            return NO;
        case VM_REGION_EXTENDED_INFO: {
            mach_msg_type_number_t min_ext =
                (mach_msg_type_number_t)(offsetof(vm_region_extended_info_data_t, pages_reusable) / sizeof(natural_t));
            if (infoCnt >= min_ext) {
                vm_region_extended_info_data_t *ei = (vm_region_extended_info_data_t *)info;
                PT_VM_FIX_PROT_ONLY(ei);
                ei->pages_dirtied = 0;
                ei->pages_shared_now_private = 0;
                PT_VM_FIX_SHARE(ei);
                return YES;
            }
            return NO;
        }
        case VM_REGION_TOP_INFO:
            if (infoCnt >= VM_REGION_TOP_INFO_COUNT) {
                vm_region_top_info_data_t *ti = (vm_region_top_info_data_t *)info;
                if (PT_VM_IS_PRIVATE_SHARE(ti->share_mode)) {
                    ti->shared_pages_resident += ti->private_pages_resident;
                    ti->private_pages_resident = 0;
                    ti->share_mode = SM_SHARED;
                }
                return YES;
            }
            return NO;
        default:
            return NO;
    }
}

#undef PT_VM_FIX_SHARE
#undef PT_VM_FIX_PROT_AND_MAX
#undef PT_VM_FIX_PROT_ONLY
#undef PT_VM_IS_PRIVATE_SHARE

#define PT_DEF_VM_REGION_HOOK(base, orig_fn, addr_t, size_t_vm) \
__attribute__((visibility("hidden"))) \
kern_return_t pt_##base##_with_caller(vm_map_read_t target_task, addr_t *address, size_t_vm *size, \
                                      vm_region_flavor_t flavor, vm_region_info_t info, \
                                      mach_msg_type_number_t *infoCnt, mach_port_t *object_name, \
                                      const void *caller) { \
    BOOL filter = (address != NULL && size != NULL && infoCnt != NULL && \
                   target_task == mach_task_self() && pt_is_bypass_enabled() && \
                   !pt_is_effective_system_or_playtools_caller(caller)); \
    mach_msg_type_number_t orig_cnt = (infoCnt != NULL) ? *infoCnt : 0; \
    for (int skip = 0; skip < PT_VM_REGION_MAX_SKIPS; skip++) { \
        kern_return_t kr = orig_fn(target_task, address, size, flavor, info, infoCnt, object_name); \
        if (kr != KERN_SUCCESS || !filter) return kr; \
        addr_t cur_addr = *address; \
        size_t_vm cur_size = *size; \
        if (!pt_vm_region_should_hide_range((uintptr_t)cur_addr, (uintptr_t)cur_size, flavor, info, *infoCnt, NO, caller)) { \
            (void)pt_sanitize_vm_region_info((uintptr_t)cur_addr, (uintptr_t)cur_size, flavor, info, *infoCnt, NO); \
            return kr; \
        } \
        pt_shield_hit(PT_SHIELD_MACH_VM_REGION_CLOAK); \
        if (object_name != NULL && MACH_PORT_VALID(*object_name)) { \
            mach_port_deallocate(mach_task_self(), *object_name); \
            *object_name = MACH_PORT_NULL; \
        } \
        if (cur_size == 0 || cur_addr + cur_size <= cur_addr) return KERN_INVALID_ADDRESS; \
        *address = cur_addr + cur_size; \
        *infoCnt = orig_cnt; \
    } \
    return KERN_INVALID_ADDRESS; \
} \
static kern_return_t pt_##base(vm_map_read_t target_task, addr_t *address, size_t_vm *size, \
                               vm_region_flavor_t flavor, vm_region_info_t info, \
                               mach_msg_type_number_t *infoCnt, mach_port_t *object_name) { \
    return pt_##base##_with_caller(target_task, address, size, flavor, info, infoCnt, object_name, __builtin_return_address(0)); \
}

#define PT_DEF_VM_REGION_RECURSE_HOOK(base, orig_fn, addr_t, size_t_vm) \
__attribute__((visibility("hidden"))) \
kern_return_t pt_##base##_with_caller(vm_map_read_t target_task, addr_t *address, size_t_vm *size, \
                                      natural_t *nesting_depth, vm_region_recurse_info_t info, \
                                      mach_msg_type_number_t *infoCnt, const void *caller) { \
    BOOL filter = (address != NULL && size != NULL && infoCnt != NULL && \
                   target_task == mach_task_self() && pt_is_bypass_enabled() && \
                   !pt_is_effective_system_or_playtools_caller(caller)); \
    mach_msg_type_number_t orig_cnt = (infoCnt != NULL) ? *infoCnt : 0; \
    natural_t orig_depth = (nesting_depth != NULL) ? *nesting_depth : 0; \
    for (int skip = 0; skip < PT_VM_REGION_MAX_SKIPS; skip++) { \
        kern_return_t kr = orig_fn(target_task, address, size, nesting_depth, info, infoCnt); \
        if (kr != KERN_SUCCESS || !filter) return kr; \
        addr_t cur_addr = *address; \
        size_t_vm cur_size = *size; \
        if (!pt_vm_region_should_hide_range((uintptr_t)cur_addr, (uintptr_t)cur_size, 0, info, *infoCnt, YES, caller)) { \
            (void)pt_sanitize_vm_region_info((uintptr_t)cur_addr, (uintptr_t)cur_size, 0, (vm_region_info_t)info, *infoCnt, YES); \
            return kr; \
        } \
        pt_shield_hit(PT_SHIELD_MACH_VM_REGION_CLOAK); \
        if (cur_size == 0 || cur_addr + cur_size <= cur_addr) return KERN_INVALID_ADDRESS; \
        *address = cur_addr + cur_size; \
        *infoCnt = orig_cnt; \
        if (nesting_depth != NULL) *nesting_depth = orig_depth; \
    } \
    return KERN_INVALID_ADDRESS; \
} \
static kern_return_t pt_##base(vm_map_read_t target_task, addr_t *address, size_t_vm *size, \
                               natural_t *nesting_depth, vm_region_recurse_info_t info, \
                               mach_msg_type_number_t *infoCnt) { \
    return pt_##base##_with_caller(target_task, address, size, nesting_depth, info, infoCnt, __builtin_return_address(0)); \
}

PT_DEF_VM_REGION_HOOK(vm_region_64, pt_orig_vm_region_64, vm_address_t, vm_size_t)
PT_DEF_VM_REGION_RECURSE_HOOK(vm_region_recurse_64, pt_orig_vm_region_recurse_64, vm_address_t, vm_size_t)
PT_DEF_VM_REGION_HOOK(mach_vm_region, pt_orig_mach_vm_region, mach_vm_address_t, mach_vm_size_t)
PT_DEF_VM_REGION_RECURSE_HOOK(mach_vm_region_recurse, pt_orig_mach_vm_region_recurse, mach_vm_address_t, mach_vm_size_t)

#undef PT_DEF_VM_REGION_RECURSE_HOOK
#undef PT_DEF_VM_REGION_HOOK

PT_INTERPOSE_NAMED(pt_vm_region_64, pt_orig_vm_region_64, "vm_region_64")
PT_INTERPOSE_NAMED(pt_vm_region_recurse_64, pt_orig_vm_region_recurse_64, "vm_region_recurse_64")
PT_INTERPOSE_NAMED(pt_mach_vm_region, pt_orig_mach_vm_region, "mach_vm_region")
PT_INTERPOSE_NAMED(pt_mach_vm_region_recurse, pt_orig_mach_vm_region_recurse, "mach_vm_region_recurse")
PT_INTERPOSE_NAMED(pt_vm_read_overwrite, pt_orig_vm_read_overwrite, "vm_read_overwrite")
PT_INTERPOSE_NAMED(pt_mach_vm_read_overwrite, pt_orig_mach_vm_read_overwrite, "mach_vm_read_overwrite")
PT_INTERPOSE_NAMED(pt_vm_read, pt_orig_vm_read, "vm_read")
PT_INTERPOSE_NAMED(pt_mach_vm_read, pt_orig_mach_vm_read, "mach_vm_read")
PT_INTERPOSE_NAMED(pt_vm_copy, pt_orig_vm_copy, "vm_copy")
PT_INTERPOSE_NAMED(pt_mach_vm_copy, pt_orig_mach_vm_copy, "mach_vm_copy")
PT_INTERPOSE_NAMED(pt_vm_read_list, pt_orig_vm_read_list, "vm_read_list")
PT_INTERPOSE_NAMED(pt_mach_vm_read_list, pt_orig_mach_vm_read_list, "mach_vm_read_list")
PT_INTERPOSE(pt_os_proc_available_memory, os_proc_available_memory)
PT_INTERPOSE(pt_host_info, host_info)
PT_INTERPOSE(pt_host_processor_info, host_processor_info)
PT_INTERPOSE(pt_host_statistics, host_statistics)
PT_INTERPOSE(pt_host_statistics64, host_statistics64)
PT_INTERPOSE(pt_task_info, task_info)
PT_INTERPOSE(pt_host_kernel_version, host_kernel_version)
PT_INTERPOSE(pt_thread_suspend, thread_suspend)
PT_INTERPOSE(pt_thread_resume, thread_resume)
PT_INTERPOSE(pt_thread_terminate, thread_terminate)
