//
//  PTDyldInternal.h
//  PlayTools
//
//  Hidden declarations shared across PTDyldVirtualizer, PTDyldLoaders,
//  PTObjCRuntimeVirtualizer, and other subsystems.
//

#ifndef PTDyldInternal_h
#define PTDyldInternal_h

#import "PTCommon.h"
#import "PTDetectionRules.h"
@import MachO;

#ifdef __cplusplus
extern "C" {
#endif

// Public/subsystem dyld & runtime cloaking exports
__attribute__((visibility("hidden"))) BOOL pt_is_hidden_macos_only_dlsym_symbol(const char *symbol);
__attribute__((visibility("hidden"))) void *pt_route_dlsym_symbol_for_app(const char *symbol);
__attribute__((visibility("hidden"))) BOOL pt_is_hidden_objc_class(const char *name);
__attribute__((visibility("hidden"))) BOOL pt_is_hidden_objc_protocol_name(const char *name);
__attribute__((visibility("hidden"))) BOOL pt_is_hidden_objc_selector_name(const char *selName);
__attribute__((visibility("hidden"))) BOOL pt_is_hidden_dyld_image_name(const char *name);
__attribute__((visibility("hidden"))) BOOL pt_is_post13_7_hidden_framework_path(const char *path);
__attribute__((visibility("hidden"))) BOOL pt_should_hide_dyld_image(const char *name);
__attribute__((visibility("hidden"))) BOOL pt_is_hidden_dyld_image_header(const struct mach_header *mh);
__attribute__((visibility("hidden"))) const char *pt_fallback_system_image_path(void);
__attribute__((visibility("hidden"))) const struct mach_header *pt_maybe_shadow_mach_header(const struct mach_header *real_mh);
__attribute__((visibility("hidden"))) const struct mach_header *pt_uncloak_shadow_mach_header(const struct mach_header *mh);
__attribute__((visibility("hidden"))) BOOL pt_build_sanitized_mach_header_copy(const struct mach_header_64 *src_mh, uint8_t *dst_buf, size_t dst_cap, size_t *out_sanitized_len);
__attribute__((visibility("hidden"))) BOOL pt_is_hidden_vm_region_range(uintptr_t addr, uintptr_t size);
__attribute__((visibility("hidden"))) void pt_register_swizzled_imp(const void *hook_imp, const void *orig_imp);
__attribute__((visibility("hidden"))) void pt_register_swizzled_method_backup(Method orig_method, Method backup_method, IMP hook_imp, IMP orig_imp);
__attribute__((visibility("hidden"))) void pt_register_swizzled_method_backup_with_slot(Method orig_method, Method backup_method, IMP hook_imp, IMP orig_imp, IMP *orig_slot_ptr);
__attribute__((visibility("hidden"))) void pt_sanitize_main_image_header_early(void);
__attribute__((visibility("hidden"))) void pt_try_sanitize_mach_header_page0_in_place(const struct mach_header *mh);
__attribute__((visibility("hidden"))) void pt_dyld_sanitize_dlopen_handle_header_if_needed(void *handle);
__attribute__((visibility("hidden"))) const struct mach_header *pt_dyld_get_raw_dlopen_image_header(void *handle);
__attribute__((visibility("hidden"))) uint32_t pt_packed_effective_ios_version(void);
__attribute__((visibility("hidden"))) void pt_register_hidden_swizzle_selector(SEL sel);
__attribute__((visibility("hidden"))) BOOL pt_is_address_in_playtools(const void *addr);
__attribute__((visibility("hidden"))) void pt_init_nonlazy_got_cloaking(void);
__attribute__((visibility("hidden"))) void pt_refresh_hidden_image_bounds(void);
__attribute__((visibility("hidden"))) void pt_mark_hidden_bounds_ready(void);
__attribute__((visibility("hidden"))) BOOL pt_range_overlaps_hidden_playtools_image(uintptr_t addr, size_t len);
__attribute__((visibility("hidden"))) void ps_install_nsobject_reflection_hooks(void);

// Internal helpers shared across PTDyldVirtualizer / PTDyldLoaders / PTObjCRuntimeVirtualizer
extern __attribute__((visibility("hidden"))) _Atomic uint64_t s_dyld_generation;
extern __attribute__((visibility("hidden"))) _Atomic bool s_dyld_master_callbacks_ready;

__attribute__((visibility("hidden"))) uint32_t pt_dyld_virtual_count(void);
__attribute__((visibility("hidden"))) BOOL pt_dyld_virtual_to_real_index(uint32_t virtual_idx, uint32_t *out_real_idx);
__attribute__((visibility("hidden"))) void pt_dyld_bump_generation(void);
__attribute__((visibility("hidden"))) uint64_t pt_hidden_heap_cls_generation(void);
__attribute__((visibility("hidden"))) uint32_t pt_fallback_system_image_index(void);
__attribute__((visibility("hidden"))) const char *pt_dyld_lookup_image_name_for_mh(const struct mach_header *mh);
__attribute__((visibility("hidden"))) void pt_ensure_dyld_master_callbacks(void);
__attribute__((visibility("hidden"))) const void *pt_strip_code_ptr(const void *p);
__attribute__((visibility("hidden"))) const void *pt_resolve_interposed_target(const void *addr);
__attribute__((visibility("hidden"))) const void *pt_lookup_swizzled_raw_orig_imp(const void *addr);
__attribute__((visibility("hidden"))) BOOL pt_is_registered_hidden_swizzle_selector(SEL sel);
__attribute__((visibility("hidden"))) BOOL pt_is_swizzled_orig_imp(const void *addr);
__attribute__((visibility("hidden"))) BOOL pt_is_msg_forward_imp(IMP imp);
__attribute__((visibility("hidden"))) BOOL pt_is_app_embedded_bundle_path(const char *path);
__attribute__((visibility("hidden"))) BOOL pt_is_macos_only_framework_path(const char *name);

__attribute__((visibility("hidden"))) BOOL pt_is_hidden_post13_7_class(Class cls);
__attribute__((visibility("hidden"))) BOOL pt_is_class_in_hidden_image(Class cls);
__attribute__((visibility("hidden"))) BOOL pt_is_address_in_hidden_dyld_image(const void *addr);
__attribute__((visibility("hidden"))) const char *pt_ios_shared_cache_base_path(void);
__attribute__((visibility("hidden"))) BOOL pt_should_hide_resolved_objc_class(const char *name, Class cls);
__attribute__((visibility("hidden"))) const char *pt_dyld_sanitize_or_hide_image_path(const char *path);

#ifdef __cplusplus
}
#endif

static inline BOOL pt_cstr_has_prefix(const char *s, const char *prefix) {
    if (s == NULL || prefix == NULL) {
        return NO;
    }
    return (strncmp(s, prefix, strlen(prefix)) == 0);
}

static inline BOOL pt_cstr_in_list(const char *s, const char *const *list, size_t count) {
    if (s == NULL || list == NULL) {
        return NO;
    }
    char c0 = s[0];
    for (size_t i = 0; i < count; i++) {
        if (list[i][0] == c0 && strcmp(s, list[i]) == 0) {
            return YES;
        }
    }
    return NO;
}

static inline BOOL pt_cstr_has_any_prefix(const char *s, const char *const *list, size_t count) {
    if (s == NULL || list == NULL) {
        return NO;
    }
    char c0 = s[0];
    for (size_t i = 0; i < count; i++) {
        if (list[i][0] == c0 && strncmp(s, list[i], strlen(list[i])) == 0) {
            return YES;
        }
    }
    return NO;
}

static inline BOOL pt_cstr_has_any_substr(const char *s, const char *const *list, size_t count) {
    if (s == NULL || list == NULL) {
        return NO;
    }
    for (size_t i = 0; i < count; i++) {
        if (strstr(s, list[i]) != NULL) {
            return YES;
        }
    }
    return NO;
}

typedef struct {
    size_t slot;
    uint64_t tag;
    BOOL cacheable;
} pt_ptr_bool_cache_key_t;

static inline BOOL pt_ptr_bool_cache_try_get(_Atomic uint64_t *table,
                                             size_t table_size,
                                             const void *ptr,
                                             uint64_t gen16,
                                             uintptr_t align_mask,
                                             pt_ptr_bool_cache_key_t *out_key,
                                             BOOL *out_val) {
    uintptr_t pkey = (uintptr_t)ptr;
    if (ptr == NULL || (pkey >> 48) != 0ULL || (pkey & align_mask) != 0ULL) {
        if (out_key != NULL) {
            out_key->slot = 0U;
            out_key->tag = 0ULL;
            out_key->cacheable = NO;
        }
        return NO;
    }
    unsigned shift = (align_mask == 0x7U) ? 3U : 2U;
    unsigned rshift = (unsigned)(64 - __builtin_ctzll((unsigned long long)table_size));
    size_t slot = (size_t)(((uint64_t)(pkey >> shift) * 11400714819323198485ULL) >> rshift) & (table_size - 1U);
    uint64_t tag = ((gen16 & 0xFFFFULL) << 48) | (uint64_t)pkey;
    if (out_key != NULL) {
        out_key->slot = slot;
        out_key->tag = tag;
        out_key->cacheable = YES;
    }
    uint64_t entry = atomic_load_explicit(&table[slot], memory_order_relaxed);
    if ((entry & ~0x3ULL) == tag && (entry & 0x1ULL) != 0ULL) {
        if (out_val != NULL) {
            *out_val = ((entry & 0x2ULL) != 0ULL);
        }
        return YES;
    }
    return NO;
}

static inline void pt_ptr_bool_cache_put(_Atomic uint64_t *table,
                                           const pt_ptr_bool_cache_key_t *k,
                                           BOOL val) {
    if (k != NULL && k->cacheable) {
        atomic_store_explicit(&table[k->slot], k->tag | (val ? 0x3ULL : 0x1ULL), memory_order_relaxed);
    }
}

#endif /* PTDyldInternal_h */
