//
//  PTObjCRuntimeVirtualizer.m
//  PlayTools
//

#import "PTDyldInternal.h"
#import "PTSystemSpooferInternal.h"
#import "PTFSInternal.h"
#import <objc/message.h>
#include <libkern/OSCacheControl.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

extern int csops(pid_t pid, unsigned int ops, void *useraddr, size_t usersize);
#define PT_RUNTIME_CS_OPS_STATUS 0U
#define PT_RUNTIME_CS_RUNTIME 0x00010000U


extern const void *pt_orig_objc_getClass(const char *name) __asm__("_objc_getClass");
extern const void *pt_orig_objc_lookUpClass(const char *name) __asm__("_objc_lookUpClass");
extern const void *pt_orig_objc_getMetaClass(const char *name) __asm__("_objc_getMetaClass");
extern const void *pt_orig_objc_getRequiredClass(const char *name) __asm__("_objc_getRequiredClass");
extern const void *pt_orig_NSClassFromString(CFStringRef aClassName) __asm__("_NSClassFromString");

extern __attribute__((visibility("hidden"))) void pt_dyld_evict_load_notify_image(const struct mach_header *mh);
extern __attribute__((visibility("hidden"))) void ps_notify_compat_image_loaded(void);

#define PT_HIDDEN_HEAP_CLS_SLOTS 1024U
#define PT_HIDDEN_HEAP_CLS_TOMBSTONE ((uintptr_t)1U)
static os_unfair_lock s_hidden_heap_cls_lock = OS_UNFAIR_LOCK_INIT;
static _Atomic(uintptr_t) s_hidden_heap_cls_slots[PT_HIDDEN_HEAP_CLS_SLOTS];
static _Atomic uint64_t s_hidden_heap_cls_gen = 0;

__attribute__((visibility("hidden"))) uint64_t pt_hidden_heap_cls_generation(void) {
    return atomic_load_explicit(&s_hidden_heap_cls_gen, memory_order_acquire);
}

static inline size_t pt_hidden_heap_cls_hash(uintptr_t ptr) {
    uint64_t h = ((uint64_t)(ptr >> 3) * 11400714819323198485ULL);
    return (size_t)((h >> 54) & (PT_HIDDEN_HEAP_CLS_SLOTS - 1U));
}

static void pt_remove_hidden_runtime_class_ptr_one(const void *ptr) {
    if (ptr == NULL || (uintptr_t)ptr <= PT_HIDDEN_HEAP_CLS_TOMBSTONE) {
        return;
    }
    uintptr_t val = (uintptr_t)ptr;
    os_unfair_lock_lock(&s_hidden_heap_cls_lock);
    size_t slot = pt_hidden_heap_cls_hash(val);
    for (size_t probe = 0; probe < PT_HIDDEN_HEAP_CLS_SLOTS; probe++) {
        uintptr_t cur = atomic_load_explicit(&s_hidden_heap_cls_slots[slot], memory_order_relaxed);
        if (cur == val) {
            atomic_store_explicit(&s_hidden_heap_cls_slots[slot], PT_HIDDEN_HEAP_CLS_TOMBSTONE, memory_order_release);
            break;
        }
        if (cur == 0U) {
            break;
        }
        slot = (slot + 1U) & (PT_HIDDEN_HEAP_CLS_SLOTS - 1U);
    }
    atomic_fetch_add_explicit(&s_hidden_heap_cls_gen, 1ULL, memory_order_release);
    os_unfair_lock_unlock(&s_hidden_heap_cls_lock);
}

static void pt_objc_disposeClassPair(Class cls) {
    if (cls == Nil) {
        return;
    }
    Class meta = object_getClass((__bridge id)(__bridge const void *)cls);
    pt_remove_hidden_runtime_class_ptr_one((__bridge const void *)cls);
    if (meta != Nil && meta != cls) {
        pt_remove_hidden_runtime_class_ptr_one((__bridge const void *)meta);
    }
    objc_disposeClassPair(cls);
    atomic_fetch_add_explicit(&s_hidden_heap_cls_gen, 1ULL, memory_order_acq_rel);
}

static void pt_insert_hidden_runtime_class_ptr_one(const void *ptr) {
    if (ptr == NULL || (uintptr_t)ptr <= PT_HIDDEN_HEAP_CLS_TOMBSTONE) {
        return;
    }
    uintptr_t val = (uintptr_t)ptr;
    os_unfair_lock_lock(&s_hidden_heap_cls_lock);
    size_t slot = pt_hidden_heap_cls_hash(val);
    size_t first_tombstone = (size_t)-1;
    for (size_t probe = 0; probe < PT_HIDDEN_HEAP_CLS_SLOTS; probe++) {
        uintptr_t cur = atomic_load_explicit(&s_hidden_heap_cls_slots[slot], memory_order_relaxed);
        if (cur == val) {
            os_unfair_lock_unlock(&s_hidden_heap_cls_lock);
            return;
        }
        if (cur == PT_HIDDEN_HEAP_CLS_TOMBSTONE && first_tombstone == (size_t)-1) {
            first_tombstone = slot;
        } else if (cur == 0U) {
            size_t target = (first_tombstone != (size_t)-1) ? first_tombstone : slot;
            atomic_store_explicit(&s_hidden_heap_cls_slots[target], val, memory_order_release);
            atomic_fetch_add_explicit(&s_hidden_heap_cls_gen, 1ULL, memory_order_release);
            os_unfair_lock_unlock(&s_hidden_heap_cls_lock);
            return;
        }
        slot = (slot + 1U) & (PT_HIDDEN_HEAP_CLS_SLOTS - 1U);
    }
    if (first_tombstone != (size_t)-1) {
        atomic_store_explicit(&s_hidden_heap_cls_slots[first_tombstone], val, memory_order_release);
        atomic_fetch_add_explicit(&s_hidden_heap_cls_gen, 1ULL, memory_order_release);
    }
    os_unfair_lock_unlock(&s_hidden_heap_cls_lock);
}

__attribute__((visibility("hidden"))) void pt_register_hidden_runtime_class_ptr(Class cls) {
    if (cls == Nil) {
        return;
    }
    pt_insert_hidden_runtime_class_ptr_one((__bridge const void *)cls);
    Class meta = object_getClass((__bridge id)(__bridge const void *)cls);
    if (meta != Nil && meta != cls) {
        pt_insert_hidden_runtime_class_ptr_one((__bridge const void *)meta);
    }
}

static inline BOOL pt_is_hidden_runtime_class_ptr(const void *cls_ptr) {
    if (cls_ptr == NULL || (uintptr_t)cls_ptr <= PT_HIDDEN_HEAP_CLS_TOMBSTONE) {
        return NO;
    }
    uintptr_t val = (uintptr_t)cls_ptr;
    size_t slot = pt_hidden_heap_cls_hash(val);
    for (size_t probe = 0; probe < PT_HIDDEN_HEAP_CLS_SLOTS; probe++) {
        uintptr_t cur = atomic_load_explicit(&s_hidden_heap_cls_slots[slot], memory_order_acquire);
        if (cur == 0U) {
            return NO;
        }
        if (cur == val) {
            return YES;
        }
        slot = (slot + 1U) & (PT_HIDDEN_HEAP_CLS_SLOTS - 1U);
    }
    return NO;
}

static void pt_ensure_internal_hidden_classes_registered(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        static const char *const kInternalHiddenClasses[] = {
            "PlayLoader",
            "AKPlugin",
            "AKInterface.AKPlugin",
            "_TtC11AKInterface8AKPlugin",
            "PTFakeMetaTouch",
            "PTPendingTouchOp",
            "PTSwizzleLoader",
            "PlayShadowLoader",
            "PSSwizzleHooks",
            "MediaVolumeLoader",
            "BackgroundControllerLoader",
            "BatteryLevelLoader",
            "PSResolvedPreviewItem",
            "PSQLDataSourceProxy",
            "PSNetworkRuleSnapshot",
            "PSTrustCustomState",
            "PSVirtualMotionState",
            "PSVirtualMotionChannel",
            "PSVirtualAltimeterState",
            "PSVirtualPedometerState",
            "PSVirtualAttitudePayload",
            "PSVirtualMotionSamplePayload",
            "PSVirtualPedometerPayload",
            "PSVirtualAttitudeCoder",
            "PSVirtualCaptureDevice",
            "PSVirtualCaptureDeviceInput",
            "PSVirtualMetadataObject",
            "PSVirtualCapturePhoto",
            "PSVirtualSessionController",
            "PSVCamWeakBox",
            "PSVirtualLocationUpdaterState",
            "PSVirtualFileSchemeHandler",
            "PSVirtualFileReadScope",
            "PSVFileTaskState",
            "PSNotifFilterProxy",
            "PTCompatProxyBase",
            "PTCompatActivityAssertion",
            "PTCompatUNUserNotificationCenter",
            "PTCompatUNNotificationSettings",
            "PTCompatCKContainer",
            "PTCompatCKContainerImplementation",
            "PTCompatCKDatabase",
            "PTCompatCKDatabaseImplementation",
            "PTCompatSafariViewController",
            "PTCompatASWebAuthPresentationProvider",
            "PTCompatUbiquitousKVS",
            "PTNetworkBlockProtocol",
            "PTNetworkDirectBlockProtocol",
            "PTNetworkWKNavigationTrustProxy",
            "PTNetworkSessionTrustProxy",
            "PTCustomInputWindow",
            "PTCustomInputRootViewController",
            "PTCustomInputHostContainerView",
            "PTCustomInputViewHost",
            "PSMTLLibrary32FInfo",
            "PSMTLFunction32FInfo",
            "PSMTLPipeline32FInfo",
            "PSMTLSamplerBindEntry",
            "PSMTLArgBuffer32FInfo",
            "PSMTLArgEncoderState",
            "PSMTLBufferBindEntry",
            "PSMTLEncoderBindingState",
        };
        for (size_t i = 0; i < sizeof(kInternalHiddenClasses) / sizeof(kInternalHiddenClasses[0]); i++) {
            pt_register_hidden_class(kInternalHiddenClasses[i]);
        }
    });
}

static BOOL pt_is_hidden_playtools_class_name(const char *name) {
    if (name == NULL || name[0] == '\0') {
        return NO;
    }
    static const char *const kPrefixes[] = {
        "_TtC9PlayTools", "_TtCC9PlayTools", "_TtGC9PlayTools", "PlayTools.",
        "AKInterface", "PlaySettings", "PlayScreen", "PlayInput", "PlayKeychain",
        "PlayInfo", "PTFake", "PTPendingTouch", "PTSwizzle", "PTCustomInput",
        "PTNetwork", "PTPlugin", "PTSafeMode", "PTCompat", "PlayShadow",
        "PSSwizzleHooks", "PSNotifFilterProxy", "PSResolvedPreviewItem",
        "PSQLDataSourceProxy", "PSNetworkRuleSnapshot", "PSTrustCustomState",
        "PSVirtual", "PSVCamWeakBox", "PSVFileTaskState", "PSMTL"
    };
    static const char *const kSubstrs[] = {
        "PlayTools", "PlayCover", "MacOver", "11AKInterface"
    };
    static const char *const kExact[] = {
        "AKPlugin", "PlayLoader", "MediaVolumeLoader",
        "BackgroundControllerLoader", "BatteryLevelLoader"
    };
    return pt_cstr_has_any_prefix(name, kPrefixes, sizeof(kPrefixes) / sizeof(kPrefixes[0])) ||
           pt_cstr_has_any_substr(name, kSubstrs, sizeof(kSubstrs) / sizeof(kSubstrs[0])) ||
           pt_cstr_in_list(name, kExact, sizeof(kExact) / sizeof(kExact[0]));
}

static BOOL pt_parse_agx_gpu_class_name(const char *name,
                                        size_t *out_prefix_len,
                                        const char **out_suffix) {
    if (name == NULL || name[0] != 'A' || name[1] != 'G' || name[2] != 'X') {
        return NO;
    }
    size_t prefix_len = 0;
    const char *p = NULL;
    if (name[3] == 'G' && isdigit((unsigned char)name[4])) {
        prefix_len = 3; // "AGX"
        p = name + 4;
    } else if (strncmp(name + 3, "MetalG", 6) == 0 && isdigit((unsigned char)name[9])) {
        prefix_len = 8; // "AGXMetal"
        p = name + 9;
    } else {
        return NO;
    }
    while (isdigit((unsigned char)*p)) {
        p++;
    }
    // Consume optional single-letter SoC variant suffix (e.g. G14GDevice -> 'G', G14S -> 'S')
    // without eating the first letter of a CamelCase suffix (e.g. G14Device -> 'D' followed by 'e').
    if (isupper((unsigned char)*p) && (p[1] == '\0' || isupper((unsigned char)p[1]))) {
        p++;
    }
    if (out_prefix_len != NULL) {
        *out_prefix_len = prefix_len;
    }
    if (out_suffix != NULL) {
        *out_suffix = p;
    }
    return YES;
}

#define PT_AGX_VIRT_CACHE_CAP 1024U
typedef struct {
    Class cls;
    const char *raw_name;
    char *virt_name;
    const char *gpu_gen;
} pt_agx_virt_entry_t;

static os_unfair_lock s_agx_virt_lock = OS_UNFAIR_LOCK_INIT;
static pt_agx_virt_entry_t s_agx_virt_cache[PT_AGX_VIRT_CACHE_CAP];
static size_t s_agx_virt_count = 0;

static const char *pt_agx_virt_find_locked(Class cls, const char *raw_name, const char *gpu_gen) {
    for (size_t i = 0; i < s_agx_virt_count; i++) {
        if (((cls != Nil && s_agx_virt_cache[i].cls == cls) ||
             (s_agx_virt_cache[i].raw_name != NULL && strcmp(s_agx_virt_cache[i].raw_name, raw_name) == 0)) &&
            s_agx_virt_cache[i].gpu_gen != NULL && strcmp(s_agx_virt_cache[i].gpu_gen, gpu_gen) == 0) {
            return s_agx_virt_cache[i].virt_name;
        }
    }
    return NULL;
}

static const char *pt_virtualize_agx_class_name(const char *raw_name, Class cls) {
    size_t prefix_len = 0;
    const char *suffix = NULL;
    if (!pt_parse_agx_gpu_class_name(raw_name, &prefix_len, &suffix)) {
        return raw_name;
    }
    const char *eff_gen = pt_get_effective_gpu_gen_cstr();
    const char *gpu_gen = (eff_gen != NULL && eff_gen[0] != '\0') ? eff_gen : "G13G";

    os_unfair_lock_lock(&s_agx_virt_lock);
    const char *cached = pt_agx_virt_find_locked(cls, raw_name, gpu_gen);
    os_unfair_lock_unlock(&s_agx_virt_lock);
    if (cached != NULL) {
        return cached;
    }

    char built[256];
    int n = snprintf(built, sizeof(built), "%.*s%s%s",
                     (int)prefix_len, raw_name, gpu_gen, (suffix != NULL) ? suffix : "");
    if (n <= 0 || (size_t)n >= sizeof(built)) {
        return raw_name;
    }
    char *dup = strdup(built);
    if (dup == NULL) {
        return raw_name;
    }
    Class resolvedCls = cls;
    if (resolvedCls != Nil && class_isMetaClass(resolvedCls)) {
        extern const void *pt_orig_objc_lookUpClass(const char *name) __asm__("_objc_lookUpClass");
        Class lookedUp = (__bridge Class)pt_orig_objc_lookUpClass(raw_name);
        if (lookedUp != Nil && !class_isMetaClass(lookedUp)) {
            resolvedCls = lookedUp;
        } else {
            resolvedCls = Nil;
        }
    }

    os_unfair_lock_lock(&s_agx_virt_lock);
    cached = pt_agx_virt_find_locked(resolvedCls, raw_name, gpu_gen);
    if (cached != NULL) {
        os_unfair_lock_unlock(&s_agx_virt_lock);
        free(dup);
        return cached;
    }
    if (s_agx_virt_count < PT_AGX_VIRT_CACHE_CAP) {
        s_agx_virt_cache[s_agx_virt_count++] = (pt_agx_virt_entry_t){
            .cls = resolvedCls,
            .raw_name = raw_name,
            .virt_name = dup,
            .gpu_gen = gpu_gen,
        };
        os_unfair_lock_unlock(&s_agx_virt_lock);
        return dup;
    }
    os_unfair_lock_unlock(&s_agx_virt_lock);
    free(dup);
    return raw_name;
}

static Class pt_lookup_virtualized_agx_class(const char *virt_name) {
    size_t prefix_len = 0;
    const char *suffix = NULL;
    if (virt_name == NULL || !pt_parse_agx_gpu_class_name(virt_name, &prefix_len, &suffix)) {
        return Nil;
    }
    const char *eff_gen = pt_get_effective_gpu_gen_cstr();
    const char *gpu_gen = (eff_gen != NULL && eff_gen[0] != '\0') ? eff_gen : "G13G";
    size_t name_gen_len = (suffix != NULL && suffix >= virt_name + prefix_len)
        ? (size_t)(suffix - (virt_name + prefix_len))
        : 0U;
    if (strlen(gpu_gen) != name_gen_len || strncmp(virt_name + prefix_len, gpu_gen, name_gen_len) != 0) {
        return Nil;
    }

    Class found = Nil;
    os_unfair_lock_lock(&s_agx_virt_lock);
    for (size_t i = 0; i < s_agx_virt_count; i++) {
        if (s_agx_virt_cache[i].cls != Nil &&
            s_agx_virt_cache[i].virt_name != NULL &&
            s_agx_virt_cache[i].gpu_gen != NULL &&
            strcmp(s_agx_virt_cache[i].gpu_gen, gpu_gen) == 0 &&
            strcmp(s_agx_virt_cache[i].virt_name, virt_name) == 0) {
            found = s_agx_virt_cache[i].cls;
            break;
        }
    }
    os_unfair_lock_unlock(&s_agx_virt_lock);
    if (found != Nil) {
        return found;
    }

    static const char *const kHostAgxGens[] = {
        "G13G", "G13S", "G13C", "G13D", "G13X",
        "G14G", "G14S", "G14C", "G14D", "G14X",
        "G15G", "G15S", "G15C", "G15D", "G15X",
        "G16G", "G16S", "G16C", "G16D", "G16X",
        "G17G", "G17S", "G17C", "G17D", "G17X",
        "G13P", "G14P", "G15P", "G16P", "G17P",
    };
    for (size_t i = 0; i < sizeof(kHostAgxGens) / sizeof(kHostAgxGens[0]); i++) {
        char cand[256];
        int n = snprintf(cand, sizeof(cand), "%.*s%s%s",
                         (int)prefix_len, virt_name, kHostAgxGens[i], (suffix != NULL) ? suffix : "");
        if (n <= 0 || (size_t)n >= sizeof(cand)) {
            continue;
        }
        const void *raw = pt_orig_objc_lookUpClass(cand);
        if (raw != NULL) {
            Class realCls = (__bridge Class)raw;
            const char *realName = class_getName(realCls);
            if (realName != NULL && pt_parse_agx_gpu_class_name(realName, NULL, NULL)) {
                (void)pt_virtualize_agx_class_name(realName, realCls);
            }
            return realCls;
        }
    }
    return Nil;
}

static BOOL pt_is_app_owned_or_app_dynamic_objc_class(Class cls, const char *preloaded_img) {
    Class cur = cls;
    const char *cur_preloaded = preloaded_img;
    for (int hop = 0; hop < 4 && cur != Nil; hop++) {
        if (pt_is_hidden_runtime_class_ptr((__bridge const void *)cur)) {
            return NO;
        }
        const struct mach_header *cls_mh = dyld_image_header_containing_address((__bridge const void *)cur);
        if (cls_mh != NULL && pt_is_hidden_dyld_image_header(cls_mh)) {
            return NO;
        }
        const char *img = (cur_preloaded != NULL) ? cur_preloaded : class_getImageName(cur);
        if (img == NULL || img[0] == '\0') {
            const char *cname = class_getName(cur);
            if (cname != NULL && strncmp(cname, "NSKVONotifying_", 15) == 0) {
                cur = class_getSuperclass(cur);
                cur_preloaded = NULL;
                continue;
            }
            return YES;
        }
        if (pt_classify_caller_image_path(img, NULL) == PT_CALLER_PLAYTOOLS ||
            pt_is_registered_hidden_module(img)) {
            return NO;
        }
        pt_ensure_bundle_path_map();
        if (s_real_app_bundle_len > 0 &&
            pt_match_prefix_modulo_private(img, s_real_app_bundle_dir, s_real_app_bundle_len) != NULL) {
            return YES;
        }
        return NO;
    }
    return NO;
}

static BOOL pt_should_cloak_runtime_class_for_app(const char *cname, Class cls) {
    if (cls != Nil && pt_is_hidden_runtime_class_ptr((__bridge const void *)cls)) {
        return YES;
    }
    if (cls != Nil && pt_is_app_owned_or_app_dynamic_objc_class(cls, NULL)) {
        return NO;
    }
    if (cname != NULL &&
        (pt_is_hidden_playtools_class_name(cname) ||
         pt_is_registered_hidden_class(cname) ||
         (PT_HAS_PREFIX_LIT(cname, "MTL4") &&
          pt_get_reported_ios_version_override(NULL) != NULL))) {
        return YES;
    }
    if (cls != Nil && pt_is_class_in_hidden_image(cls)) {
        return YES;
    }
    if (cname != NULL &&
        pt_is_hidden_objc_class(cname) &&
        pt_should_hide_resolved_objc_class(cname, cls)) {
        return YES;
    }
    return NO;
}

static Class pt_visible_superclass_for_hidden_class(Class cls) {
    Class cur = (cls != Nil) ? class_getSuperclass(cls) : Nil;
    for (int hops = 0; hops < 16 && cur != Nil; hops++) {
        const char *sname = class_getName(cur);
        if (sname != NULL && !pt_should_cloak_runtime_class_for_app(sname, cur)) {
            return cur;
        }
        cur = class_getSuperclass(cur);
    }
    return [NSObject class];
}

static BOOL pt_is_hidden_objc_protocol_name_extended(const char *pname) {
    if (pname == NULL || pname[0] == '\0') {
        return NO;
    }
    if (pt_is_hidden_objc_protocol_name(pname) ||
        (PT_HAS_PREFIX_LIT(pname, "MTL4") && pt_get_reported_ios_version_override(NULL) != NULL)) {
        return YES;
    }
    static const char *const kPrefixes[] = {
        "_UINS", "UINS", "PSExternalSwizzle", "PSPlayShadow", "_TtP9PlayTools", "NSAccessibility"
    };
    static const char *const kSubstrs[] = { "PlayTools", "PlayCover", "MacOver" };
    static const char *const kExact[] = {
        "NSTextInputClient", "NSValidatedUserInterfaceItem", "NSUserInterfaceValidations",
        "NSMenuItemValidation", "NSToolbarItemValidation", "NSServicesMenuRequestor"
    };
    return pt_cstr_has_any_prefix(pname, kPrefixes, sizeof(kPrefixes) / sizeof(kPrefixes[0])) ||
           pt_cstr_has_any_substr(pname, kSubstrs, sizeof(kSubstrs) / sizeof(kSubstrs[0])) ||
           pt_cstr_in_list(pname, kExact, sizeof(kExact) / sizeof(kExact[0]));
}

#define PT_PROTO_HIDE_CACHE_SIZE 2048U
static _Atomic uint64_t s_proto_hide_cache[PT_PROTO_HIDE_CACHE_SIZE];

static BOOL pt_should_hide_objc_protocol(__unsafe_unretained Protocol *proto, const char *pname) {
    if (pname == NULL && proto != nil) {
        pname = protocol_getName(proto);
    }
    if (pname != NULL && pt_is_hidden_objc_protocol_name_extended(pname)) {
        return YES;
    }
    if (proto == nil) {
        return NO;
    }
    const void *paddr = (__bridge const void *)proto;
    uint64_t dyld_gen = atomic_load_explicit(&s_dyld_generation, memory_order_acquire) & 0xFFFFULL;
    pt_ptr_bool_cache_key_t ck;
    BOOL cached = NO;
    if (pt_ptr_bool_cache_try_get(s_proto_hide_cache, PT_PROTO_HIDE_CACHE_SIZE, paddr, dyld_gen, 0x3U, &ck, &cached)) {
        return cached;
    }

    BOOL hide = NO;
    const struct mach_header *mh = dyld_image_header_containing_address(paddr);
    if (mh != NULL && pt_is_hidden_dyld_image_header(mh)) {
        hide = YES;
    } else {
        const char *img = dyld_image_path_containing_address(paddr);
        if (img != NULL && pt_should_hide_dyld_image(img)) {
            if (pt_classify_caller_image_path(img, NULL) == PT_CALLER_PLAYTOOLS ||
                pt_is_registered_hidden_module(img)) {
                hide = YES;
            } else {
                pt_ensure_bundle_path_map();
                if (s_real_app_bundle_len == 0 ||
                    pt_match_prefix_modulo_private(img, s_real_app_bundle_dir, s_real_app_bundle_len) == NULL) {
                    hide = YES;
                }
            }
        }
    }
    pt_ptr_bool_cache_put(s_proto_hide_cache, &ck, hide);
    return hide;
}

#define PT_CLS_HIDE_CACHE_SIZE 4096U
#define PT_VIS_CLS_FAST_CACHE_SIZE 2048U
static _Atomic uint64_t s_cls_hide_cache[PT_CLS_HIDE_CACHE_SIZE];
static _Atomic uint64_t s_vis_cls_fast_cache[PT_VIS_CLS_FAST_CACHE_SIZE];

static inline uint64_t pt_cls_cache_gen(void) {
    uint64_t dyld_gen = atomic_load_explicit(&s_dyld_generation, memory_order_acquire);
    uint64_t reg_gen = pt_hidden_registry_generation();
    uint64_t heap_gen = atomic_load_explicit(&s_hidden_heap_cls_gen, memory_order_acquire);
    return ((dyld_gen * 1315423911ULL) + (reg_gen * 2654435761ULL) + (heap_gen * 2246822519ULL) +
            (pt_is_compat13_7_active() ? 0x8000ULL : 0ULL)) & 0xFFFFULL;
}

static inline BOOL pt_vis_cls_fast_cache_hit(Class cls, size_t *out_slot, uint64_t *out_tag_prefix) {
    if (cls == Nil) {
        return NO;
    }
    uintptr_t ckey = (uintptr_t)(__bridge const void *)cls;
    if ((ckey >> 48) != 0ULL || (ckey & 0x3ULL) != 0ULL) {
        if (out_tag_prefix != NULL) {
            *out_tag_prefix = 0ULL;
        }
        return NO;
    }
    uint64_t tag_prefix = (pt_cls_cache_gen() << 48) | (uint64_t)ckey;
    size_t slot = (size_t)(((ckey >> 2) * 11400714819323198485ULL) >> 53) & (PT_VIS_CLS_FAST_CACHE_SIZE - 1U);
    if (out_slot != NULL) {
        *out_slot = slot;
    }
    if (out_tag_prefix != NULL) {
        *out_tag_prefix = tag_prefix;
    }
    uint64_t entry = atomic_load_explicit(&s_vis_cls_fast_cache[slot], memory_order_relaxed);
    return ((entry & ~0x3ULL) == tag_prefix && (entry & 0x3ULL) == 0x3ULL);
}

static inline void pt_vis_cls_fast_cache_store_uncloaked(Class cls, size_t slot, uint64_t tag_prefix) {
    if (tag_prefix != 0ULL && !pt_is_address_in_playtools((__bridge const void *)cls)) {
        atomic_store_explicit(&s_vis_cls_fast_cache[slot], tag_prefix | 0x3ULL, memory_order_relaxed);
    }
}

static BOOL pt_should_hide_resolved_objc_class_with_image_uncached(const char *name, Class cls, const char *preloaded_img) {
    if (name != NULL && pt_parse_agx_gpu_class_name(name, NULL, NULL)) {
        if (cls != Nil) {
            (void)pt_virtualize_agx_class_name(name, cls);
        }
        return NO;
    }
    if (cls != Nil && pt_is_hidden_runtime_class_ptr((__bridge const void *)cls)) {
        return YES;
    }
    if (cls != Nil && pt_is_app_owned_or_app_dynamic_objc_class(cls, preloaded_img)) {
        return NO;
    }
    if (name != NULL && (pt_is_hidden_playtools_class_name(name) ||
                         (PT_HAS_PREFIX_LIT(name, "MTL4") &&
                          pt_get_reported_ios_version_override(NULL) != NULL))) {
        return YES;
    }
    if (preloaded_img != NULL) {
        if (pt_is_post13_7_hidden_framework_path(preloaded_img)) {
            return YES;
        }
        if (cls != Nil) {
            const struct mach_header *cls_mh = dyld_image_header_containing_address((__bridge const void *)cls);
            if (cls_mh != NULL && pt_is_hidden_dyld_image_header(cls_mh)) {
                return YES;
            }
        }
        if (pt_is_hidden_dyld_image_name(preloaded_img)) {
            if (pt_classify_caller_image_path(preloaded_img, NULL) == PT_CALLER_PLAYTOOLS ||
                pt_is_registered_hidden_module(preloaded_img)) {
                return YES;
            }
            pt_ensure_bundle_path_map();
            if (s_real_app_bundle_len == 0 ||
                pt_match_prefix_modulo_private(preloaded_img, s_real_app_bundle_dir, s_real_app_bundle_len) == NULL) {
                return YES;
            }
        }
    } else if (cls != Nil) {
        if (pt_is_hidden_post13_7_class(cls) || pt_is_class_in_hidden_image(cls)) {
            return YES;
        }
    }
    if (name == NULL || !pt_is_hidden_objc_class(name)) {
        return NO;
    }
    if (name[0] == 'N' && name[1] == 'S' && cls != Nil) {
        const char *img = (preloaded_img != NULL) ? preloaded_img : class_getImageName(cls);
        if (img != NULL) {
            pt_ensure_bundle_path_map();
            if (s_real_app_bundle_len > 0 &&
                pt_match_prefix_modulo_private(img, s_real_app_bundle_dir, s_real_app_bundle_len) != NULL) {
                return NO;
            }
            if (strcmp(name, "NSTask") == 0 ||
                strcmp(name, "NSConcreteTask") == 0 ||
                PT_HAS_PREFIX_LIT(name, "NSCursor") ||
                PT_HAS_PREFIX_LIT(name, "NSStatusBar") ||
                PT_HAS_PREFIX_LIT(name, "NSDockTile") ||
                PT_HAS_PREFIX_LIT(name, "NSOpenPanel") ||
                PT_HAS_PREFIX_LIT(name, "NSSavePanel") ||
                PT_HAS_PREFIX_LIT(name, "NSTouchBar") ||
                PT_HAS_PREFIX_LIT(name, "NSUserNotification") ||
                PT_HAS_PREFIX_LIT(name, "NSSharingService") ||
                strcmp(name, "NSPrintInfo") == 0 ||
                strcmp(name, "NSSound") == 0) {
                return YES;
            }
            if (pt_is_compat13_7_active() &&
                (strcmp(name, "NSAttributedStringMarkdownParsingOptions") == 0 ||
                 strcmp(name, "NSInflectionRule") == 0 ||
                 strcmp(name, "NSMorphology") == 0)) {
                return YES;
            }
            return (pt_is_hidden_dyld_image_name(img) ||
                    strstr(img, "/WindowManagement.framework/") != NULL ||
                    strstr(img, "/Shortcut.framework/") != NULL);
        }
    }
    return YES;
}

static BOOL pt_should_hide_resolved_objc_class_with_image(const char *name, Class cls, const char *preloaded_img) {
    const void *cptr = (cls != Nil) ? (__bridge const void *)cls : NULL;
    const char *cname = (cls != Nil) ? class_getName(cls) : NULL;
    BOOL can_cache = (cls != Nil && (name == NULL || (cname != NULL && (name == cname || strcmp(name, cname) == 0))));
    pt_ptr_bool_cache_key_t ck = { .cacheable = NO };
    BOOL cached = NO;
    if (can_cache &&
        pt_ptr_bool_cache_try_get(s_cls_hide_cache, PT_CLS_HIDE_CACHE_SIZE, cptr, pt_cls_cache_gen(), 0x3U, &ck, &cached)) {
        return cached;
    }
    BOOL hide = pt_should_hide_resolved_objc_class_with_image_uncached(name != NULL ? name : cname, cls, preloaded_img);
    if (can_cache) {
        pt_ptr_bool_cache_put(s_cls_hide_cache, &ck, hide);
    }
    return hide;
}

__attribute__((visibility("hidden"))) BOOL pt_should_hide_resolved_objc_class(const char *name, Class cls) {
    return pt_should_hide_resolved_objc_class_with_image(name, cls, NULL);
}

typedef enum {
    PT_CLS_LOOKUP_GET = 0,
    PT_CLS_LOOKUP_LOOKUP = 1,
    PT_CLS_LOOKUP_META = 2,
    PT_CLS_LOOKUP_REQUIRED = 3,
    PT_CLS_LOOKUP_NSCLASS = 4
} pt_cls_lookup_kind_t;

static const char *pt_copy_cfstring_utf8_for_lookup(CFStringRef str,
                                                    char stack_buf[256],
                                                    char **out_heap_buf) {
    *out_heap_buf = NULL;
    if (str == NULL) {
        return NULL;
    }
    const char *cstr = CFStringGetCStringPtr(str, kCFStringEncodingUTF8);
    if (cstr != NULL) {
        return cstr;
    }
    if (CFStringGetCString(str, stack_buf, 256, kCFStringEncodingUTF8)) {
        return stack_buf;
    }
    CFIndex max_sz = CFStringGetMaximumSizeForEncoding(CFStringGetLength(str), kCFStringEncodingUTF8) + 1;
    if (max_sz > 256 && max_sz <= 65536) {
        char *heap = (char *)malloc((size_t)max_sz);
        if (heap != NULL) {
            if (CFStringGetCString(str, heap, max_sz, kCFStringEncodingUTF8)) {
                *out_heap_buf = heap;
                return heap;
            }
            free(heap);
        }
    }
    return NULL;
}

static const void *pt_orig_class_lookup_call(pt_cls_lookup_kind_t kind, const char *name, CFStringRef cfName) {
    switch (kind) {
        case PT_CLS_LOOKUP_GET: return pt_orig_objc_getClass(name);
        case PT_CLS_LOOKUP_LOOKUP: return pt_orig_objc_lookUpClass(name);
        case PT_CLS_LOOKUP_META: return pt_orig_objc_getMetaClass(name);
        case PT_CLS_LOOKUP_REQUIRED: return pt_orig_objc_getRequiredClass(name);
        case PT_CLS_LOOKUP_NSCLASS: return pt_orig_NSClassFromString(cfName);
    }
}

static const void *pt_lookup_class_common(pt_cls_lookup_kind_t kind,
                                          const char *name,
                                          CFStringRef cfName,
                                          const void *caller) {
    BOOL has_input = (kind == PT_CLS_LOOKUP_NSCLASS) ? (cfName != NULL) : (name != NULL);
    if (!has_input || !pt_is_bypass_enabled() || pt_is_effective_system_or_playtools_caller(caller)) {
        return pt_orig_class_lookup_call(kind, name, cfName);
    }
    char stack_buf[256];
    char *heap_buf = NULL;
    const char *cstr = (kind == PT_CLS_LOOKUP_NSCLASS)
        ? pt_copy_cfstring_utf8_for_lookup(cfName, stack_buf, &heap_buf)
        : name;
    if (cstr != NULL) {
        Class agxVirt = pt_lookup_virtualized_agx_class(cstr);
        if (agxVirt != Nil) {
            free(heap_buf);
            return (kind == PT_CLS_LOOKUP_META)
                ? (__bridge const void *)object_getClass((id)agxVirt)
                : (__bridge const void *)agxVirt;
        }
        if (pt_is_hidden_playtools_class_name(cstr) ||
            pt_parse_agx_gpu_class_name(cstr, NULL, NULL) ||
            pt_is_hidden_objc_class(cstr)) {
            const void *probe = (cstr[0] == 'N' && cstr[1] == 'S' &&
                                 (kind == PT_CLS_LOOKUP_GET || kind == PT_CLS_LOOKUP_NSCLASS))
                ? pt_orig_class_lookup_call(kind, cstr, cfName)
                : pt_orig_objc_lookUpClass(cstr);
            if (probe != NULL && !pt_should_hide_resolved_objc_class(cstr, (__bridge Class)probe)) {
                const void *ret = (kind == PT_CLS_LOOKUP_META || kind == PT_CLS_LOOKUP_REQUIRED)
                    ? pt_orig_class_lookup_call(kind, name, cfName)
                    : probe;
                free(heap_buf);
                return ret;
            }
            PT_DEBUG_TRACE("dyld", "hid class=%s", cstr);
            free(heap_buf);
            return NULL;
        }
    }
    const void *cls = (kind == PT_CLS_LOOKUP_META || kind == PT_CLS_LOOKUP_REQUIRED)
        ? pt_orig_objc_lookUpClass(cstr)
        : pt_orig_class_lookup_call(kind, cstr, cfName);
    if (cls != NULL) {
        const char *resolved_name = (kind == PT_CLS_LOOKUP_NSCLASS) ? class_getName((__bridge Class)cls) : NULL;
        const char *check_name = (resolved_name != NULL && resolved_name[0] != '\0') ? resolved_name : cstr;
        if (pt_should_hide_resolved_objc_class(check_name, (__bridge Class)cls)) {
            PT_DEBUG_TRACE("dyld", "hid resolved class=%s", check_name != NULL ? check_name : "(null)");
            free(heap_buf);
            return NULL;
        }
    }
    free(heap_buf);
    if (kind == PT_CLS_LOOKUP_META || kind == PT_CLS_LOOKUP_REQUIRED) {
        return pt_orig_class_lookup_call(kind, name, cfName);
    }
    return cls;
}

static const void *pt_objc_getClass(const char *name) {
    return pt_lookup_class_common(PT_CLS_LOOKUP_GET, name, NULL, __builtin_return_address(0));
}

static const void *pt_objc_lookUpClass(const char *name) {
    return pt_lookup_class_common(PT_CLS_LOOKUP_LOOKUP, name, NULL, __builtin_return_address(0));
}

static const void *pt_objc_getMetaClass(const char *name) {
    return pt_lookup_class_common(PT_CLS_LOOKUP_META, name, NULL, __builtin_return_address(0));
}

static const void *pt_objc_getRequiredClass(const char *name) {
    return pt_lookup_class_common(PT_CLS_LOOKUP_REQUIRED, name, NULL, __builtin_return_address(0));
}

static const void *pt_NSClassFromString(CFStringRef aClassName) {
    return pt_lookup_class_common(PT_CLS_LOOKUP_NSCLASS, NULL, aClassName, __builtin_return_address(0));
}

static inline uint64_t pt_fnv1a_cstr(const char *s) {
    uint64_t h = 14695981039346656037ULL;
    const unsigned char *p = (const unsigned char *)s;
    while (*p != '\0') {
        h ^= (uint64_t)(*p++);
        h *= 1099511628211ULL;
    }
    return h;
}

static const char **pt_objc_copyImageNames(unsigned int *outCount) {
    unsigned int count = 0;
    const char **names = objc_copyImageNames(&count);
    const void *caller = __builtin_return_address(0);
    if (names != NULL && pt_is_bypass_enabled() &&
        !pt_is_effective_system_or_playtools_caller(caller)) {
        pt_shield_hit(PT_SHIELD_OBJC_INTROSPECTION_CLOAK);
        size_t ht_cap = 64U;
        while (ht_cap < (size_t)count * 2U && ht_cap < (1U << 20)) {
            ht_cap <<= 1U;
        }
        const char **ht = (count > 0) ? (const char **)calloc(ht_cap, sizeof(const char *)) : NULL;
        size_t ht_mask = ht_cap - 1U;
        unsigned int writeIdx = 0;
        for (unsigned int i = 0; i < count; i++) {
            const char *name = names[i];
            if (name == NULL || pt_should_hide_dyld_image(name)) {
                continue;
            }
            const char *sanitized = pt_sanitize_image_path_for_app(name);
            if (sanitized == NULL) {
                continue;
            }
            BOOL dup = NO;
            if (ht != NULL) {
                size_t slot = (size_t)pt_fnv1a_cstr(sanitized) & ht_mask;
                for (size_t probe = 0; probe < ht_cap; probe++) {
                    const char *entry = ht[slot];
                    if (entry == NULL) {
                        ht[slot] = sanitized;
                        break;
                    }
                    if (entry == sanitized || strcmp(entry, sanitized) == 0) {
                        dup = YES;
                        break;
                    }
                    slot = (slot + 1U) & ht_mask;
                }
            } else {
                for (unsigned int j = 0; j < writeIdx; j++) {
                    if (names[j] == sanitized || strcmp(names[j], sanitized) == 0) {
                        dup = YES;
                        break;
                    }
                }
            }
            if (!dup) {
                names[writeIdx++] = sanitized;
            }
        }
        free((void *)ht);
        if (writeIdx == 0) {
            free((void *)names);
            if (outCount != NULL) {
                *outCount = 0;
            }
            return NULL;
        }
        names[writeIdx] = NULL;
        if (outCount != NULL) {
            *outCount = writeIdx;
        }
        return names;
    }
    if (outCount != NULL) {
        *outCount = count;
    }
    return names;
}

static const char *pt_class_getImageName(Class cls) {
    const void *caller = __builtin_return_address(0);
    if (cls != Nil && pt_is_bypass_enabled() &&
        !pt_is_effective_system_or_playtools_caller(caller)) {
        const char *clsName = class_getName(cls);
        if (clsName != NULL && pt_parse_agx_gpu_class_name(clsName, NULL, NULL)) {
            (void)pt_virtualize_agx_class_name(clsName, cls);
            return "/System/Library/Frameworks/Metal.framework/Metal";
        }
        const char *name = class_getImageName(cls);
        if (name != NULL && pt_is_post13_7_hidden_framework_path(name)) {
            pt_shield_hit(PT_SHIELD_OBJC_INTROSPECTION_CLOAK);
            return NULL;
        }
        if (pt_should_hide_resolved_objc_class_with_image(class_getName(cls), cls, name)) {
            pt_shield_hit(PT_SHIELD_OBJC_INTROSPECTION_CLOAK);
            return NULL;
        }
        if (name != NULL) {
            if (pt_is_hidden_dyld_image_name(name)) {
                pt_shield_hit(PT_SHIELD_OBJC_INTROSPECTION_CLOAK);
                return pt_fallback_system_image_path();
            }
            const char *san = pt_sanitize_image_path_for_app(name);
            if (san != name) {
                pt_shield_hit(PT_SHIELD_OBJC_INTROSPECTION_CLOAK);
            }
            return san;
        }
        return name;
    }
    return class_getImageName(cls);
}

static const void *pt_objc_getProtocol(const char *name) {
    if (name == NULL) {
        return NULL;
    }
    BOOL appCaller = (pt_is_bypass_enabled() &&
                      !pt_is_effective_system_or_playtools_caller(__builtin_return_address(0)));
    if (appCaller && pt_is_hidden_objc_protocol_name_extended(name)) {
        pt_shield_hit(PT_SHIELD_OBJC_INTROSPECTION_CLOAK);
        return NULL;
    }
    Protocol * __unsafe_unretained proto = objc_getProtocol(name);
    if (appCaller && proto != nil && pt_should_hide_objc_protocol(proto, name)) {
        return NULL;
    }
    return (__bridge const void *)proto;
}

extern const void *pt_orig_NSProtocolFromString(__unsafe_unretained NSString *namestr) __asm__("_NSProtocolFromString");

static const void *pt_NSProtocolFromString(__unsafe_unretained NSString *namestr) {
    if (namestr != nil && pt_is_bypass_enabled() &&
        !pt_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        char buf[256];
        char *heap_buf = NULL;
        const char *cstr = pt_copy_cfstring_utf8_for_lookup((__bridge CFStringRef)namestr, buf, &heap_buf);
        if (cstr != NULL && pt_is_hidden_objc_protocol_name_extended(cstr)) {
            free(heap_buf);
            return NULL;
        }
        const void *protoPtr = pt_orig_NSProtocolFromString(namestr);
        Protocol * __unsafe_unretained proto = (__bridge Protocol *)protoPtr;
        if (proto != nil && pt_should_hide_objc_protocol(proto, cstr)) {
            free(heap_buf);
            return NULL;
        }
        free(heap_buf);
        return protoPtr;
    }
    return pt_orig_NSProtocolFromString(namestr);
}

#define PT_FINISH_COMPACTED_LIST(arr, writeIdx, outCount, null_val) do { \
    if ((writeIdx) == 0U) { \
        free((void *)(arr)); \
        if ((outCount) != NULL) *(outCount) = 0U; \
        return NULL; \
    } \
    (arr)[(writeIdx)] = (null_val); \
    if ((outCount) != NULL) *(outCount) = (writeIdx); \
    return (arr); \
} while (0)

typedef enum {
    PT_HG_MTL_DEVICE = 1,
    PT_HG_PROCESS_INFO = 2,
    PT_HG_WINDOW_SCENE = 3,
    PT_HG_APP_OR_VC = 4,
    PT_HG_UI_CONTROL = 5,
    PT_HG_UI_BUTTON = 6,
    PT_HG_TRAIT_COLLECTION = 7,
    PT_HG_CL_MANAGER = 8,
    PT_HG_MTL_COMPILE_OPTS = 9,
    PT_HG_CADISPLAYLINK = 10,
    PT_HG_UI_ACTION = 11,
    PT_HG_GC_CONTROLLER = 12,
    PT_HG_UI_IMAGE = 13,
    PT_HG_CA_METAL_LAYER = 14,
    PT_HG_UI_IMAGE_SYMBOL_CONFIG = 15,
    PT_HG_AS_WEBAUTH = 16,
} pt_hidden_cls_group_t;

enum {
    PT_HR_COMPAT13        = 1U << 0,
    PT_HR_INST_SEL        = 1U << 1,
    PT_HR_CLS_SEL         = 1U << 2,
    PT_HR_PROP            = 1U << 3,
    PT_HR_COMPAT_OVERRIDE = 1U << 4,
};

typedef struct {
    const char *name;
    uint16_t group;
    uint16_t flags;
} pt_hidden_member_rule_t;

static const pt_hidden_member_rule_t kHiddenMemberRules[] = {
    // MTLDevice always-hidden
    { "isLowPower", PT_HG_MTL_DEVICE, PT_HR_INST_SEL },
    { "lowPower", PT_HG_MTL_DEVICE, PT_HR_PROP },
    { "isHeadless", PT_HG_MTL_DEVICE, PT_HR_INST_SEL },
    { "headless", PT_HG_MTL_DEVICE, PT_HR_PROP },
    { "isRemovable", PT_HG_MTL_DEVICE, PT_HR_INST_SEL },
    { "removable", PT_HG_MTL_DEVICE, PT_HR_PROP },
    { "location", PT_HG_MTL_DEVICE, PT_HR_INST_SEL | PT_HR_PROP },
    { "locationNumber", PT_HG_MTL_DEVICE, PT_HR_INST_SEL | PT_HR_PROP },
    { "peerGroupID", PT_HG_MTL_DEVICE, PT_HR_INST_SEL | PT_HR_PROP },
    { "peerIndex", PT_HG_MTL_DEVICE, PT_HR_INST_SEL | PT_HR_PROP },
    { "peerCount", PT_HG_MTL_DEVICE, PT_HR_INST_SEL | PT_HR_PROP },
    // MTLDevice compat13-hidden
    { "recommendedMaxWorkingSetSize", PT_HG_MTL_DEVICE, PT_HR_COMPAT13 | PT_HR_INST_SEL | PT_HR_PROP },
    { "architecture", PT_HG_MTL_DEVICE, PT_HR_COMPAT13 | PT_HR_INST_SEL | PT_HR_PROP },
    { "supportsBCTextureCompression", PT_HG_MTL_DEVICE, PT_HR_COMPAT13 | PT_HR_INST_SEL | PT_HR_PROP },
    { "supports32BitFloatFiltering", PT_HG_MTL_DEVICE, PT_HR_COMPAT13 | PT_HR_INST_SEL | PT_HR_PROP },
    { "supports32BitMSAA", PT_HG_MTL_DEVICE, PT_HR_COMPAT13 | PT_HR_INST_SEL | PT_HR_PROP },
    { "supportsRaytracing", PT_HG_MTL_DEVICE, PT_HR_COMPAT13 | PT_HR_INST_SEL | PT_HR_PROP },
    { "supportsRaytracingFromRender", PT_HG_MTL_DEVICE, PT_HR_COMPAT13 | PT_HR_INST_SEL | PT_HR_PROP },
    { "supportsPrimitiveMotionBlur", PT_HG_MTL_DEVICE, PT_HR_COMPAT13 | PT_HR_INST_SEL | PT_HR_PROP },
    { "supportsFunctionPointers", PT_HG_MTL_DEVICE, PT_HR_COMPAT13 | PT_HR_INST_SEL | PT_HR_PROP },
    { "supportsFunctionPointersFromRender", PT_HG_MTL_DEVICE, PT_HR_COMPAT13 | PT_HR_INST_SEL | PT_HR_PROP },
    { "supportsDynamicLibraries", PT_HG_MTL_DEVICE, PT_HR_COMPAT13 | PT_HR_INST_SEL | PT_HR_PROP },
    { "supportsRenderDynamicLibraries", PT_HG_MTL_DEVICE, PT_HR_COMPAT13 | PT_HR_INST_SEL | PT_HR_PROP },
    { "supportsPullModelInterpolation", PT_HG_MTL_DEVICE, PT_HR_COMPAT13 | PT_HR_INST_SEL | PT_HR_PROP },
    { "supportsShaderBarycentricCoordinates", PT_HG_MTL_DEVICE, PT_HR_COMPAT13 | PT_HR_INST_SEL | PT_HR_PROP },
    { "areBarycentricCoordsSupported", PT_HG_MTL_DEVICE, PT_HR_COMPAT13 | PT_HR_INST_SEL },
    { "barycentricCoordsSupported", PT_HG_MTL_DEVICE, PT_HR_COMPAT13 | PT_HR_PROP },
    { "supportsQueryTextureLOD", PT_HG_MTL_DEVICE, PT_HR_COMPAT13 | PT_HR_INST_SEL | PT_HR_PROP },
    { "supportsCounterSampling:", PT_HG_MTL_DEVICE, PT_HR_COMPAT13 | PT_HR_INST_SEL },
    { "counterSets", PT_HG_MTL_DEVICE, PT_HR_COMPAT13 | PT_HR_INST_SEL | PT_HR_PROP },
    { "sparseTileSizeInBytes", PT_HG_MTL_DEVICE, PT_HR_COMPAT13 | PT_HR_INST_SEL | PT_HR_PROP },
    { "newDynamicLibrary:error:", PT_HG_MTL_DEVICE, PT_HR_COMPAT13 | PT_HR_INST_SEL },
    { "newDynamicLibraryWithURL:error:", PT_HG_MTL_DEVICE, PT_HR_COMPAT13 | PT_HR_INST_SEL },
    { "newVisibleFunctionTableWithDescriptor:", PT_HG_MTL_DEVICE, PT_HR_COMPAT13 | PT_HR_INST_SEL },
    { "newLibraryWithStitchedDescriptor:error:", PT_HG_MTL_DEVICE, PT_HR_COMPAT13 | PT_HR_INST_SEL },
    { "newLibraryWithStitchedDescriptor:completionHandler:", PT_HG_MTL_DEVICE, PT_HR_COMPAT13 | PT_HR_INST_SEL },
    { "newAccelerationStructureWithSize:", PT_HG_MTL_DEVICE, PT_HR_COMPAT13 | PT_HR_INST_SEL },
    { "newAccelerationStructureWithDescriptor:", PT_HG_MTL_DEVICE, PT_HR_COMPAT13 | PT_HR_INST_SEL },
    { "newBinaryArchiveWithDescriptor:error:", PT_HG_MTL_DEVICE, PT_HR_COMPAT13 | PT_HR_INST_SEL },
    { "newCounterSampleBufferWithDescriptor:error:", PT_HG_MTL_DEVICE, PT_HR_COMPAT13 | PT_HR_INST_SEL },
    { "newIntersectionFunctionTableWithDescriptor:", PT_HG_MTL_DEVICE, PT_HR_COMPAT13 | PT_HR_INST_SEL },
    // MTLDevice Metal 4 (hidden in compat13_7 and compat18_3)
    { "newCommandAllocator", PT_HG_MTL_DEVICE, PT_HR_COMPAT_OVERRIDE | PT_HR_INST_SEL },
    { "newCommandAllocatorWithDescriptor:error:", PT_HG_MTL_DEVICE, PT_HR_COMPAT_OVERRIDE | PT_HR_INST_SEL },
    { "newMTL4CommandQueue", PT_HG_MTL_DEVICE, PT_HR_COMPAT_OVERRIDE | PT_HR_INST_SEL },
    { "newMTL4CommandQueueWithDescriptor:error:", PT_HG_MTL_DEVICE, PT_HR_COMPAT_OVERRIDE | PT_HR_INST_SEL },
    { "newCommandBuffer", PT_HG_MTL_DEVICE, PT_HR_COMPAT_OVERRIDE | PT_HR_INST_SEL },
    { "newArgumentTableWithDescriptor:error:", PT_HG_MTL_DEVICE, PT_HR_COMPAT_OVERRIDE | PT_HR_INST_SEL },
    { "newCompilerWithDescriptor:error:", PT_HG_MTL_DEVICE, PT_HR_COMPAT_OVERRIDE | PT_HR_INST_SEL },
    { "newArchiveWithURL:error:", PT_HG_MTL_DEVICE, PT_HR_COMPAT_OVERRIDE | PT_HR_INST_SEL },
    { "newCounterHeapWithDescriptor:error:", PT_HG_MTL_DEVICE, PT_HR_COMPAT_OVERRIDE | PT_HR_INST_SEL },
    { "newTextureViewPoolWithDescriptor:error:", PT_HG_MTL_DEVICE, PT_HR_COMPAT_OVERRIDE | PT_HR_INST_SEL },
    // CAMetalLayer
    { "displaySyncEnabled", PT_HG_CA_METAL_LAYER, PT_HR_INST_SEL | PT_HR_PROP },
    { "setDisplaySyncEnabled:", PT_HG_CA_METAL_LAYER, PT_HR_INST_SEL },
    { "wantsExtendedDynamicRangeContent", PT_HG_CA_METAL_LAYER, PT_HR_COMPAT13 | PT_HR_INST_SEL | PT_HR_PROP },
    { "setWantsExtendedDynamicRangeContent:", PT_HG_CA_METAL_LAYER, PT_HR_COMPAT13 | PT_HR_INST_SEL },
    { "EDRMetadata", PT_HG_CA_METAL_LAYER, PT_HR_COMPAT13 | PT_HR_INST_SEL | PT_HR_PROP },
    { "setEDRMetadata:", PT_HG_CA_METAL_LAYER, PT_HR_COMPAT13 | PT_HR_INST_SEL },
    { "developerHUDProperties", PT_HG_CA_METAL_LAYER, PT_HR_COMPAT13 | PT_HR_INST_SEL | PT_HR_PROP },
    { "setDeveloperHUDProperties:", PT_HG_CA_METAL_LAYER, PT_HR_COMPAT13 | PT_HR_INST_SEL },
    { "residencySet", PT_HG_CA_METAL_LAYER, PT_HR_COMPAT_OVERRIDE | PT_HR_INST_SEL | PT_HR_PROP },
    { "setResidencySet:", PT_HG_CA_METAL_LAYER, PT_HR_COMPAT_OVERRIDE | PT_HR_INST_SEL },
    // ProcessInfo
    { "macCatalystVersionIsAtLeastVersion:", PT_HG_PROCESS_INFO, PT_HR_INST_SEL },
    { "macCatalystVersion", PT_HG_PROCESS_INFO, PT_HR_INST_SEL | PT_HR_PROP },
    { "automaticTerminationSupportEnabled", PT_HG_PROCESS_INFO, PT_HR_INST_SEL | PT_HR_PROP },
    { "setAutomaticTerminationSupportEnabled:", PT_HG_PROCESS_INFO, PT_HR_INST_SEL },
    { "disableAutomaticTermination:", PT_HG_PROCESS_INFO, PT_HR_INST_SEL },
    { "enableAutomaticTermination:", PT_HG_PROCESS_INFO, PT_HR_INST_SEL },
    { "disableSuddenTermination", PT_HG_PROCESS_INFO, PT_HR_INST_SEL },
    { "enableSuddenTermination", PT_HG_PROCESS_INFO, PT_HR_INST_SEL },
    { "userName", PT_HG_PROCESS_INFO, PT_HR_INST_SEL | PT_HR_PROP },
    { "fullUserName", PT_HG_PROCESS_INFO, PT_HR_INST_SEL | PT_HR_PROP },
    { "isiOSAppOnMac", PT_HG_PROCESS_INFO, PT_HR_COMPAT13 | PT_HR_INST_SEL | PT_HR_PROP },
    { "iOSAppOnMac", PT_HG_PROCESS_INFO, PT_HR_COMPAT13 | PT_HR_PROP },
    { "isiOSAppOnVision", PT_HG_PROCESS_INFO, PT_HR_COMPAT13 | PT_HR_INST_SEL | PT_HR_PROP },
    { "iOSAppOnVision", PT_HG_PROCESS_INFO, PT_HR_COMPAT13 | PT_HR_PROP },
    // WindowScene
    { "titlebar", PT_HG_WINDOW_SCENE, PT_HR_INST_SEL | PT_HR_PROP },
    { "sizeRestrictions", PT_HG_WINDOW_SCENE, PT_HR_COMPAT13 | PT_HR_INST_SEL | PT_HR_PROP },
    // UIApplication / UIViewController
    { "toggleKeymapEditor:", PT_HG_APP_OR_VC, PT_HR_INST_SEL },
    { "rotateView:", PT_HG_APP_OR_VC, PT_HR_INST_SEL },
    // UIControl
    { "addAction:forControlEvents:", PT_HG_UI_CONTROL, PT_HR_COMPAT13 | PT_HR_INST_SEL },
    { "removeAction:forControlEvents:", PT_HG_UI_CONTROL, PT_HR_COMPAT13 | PT_HR_INST_SEL },
    { "removeActionForIdentifier:forControlEvents:", PT_HG_UI_CONTROL, PT_HR_COMPAT13 | PT_HR_INST_SEL },
    { "enumerateEventHandlers:", PT_HG_UI_CONTROL, PT_HR_COMPAT13 | PT_HR_INST_SEL },
    { "contextMenuInteraction", PT_HG_UI_CONTROL, PT_HR_COMPAT13 | PT_HR_INST_SEL | PT_HR_PROP },
    { "isContextMenuInteractionEnabled", PT_HG_UI_CONTROL, PT_HR_COMPAT13 | PT_HR_INST_SEL },
    { "contextMenuInteractionEnabled", PT_HG_UI_CONTROL, PT_HR_COMPAT13 | PT_HR_PROP },
    { "setContextMenuInteractionEnabled:", PT_HG_UI_CONTROL, PT_HR_COMPAT13 | PT_HR_INST_SEL },
    { "showsMenuAsPrimaryAction", PT_HG_UI_CONTROL, PT_HR_COMPAT13 | PT_HR_INST_SEL | PT_HR_PROP },
    { "setShowsMenuAsPrimaryAction:", PT_HG_UI_CONTROL, PT_HR_COMPAT13 | PT_HR_INST_SEL },
    // UIButton
    { "initWithFrame:primaryAction:", PT_HG_UI_BUTTON, PT_HR_COMPAT13 | PT_HR_INST_SEL },
    { "menu", PT_HG_UI_BUTTON, PT_HR_COMPAT13 | PT_HR_INST_SEL | PT_HR_PROP },
    { "setMenu:", PT_HG_UI_BUTTON, PT_HR_COMPAT13 | PT_HR_INST_SEL },
    { "buttonWithType:primaryAction:", PT_HG_UI_BUTTON, PT_HR_COMPAT13 | PT_HR_CLS_SEL },
    { "systemButtonWithPrimaryAction:", PT_HG_UI_BUTTON, PT_HR_COMPAT13 | PT_HR_CLS_SEL },
    // UITraitCollection
    { "activeAppearance", PT_HG_TRAIT_COLLECTION, PT_HR_COMPAT13 | PT_HR_INST_SEL | PT_HR_PROP },
    { "toolbarItemPresentationSize", PT_HG_TRAIT_COLLECTION, PT_HR_COMPAT13 | PT_HR_INST_SEL | PT_HR_PROP },
    // CLLocationManager
    { "accuracyAuthorization", PT_HG_CL_MANAGER, PT_HR_COMPAT13 | PT_HR_INST_SEL | PT_HR_PROP },
    { "requestTemporaryFullAccuracyAuthorizationWithPurposeKey:completion:", PT_HG_CL_MANAGER, PT_HR_COMPAT13 | PT_HR_INST_SEL },
    // MTLCompileOptions
    { "libraryType", PT_HG_MTL_COMPILE_OPTS, PT_HR_COMPAT13 | PT_HR_INST_SEL | PT_HR_PROP },
    { "setLibraryType:", PT_HG_MTL_COMPILE_OPTS, PT_HR_COMPAT13 | PT_HR_INST_SEL },
    { "preserveInvariance", PT_HG_MTL_COMPILE_OPTS, PT_HR_COMPAT13 | PT_HR_INST_SEL | PT_HR_PROP },
    { "setPreserveInvariance:", PT_HG_MTL_COMPILE_OPTS, PT_HR_COMPAT13 | PT_HR_INST_SEL },
    // CADisplayLink
    { "preferredFrameRateRange", PT_HG_CADISPLAYLINK, PT_HR_COMPAT13 | PT_HR_INST_SEL | PT_HR_PROP },
    { "setPreferredFrameRateRange:", PT_HG_CADISPLAYLINK, PT_HR_COMPAT13 | PT_HR_INST_SEL },
    // UIAction / GCController / UIImage
    { "actionWithHandler:", PT_HG_UI_ACTION, PT_HR_COMPAT13 | PT_HR_CLS_SEL },
    { "current", PT_HG_GC_CONTROLLER, PT_HR_COMPAT13 | PT_HR_CLS_SEL | PT_HR_PROP },
    { "shouldMonitorBackgroundEvents", PT_HG_GC_CONTROLLER, PT_HR_COMPAT13 | PT_HR_CLS_SEL | PT_HR_PROP },
    { "setShouldMonitorBackgroundEvents:", PT_HG_GC_CONTROLLER, PT_HR_COMPAT13 | PT_HR_CLS_SEL },
    { "systemImageNamed:variableValue:withConfiguration:", PT_HG_UI_IMAGE, PT_HR_COMPAT13 | PT_HR_CLS_SEL },
    // UIImageSymbolConfiguration (iOS 15+)
    { "configurationWithHierarchicalColor:", PT_HG_UI_IMAGE_SYMBOL_CONFIG, PT_HR_COMPAT13 | PT_HR_CLS_SEL },
    { "configurationWithPaletteColors:", PT_HG_UI_IMAGE_SYMBOL_CONFIG, PT_HR_COMPAT13 | PT_HR_CLS_SEL },
    { "configurationPreferringMulticolor", PT_HG_UI_IMAGE_SYMBOL_CONFIG, PT_HR_COMPAT13 | PT_HR_CLS_SEL },
    { "configurationPreferringMonochrome", PT_HG_UI_IMAGE_SYMBOL_CONFIG, PT_HR_COMPAT13 | PT_HR_CLS_SEL },
    // ASWebAuthenticationSession (iOS 17.4+)
    { "initWithURL:callback:completionHandler:", PT_HG_AS_WEBAUTH, PT_HR_COMPAT13 | PT_HR_INST_SEL },
    { "additionalHeaderFields", PT_HG_AS_WEBAUTH, PT_HR_COMPAT13 | PT_HR_INST_SEL | PT_HR_PROP },
    { "setAdditionalHeaderFields:", PT_HG_AS_WEBAUTH, PT_HR_COMPAT13 | PT_HR_INST_SEL },
};

static BOOL pt_class_is_or_inherits_from(Class cls, const char *targetName) {
    if (cls == Nil || targetName == NULL) {
        return NO;
    }
    for (Class cur = cls; cur != Nil; cur = class_getSuperclass(cur)) {
        const char *cname = class_getName(cur);
        if (cname != NULL && strcmp(cname, targetName) == 0) {
            return YES;
        }
    }
    return NO;
}

static BOOL pt_class_is_mtl_device(Class cls) {
    if (cls == Nil) {
        return NO;
    }
    if (pt_class_is_or_inherits_from(cls, "_MTLDevice")) {
        return YES;
    }
    const char *cname = class_getName(cls);
    return (cname != NULL &&
            strstr(cname, "Device") != NULL &&
            (strstr(cname, "MTL") != NULL || strstr(cname, "AGX") != NULL));
}

static BOOL pt_class_matches_group(Class cls, pt_hidden_cls_group_t group) {
    switch (group) {
        case PT_HG_MTL_DEVICE: return pt_class_is_mtl_device(cls);
        case PT_HG_PROCESS_INFO: return pt_class_is_or_inherits_from(cls, "NSProcessInfo") || pt_class_is_or_inherits_from(cls, "_NSSwiftProcessInfo");
        case PT_HG_WINDOW_SCENE: return pt_class_is_or_inherits_from(cls, "UIWindowScene");
        case PT_HG_APP_OR_VC: return pt_class_is_or_inherits_from(cls, "UIApplication") || pt_class_is_or_inherits_from(cls, "UIViewController");
        case PT_HG_UI_CONTROL: return pt_class_is_or_inherits_from(cls, "UIControl");
        case PT_HG_UI_BUTTON: return pt_class_is_or_inherits_from(cls, "UIButton");
        case PT_HG_TRAIT_COLLECTION: return pt_class_is_or_inherits_from(cls, "UITraitCollection");
        case PT_HG_CL_MANAGER: return pt_class_is_or_inherits_from(cls, "CLLocationManager");
        case PT_HG_MTL_COMPILE_OPTS: return pt_class_is_or_inherits_from(cls, "MTLCompileOptions");
        case PT_HG_CADISPLAYLINK: return pt_class_is_or_inherits_from(cls, "CADisplayLink");
        case PT_HG_UI_ACTION: return pt_class_is_or_inherits_from(cls, "UIAction");
        case PT_HG_GC_CONTROLLER: return pt_class_is_or_inherits_from(cls, "GCController");
        case PT_HG_UI_IMAGE: return pt_class_is_or_inherits_from(cls, "UIImage");
        case PT_HG_CA_METAL_LAYER: return pt_class_is_or_inherits_from(cls, "CAMetalLayer");
        case PT_HG_UI_IMAGE_SYMBOL_CONFIG: return pt_class_is_or_inherits_from(cls, "UIImageSymbolConfiguration");
        case PT_HG_AS_WEBAUTH: return pt_class_is_or_inherits_from(cls, "ASWebAuthenticationSession");
    }
    return NO;
}

static BOOL pt_rules_match_group_and_name(pt_hidden_cls_group_t group,
                                          const char *name,
                                          uint16_t required_flag,
                                          BOOL includeCompat13) {
    if (name == NULL || name[0] == '\0') {
        return NO;
    }
    BOOL hasOverride = (pt_get_reported_ios_version_override(NULL) != NULL);
    char c0 = name[0];
    for (size_t i = 0; i < sizeof(kHiddenMemberRules) / sizeof(kHiddenMemberRules[0]); i++) {
        const pt_hidden_member_rule_t *r = &kHiddenMemberRules[i];
        if (r->group == group &&
            (r->flags & required_flag) != 0U &&
            (includeCompat13 || (r->flags & PT_HR_COMPAT13) == 0U) &&
            (hasOverride || (r->flags & PT_HR_COMPAT_OVERRIDE) == 0U) &&
            r->name[0] == c0 &&
            strcmp(r->name, name) == 0) {
            return YES;
        }
    }
    return NO;
}

static BOOL pt_is_hidden_mtl_device_selector_name(const char *sname, BOOL includeCompat13) {
    return pt_rules_match_group_and_name(PT_HG_MTL_DEVICE, sname, PT_HR_INST_SEL, includeCompat13);
}

static BOOL pt_is_hidden_protocol_property_name(const char *protoName, const char *pname) {
    if (pname == NULL || pname[0] == '\0') {
        return NO;
    }
    if (strstr(pname, "macCatalyst") != NULL ||
        strstr(pname, "iOSAppOnMac") != NULL ||
        strstr(pname, "iOSAppOnVision") != NULL) {
        return YES;
    }
    if (protoName == NULL || protoName[0] == '\0') {
        return NO;
    }
    pt_hidden_cls_group_t grp = (pt_hidden_cls_group_t)0;
    if (strcmp(protoName, "MTLDevice") == 0) {
        grp = PT_HG_MTL_DEVICE;
    } else if (strstr(protoName, "WindowScene") != NULL) {
        grp = PT_HG_WINDOW_SCENE;
    } else if (strstr(protoName, "ProcessInfo") != NULL) {
        grp = PT_HG_PROCESS_INFO;
    } else if (strcmp(protoName, "UIControl") == 0 || strcmp(protoName, "UIControlProtocol") == 0) {
        grp = PT_HG_UI_CONTROL;
    } else {
        return NO;
    }
    return pt_rules_match_group_and_name(grp, pname, PT_HR_PROP, pt_is_compat13_7_active());
}

#define PT_HIDDEN_STATIC_SEL_SLOTS 512U
static SEL s_hidden_static_sel_set[PT_HIDDEN_STATIC_SEL_SLOTS];

static inline size_t pt_static_sel_hash(SEL s) {
    uint64_t h = ((uint64_t)(((uintptr_t)s) >> 2) * 11400714819323198485ULL);
    return (size_t)((h >> 55) & (PT_HIDDEN_STATIC_SEL_SLOTS - 1U));
}

static void pt_init_hidden_static_sel_set(void) {
    for (size_t i = 0; i < sizeof(kHiddenMemberRules) / sizeof(kHiddenMemberRules[0]); i++) {
        if ((kHiddenMemberRules[i].flags & (PT_HR_INST_SEL | PT_HR_CLS_SEL)) == 0U) {
            continue;
        }
        SEL s = sel_registerName(kHiddenMemberRules[i].name);
        if (s == NULL) {
            continue;
        }
        size_t slot = pt_static_sel_hash(s);
        while (s_hidden_static_sel_set[slot] != NULL && s_hidden_static_sel_set[slot] != s) {
            slot = (slot + 1U) & (PT_HIDDEN_STATIC_SEL_SLOTS - 1U);
        }
        s_hidden_static_sel_set[slot] = s;
    }
}

static inline BOOL pt_is_in_hidden_static_sel_set(SEL aSelector) {
    if (aSelector == NULL) {
        return NO;
    }
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ pt_init_hidden_static_sel_set(); });
    size_t slot = pt_static_sel_hash(aSelector);
    for (size_t probe = 0; probe < PT_HIDDEN_STATIC_SEL_SLOTS; probe++) {
        SEL cur = s_hidden_static_sel_set[slot];
        if (cur == NULL) {
            return NO;
        }
        if (cur == aSelector) {
            return YES;
        }
        slot = (slot + 1U) & (PT_HIDDEN_STATIC_SEL_SLOTS - 1U);
    }
    return NO;
}

static inline BOOL pt_sel_maybe_hidden_static(SEL sel) {
    if (pt_is_in_hidden_static_sel_set(sel)) {
        return YES;
    }
    const char *sname = sel_getName(sel);
    return (sname != NULL && PT_HAS_PREFIX_LIT(sname, "pm_menu_"));
}

static BOOL pt_is_hidden_static_method_filtered(Class cls, SEL sel, BOOL isClassMethod, BOOL wantCompat13) {
    if (cls == Nil || sel == NULL || !pt_is_bypass_enabled() ||
        (wantCompat13 && !pt_is_compat13_7_active()) ||
        !pt_sel_maybe_hidden_static(sel)) {
        return NO;
    }
    const char *sname = sel_getName(sel);
    if (sname == NULL || sname[0] == '\0') {
        return NO;
    }
    if (!wantCompat13 && !isClassMethod && PT_HAS_PREFIX_LIT(sname, "pm_menu_")) {
        return pt_class_matches_group(cls, PT_HG_APP_OR_VC);
    }
    uint16_t sel_flag = isClassMethod ? PT_HR_CLS_SEL : PT_HR_INST_SEL;
    BOOL hasOverride = (pt_get_reported_ios_version_override(NULL) != NULL);
    char c0 = sname[0];
    for (size_t i = 0; i < sizeof(kHiddenMemberRules) / sizeof(kHiddenMemberRules[0]); i++) {
        const pt_hidden_member_rule_t *r = &kHiddenMemberRules[i];
        BOOL is_c13 = (r->flags & PT_HR_COMPAT13) != 0U;
        if (is_c13 == wantCompat13 &&
            (hasOverride || (r->flags & PT_HR_COMPAT_OVERRIDE) == 0U) &&
            (r->flags & sel_flag) != 0U &&
            r->name[0] == c0 &&
            strcmp(r->name, sname) == 0 &&
            pt_class_matches_group(cls, (pt_hidden_cls_group_t)r->group)) {
            return YES;
        }
    }
    return NO;
}

static BOOL pt_is_hidden_macos_only_method(Class cls, SEL sel, BOOL isClassMethod) {
    return pt_is_hidden_static_method_filtered(cls, sel, isClassMethod, NO);
}

static BOOL pt_is_hidden_post13_7_method(Class cls, SEL sel, BOOL isClassMethod) {
    return pt_is_hidden_static_method_filtered(cls, sel, isClassMethod, YES);
}

static BOOL pt_is_hidden_objc_property(Class cls, const char *pname) {
    if (cls == Nil || pname == NULL || pname[0] == '\0' || !pt_is_bypass_enabled()) {
        return NO;
    }
    BOOL compat13 = pt_is_compat13_7_active();
    BOOL hasOverride = (pt_get_reported_ios_version_override(NULL) != NULL);
    char c0 = pname[0];
    for (size_t i = 0; i < sizeof(kHiddenMemberRules) / sizeof(kHiddenMemberRules[0]); i++) {
        const pt_hidden_member_rule_t *r = &kHiddenMemberRules[i];
        if ((r->flags & PT_HR_PROP) != 0U &&
            (compat13 || (r->flags & PT_HR_COMPAT13) == 0U) &&
            (hasOverride || (r->flags & PT_HR_COMPAT_OVERRIDE) == 0U) &&
            r->name[0] == c0 &&
            strcmp(r->name, pname) == 0 &&
            pt_class_matches_group(cls, (pt_hidden_cls_group_t)r->group)) {
            return YES;
        }
    }
    return NO;
}

static Protocol * __unsafe_unretained *pt_filter_protocol_list_in_place(Protocol * __unsafe_unretained *protos,
                                                                         unsigned int count,
                                                                         unsigned int *outCount) {
    if (protos != NULL && count > 0) {
        unsigned int writeIdx = 0;
        for (unsigned int i = 0; i < count; i++) {
            Protocol * __unsafe_unretained p = protos[i];
            if (p != nil && pt_should_hide_objc_protocol(p, NULL)) {
                continue;
            }
            protos[writeIdx++] = p;
        }
        PT_FINISH_COMPACTED_LIST(protos, writeIdx, outCount, nil);
    }
    if (outCount != NULL) {
        *outCount = count;
    }
    return protos;
}

static Protocol * __unsafe_unretained *pt_objc_copyProtocolList(unsigned int *outCount) {
    unsigned int count = 0;
    Protocol * __unsafe_unretained *protos = objc_copyProtocolList(&count);
    if (protos != NULL && pt_is_bypass_enabled() &&
        !pt_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return pt_filter_protocol_list_in_place(protos, count, outCount);
    }
    if (outCount != NULL) {
        *outCount = count;
    }
    return protos;
}

static Protocol * __unsafe_unretained *pt_class_copyProtocolList(Class cls, unsigned int *outCount) {
    if (!pt_is_valid_user_pointer((__bridge const void *)cls)) {
        if (outCount != NULL) {
            *outCount = 0;
        }
        return NULL;
    }
    unsigned int count = 0;
    Protocol * __unsafe_unretained *protos = class_copyProtocolList(cls, &count);
    if (protos != NULL && count > 0 && pt_is_bypass_enabled() &&
        !pt_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return pt_filter_protocol_list_in_place(protos, count, outCount);
    }
    if (outCount != NULL) {
        *outCount = count;
    }
    return protos;
}

static BOOL pt_class_conformsToProtocol(Class cls, __unsafe_unretained Protocol *protocol) {
    if (cls == Nil || protocol == nil) {
        return NO;
    }
    if (pt_is_bypass_enabled() &&
        !pt_is_effective_system_or_playtools_caller(__builtin_return_address(0)) &&
        pt_should_hide_objc_protocol(protocol, NULL)) {
        return NO;
    }
    return class_conformsToProtocol(cls, protocol);
}

static BOOL pt_protocol_conformsToProtocol(__unsafe_unretained Protocol *proto, __unsafe_unretained Protocol *other) {
    if (proto == nil || other == nil) {
        return NO;
    }
    if (pt_is_bypass_enabled() &&
        !pt_is_effective_system_or_playtools_caller(__builtin_return_address(0)) &&
        (pt_should_hide_objc_protocol(proto, NULL) || pt_should_hide_objc_protocol(other, NULL))) {
        return NO;
    }
    return protocol_conformsToProtocol(proto, other);
}

static objc_property_t *pt_filter_protocol_properties(__unsafe_unretained Protocol *proto,
                                                      objc_property_t *props,
                                                      unsigned int count,
                                                      unsigned int *outCount) {
    if (props != NULL && count > 0) {
        const char *protoName = protocol_getName(proto);
        unsigned int writeIdx = 0;
        for (unsigned int i = 0; i < count; i++) {
            objc_property_t p = props[i];
            const char *pname = (p != NULL) ? property_getName(p) : NULL;
            if (pname != NULL && pt_is_hidden_protocol_property_name(protoName, pname)) {
                continue;
            }
            props[writeIdx++] = p;
        }
        PT_FINISH_COMPACTED_LIST(props, writeIdx, outCount, NULL);
    }
    if (outCount != NULL) {
        *outCount = count;
    }
    return props;
}

extern objc_property_t *pt_orig_protocol_copyPropertyList2(__unsafe_unretained Protocol *proto,
                                                           unsigned int *outCount,
                                                           BOOL isRequiredProperty,
                                                           BOOL isInstanceProperty)
    __asm__("_protocol_copyPropertyList2") __attribute__((weak_import));

static objc_property_t *pt_protocol_copy_property_list_common(__unsafe_unretained Protocol *proto,
                                                              unsigned int *outCount,
                                                              BOOL isList2,
                                                              BOOL isRequiredProperty,
                                                              BOOL isInstanceProperty,
                                                              const void *caller) {
    if (proto == nil || (isList2 && pt_orig_protocol_copyPropertyList2 == NULL)) {
        if (outCount != NULL) {
            *outCount = 0;
        }
        return NULL;
    }
    BOOL appCaller = (pt_is_bypass_enabled() && !pt_is_effective_system_or_playtools_caller(caller));
    if (appCaller && pt_should_hide_objc_protocol(proto, NULL)) {
        if (outCount != NULL) {
            *outCount = 0;
        }
        return NULL;
    }
    unsigned int count = 0;
    objc_property_t *props = isList2
        ? pt_orig_protocol_copyPropertyList2(proto, &count, isRequiredProperty, isInstanceProperty)
        : protocol_copyPropertyList(proto, &count);
    if (appCaller) {
        return pt_filter_protocol_properties(proto, props, count, outCount);
    }
    if (outCount != NULL) {
        *outCount = count;
    }
    return props;
}

static objc_property_t *pt_protocol_copyPropertyList(__unsafe_unretained Protocol *proto, unsigned int *outCount) {
    return pt_protocol_copy_property_list_common(proto, outCount, NO, NO, NO, __builtin_return_address(0));
}

static objc_property_t *pt_protocol_copyPropertyList2(__unsafe_unretained Protocol *proto,
                                                      unsigned int *outCount,
                                                      BOOL isRequiredProperty,
                                                      BOOL isInstanceProperty) {
    return pt_protocol_copy_property_list_common(
        proto, outCount, YES, isRequiredProperty, isInstanceProperty, __builtin_return_address(0));
}

static objc_property_t pt_protocol_getProperty(__unsafe_unretained Protocol *proto,
                                               const char *name,
                                               BOOL isRequiredProperty,
                                               BOOL isInstanceProperty) {
    if (proto == nil || name == NULL) {
        return NULL;
    }
    const void *caller = __builtin_return_address(0);
    if (pt_is_bypass_enabled() && !pt_is_effective_system_or_playtools_caller(caller)) {
        const char *protoName = protocol_getName(proto);
        if (pt_should_hide_objc_protocol(proto, protoName) ||
            pt_is_hidden_protocol_property_name(protoName, name)) {
            return NULL;
        }
    }
    return protocol_getProperty(proto, name, isRequiredProperty, isInstanceProperty);
}

static struct objc_method_description pt_protocol_getMethodDescription(__unsafe_unretained Protocol *proto,
                                                                       SEL aSel,
                                                                       BOOL isRequiredMethod,
                                                                       BOOL isInstanceMethod) {
    struct objc_method_description empty = { NULL, NULL };
    if (proto == nil || aSel == NULL) {
        return empty;
    }
    const void *caller = __builtin_return_address(0);
    if (pt_is_bypass_enabled() && !pt_is_effective_system_or_playtools_caller(caller)) {
        const char *protoName = protocol_getName(proto);
        if (pt_should_hide_objc_protocol(proto, protoName)) {
            return empty;
        }
        if (isInstanceMethod && protoName != NULL && strcmp(protoName, "MTLDevice") == 0) {
            const char *sname = sel_getName(aSel);
            if (sname != NULL && pt_is_hidden_mtl_device_selector_name(sname, pt_is_compat13_7_active())) {
                return empty;
            }
        }
    }
    return protocol_getMethodDescription(proto, aSel, isRequiredMethod, isInstanceMethod);
}

static Protocol * __unsafe_unretained *pt_protocol_copyProtocolList(__unsafe_unretained Protocol *proto, unsigned int *outCount) {
    if (proto == nil) {
        if (outCount != NULL) {
            *outCount = 0;
        }
        return NULL;
    }
    const void *caller = __builtin_return_address(0);
    BOOL appCaller = (pt_is_bypass_enabled() && !pt_is_effective_system_or_playtools_caller(caller));
    if (appCaller && pt_should_hide_objc_protocol(proto, NULL)) {
        if (outCount != NULL) {
            *outCount = 0;
        }
        return NULL;
    }
    unsigned int count = 0;
    Protocol * __unsafe_unretained *protos = protocol_copyProtocolList(proto, &count);
    if (appCaller) {
        return pt_filter_protocol_list_in_place(protos, count, outCount);
    }
    if (outCount != NULL) {
        *outCount = count;
    }
    return protos;
}

static struct objc_method_description *pt_protocol_copyMethodDescriptionList(__unsafe_unretained Protocol *proto,
                                                                             BOOL isRequiredMethod,
                                                                             BOOL isInstanceMethod,
                                                                             unsigned int *outCount) {
    if (proto == nil) {
        if (outCount != NULL) {
            *outCount = 0;
        }
        return NULL;
    }
    const void *caller = __builtin_return_address(0);
    BOOL appCaller = (pt_is_bypass_enabled() && !pt_is_effective_system_or_playtools_caller(caller));
    const char *protoName = appCaller ? protocol_getName(proto) : NULL;
    if (appCaller && pt_should_hide_objc_protocol(proto, protoName)) {
        if (outCount != NULL) {
            *outCount = 0;
        }
        return NULL;
    }
    unsigned int count = 0;
    struct objc_method_description *descs =
        protocol_copyMethodDescriptionList(proto, isRequiredMethod, isInstanceMethod, &count);
    if (appCaller && descs != NULL && count > 0 && isInstanceMethod &&
        protoName != NULL && strcmp(protoName, "MTLDevice") == 0) {
        BOOL compat13 = pt_is_compat13_7_active();
        unsigned int writeIdx = 0;
        for (unsigned int i = 0; i < count; i++) {
            const char *sname = (descs[i].name != NULL) ? sel_getName(descs[i].name) : NULL;
            if (sname != NULL && pt_is_hidden_mtl_device_selector_name(sname, compat13)) {
                continue;
            }
            descs[writeIdx++] = descs[i];
        }
        if (writeIdx == 0) {
            free(descs);
            if (outCount != NULL) {
                *outCount = 0;
            }
            return NULL;
        }
        if (outCount != NULL) {
            *outCount = writeIdx;
        }
        return descs;
    }
    if (outCount != NULL) {
        *outCount = count;
    }
    return descs;
}

// When libobjc calls _dyld_for_each_objc_class/_protocol internally (e.g. look_up_class ->
// getPreoptimizedClass), it holds libobjc's non-recursive runtimeLock. Bypass filtering for
// direct libobjc callers (outer libobjc entry points already filter hidden symbols) and mark
// synchronous enumeration block params __unsafe_unretained so ARC never retains stack blocks.
static BOOL pt_is_direct_libobjc_caller(const void *ret_addr) {
    if (ret_addr == NULL) {
        return NO;
    }
    const void *addr = ret_addr;
#if __has_feature(ptrauth_calls)
    addr = ptrauth_strip((void *)addr, ptrauth_key_return_address);
#endif
    const char *callerImg = dyld_image_path_containing_address(addr);
    return (callerImg != NULL && strstr(callerImg, "/libobjc.") != NULL);
}

extern void pt_orig_sym_dyld_for_each_objc_class(
    const char *className,
    void (^__unsafe_unretained callback)(void *classPtr, bool isLoaded, bool *stop)) __asm__("__dyld_for_each_objc_class") __attribute__((weak_import));

__attribute__((noinline))
static void pt_dyld_for_each_objc_class_filtered(
    const char *className,
    void (^__unsafe_unretained callback)(void *classPtr, bool isLoaded, bool *stop)) {
    if (className != NULL && pt_is_hidden_objc_class(className) &&
        !(className[0] == 'N' && className[1] == 'S')) {
        return;
    }
    void (^__unsafe_unretained rawCallback)(void *classPtr, bool isLoaded, bool *stop) = callback;
    pt_orig_sym_dyld_for_each_objc_class(className, ^(void *classPtr, bool isLoaded, bool *stop) {
        const char *img = (classPtr != NULL) ? dyld_image_path_containing_address(classPtr) : NULL;
        if (img != NULL && pt_should_hide_dyld_image(img)) {
            return;
        }
        if (isLoaded && classPtr != NULL) {
            Class cls = (__bridge Class)classPtr;
            const char *cname = (className != NULL) ? className : class_getName(cls);
            if (pt_should_hide_resolved_objc_class_with_image(cname, cls, img)) {
                return;
            }
        } else if (className != NULL && pt_is_hidden_objc_class(className)) {
            pt_ensure_bundle_path_map();
            if (img == NULL || s_real_app_bundle_len == 0 ||
                pt_match_prefix_modulo_private(img, s_real_app_bundle_dir, s_real_app_bundle_len) == NULL) {
                return;
            }
        }
        rawCallback(classPtr, isLoaded, stop);
    });
}

static void pt_dyld_for_each_objc_class(
    const char *className,
    void (^__unsafe_unretained callback)(void *classPtr, bool isLoaded, bool *stop)) {
    if (&pt_orig_sym_dyld_for_each_objc_class == NULL || callback == NULL) {
        return;
    }
    const void *caller = __builtin_return_address(0);
    if (!pt_is_bypass_enabled() ||
        pt_is_direct_libobjc_caller(caller) ||
        pt_is_effective_system_or_playtools_caller(caller)) {
        pt_orig_sym_dyld_for_each_objc_class(className, callback);
        return;
    }
    pt_dyld_for_each_objc_class_filtered(className, callback);
}

extern void pt_orig_sym_dyld_for_each_objc_protocol(
    const char *protocolName,
    void (^__unsafe_unretained callback)(void *protocolPtr, bool isLoaded, bool *stop)) __asm__("__dyld_for_each_objc_protocol") __attribute__((weak_import));

__attribute__((noinline))
static void pt_dyld_for_each_objc_protocol_filtered(
    const char *protocolName,
    void (^__unsafe_unretained callback)(void *protocolPtr, bool isLoaded, bool *stop)) {
    if (protocolName != NULL && pt_is_hidden_objc_protocol_name_extended(protocolName)) {
        return;
    }
    void (^__unsafe_unretained rawCallback)(void *protocolPtr, bool isLoaded, bool *stop) = callback;
    pt_orig_sym_dyld_for_each_objc_protocol(protocolName, ^(void *protocolPtr, bool isLoaded, bool *stop) {
        const char *img = (protocolPtr != NULL) ? dyld_image_path_containing_address(protocolPtr) : NULL;
        if (img != NULL && pt_should_hide_dyld_image(img)) {
            return;
        }
        if (isLoaded && protocolPtr != NULL &&
            pt_should_hide_objc_protocol((__bridge Protocol *)protocolPtr, protocolName)) {
            return;
        }
        rawCallback(protocolPtr, isLoaded, stop);
    });
}

static void pt_dyld_for_each_objc_protocol(
    const char *protocolName,
    void (^__unsafe_unretained callback)(void *protocolPtr, bool isLoaded, bool *stop)) {
    if (&pt_orig_sym_dyld_for_each_objc_protocol == NULL || callback == NULL) {
        return;
    }
    const void *caller = __builtin_return_address(0);
    if (!pt_is_bypass_enabled() ||
        pt_is_direct_libobjc_caller(caller) ||
        pt_is_effective_system_or_playtools_caller(caller)) {
        pt_orig_sym_dyld_for_each_objc_protocol(protocolName, callback);
        return;
    }
    pt_dyld_for_each_objc_protocol_filtered(protocolName, callback);
}

extern void pt_orig_sym_dyld_visit_objc_classes(
    void (^__unsafe_unretained callback)(const void *classPtr)) __asm__("__dyld_visit_objc_classes") __attribute__((weak_import));

__attribute__((noinline))
static void pt_dyld_visit_objc_classes_filtered(
    void (^__unsafe_unretained callback)(const void *classPtr)) {
    void (^__unsafe_unretained rawCallback)(const void *classPtr) = callback;
    pt_orig_sym_dyld_visit_objc_classes(^(const void *classPtr) {
        if (classPtr == NULL) {
            return;
        }
        const char *img = dyld_image_path_containing_address(classPtr);
        if (img != NULL && pt_should_hide_dyld_image(img)) {
            return;
        }
        Class cls = (__bridge Class)(void *)classPtr;
        const char *cname = class_getName(cls);
        if (pt_should_hide_resolved_objc_class_with_image(cname, cls, img)) {
            return;
        }
        rawCallback(classPtr);
    });
}

static void pt_dyld_visit_objc_classes(
    void (^__unsafe_unretained callback)(const void *classPtr)) {
    if (&pt_orig_sym_dyld_visit_objc_classes == NULL || callback == NULL) {
        return;
    }
    const void *caller = __builtin_return_address(0);
    if (!pt_is_bypass_enabled() ||
        pt_is_direct_libobjc_caller(caller) ||
        pt_is_effective_system_or_playtools_caller(caller)) {
        pt_orig_sym_dyld_visit_objc_classes(callback);
        return;
    }
    pt_dyld_visit_objc_classes_filtered(callback);
}

extern const char *pt_orig_sym_dyld_get_objc_selector(
    const char *selName) __asm__("__dyld_get_objc_selector") __attribute__((weak_import));

static const char *pt_dyld_get_objc_selector(const char *selName) {
    if (&pt_orig_sym_dyld_get_objc_selector == NULL || selName == NULL) {
        return NULL;
    }
    const void *caller = __builtin_return_address(0);
    if (pt_is_bypass_enabled() &&
        !pt_is_direct_libobjc_caller(caller) &&
        !pt_is_effective_system_or_playtools_caller(caller) &&
        pt_is_hidden_objc_selector_name(selName)) {
        return NULL;
    }
    return pt_orig_sym_dyld_get_objc_selector(selName);
}

extern void pt_orig_objc_enumerateClasses(
    const void *image,
    const char *namePrefix,
    Protocol *__unsafe_unretained conformingTo,
    Class __unsafe_unretained subclassing,
    void (^__unsafe_unretained block)(Class __unsafe_unretained aClass, BOOL *stop))
    __asm__("_objc_enumerateClasses") __attribute__((weak_import));

static const char *pt_cloak_class_name_for_app(Class cls, const char *orig);

__attribute__((noinline))
static void pt_objc_enumerateClasses_filtered(
    const void *resolvedImage,
    const char *namePrefix,
    Protocol *__unsafe_unretained conformingTo,
    Class __unsafe_unretained subclassing,
    void (^__unsafe_unretained block)(Class __unsafe_unretained aClass, BOOL *stop)) {
    if (pt_is_compat13_7_active()) {
        return;
    }
    if (resolvedImage != NULL && resolvedImage != (const void *)-1) {
        const struct mach_header *mh = (const struct mach_header *)resolvedImage;
        const char *imgName = pt_dyld_lookup_image_name_for_mh(mh);
        if (pt_is_hidden_dyld_image_header(mh) ||
            (imgName != NULL && pt_should_hide_dyld_image(imgName))) {
            return;
        }
    }
    if (conformingTo != nil && pt_should_hide_objc_protocol(conformingTo, NULL)) {
        return;
    }
    if (subclassing != Nil && pt_should_hide_resolved_objc_class(class_getName(subclassing), subclassing)) {
        return;
    }
    const char *queryPrefix = namePrefix;
    BOOL isAgxPrefixQuery = (namePrefix != NULL &&
                             (PT_HAS_PREFIX_LIT(namePrefix, "AGXG") ||
                              PT_HAS_PREFIX_LIT(namePrefix, "AGXMetalG")));
    if (isAgxPrefixQuery) {
        queryPrefix = "AGX";
    }
    size_t namePrefixLen = (isAgxPrefixQuery && namePrefix != NULL) ? strlen(namePrefix) : 0U;
    void (^__unsafe_unretained rawBlock)(Class __unsafe_unretained aClass, BOOL *stop) = block;
    pt_orig_objc_enumerateClasses(resolvedImage, queryPrefix, conformingTo, subclassing, ^(Class __unsafe_unretained aClass, BOOL *stop) {
        const char *rawName = (aClass != Nil) ? class_getName(aClass) : NULL;
        if (aClass != Nil && pt_should_hide_resolved_objc_class(rawName, aClass)) {
            return;
        }
        if (isAgxPrefixQuery) {
            const char *cloaked = (rawName != NULL) ? pt_cloak_class_name_for_app(aClass, rawName) : NULL;
            if (cloaked == NULL || strncmp(cloaked, namePrefix, namePrefixLen) != 0) {
                return;
            }
        }
        rawBlock(aClass, stop);
    });
}

static void pt_objc_enumerateClasses(
    const void *image,
    const char *namePrefix,
    Protocol *__unsafe_unretained conformingTo,
    Class __unsafe_unretained subclassing,
    void (^__unsafe_unretained block)(Class __unsafe_unretained aClass, BOOL *stop)) {
    if (&pt_orig_objc_enumerateClasses == NULL || block == NULL) {
        return;
    }
    const void *resolvedImage = image;
    if (image != NULL && image != (const void *)-1) {
        resolvedImage = (const void *)pt_uncloak_shadow_mach_header((const struct mach_header *)image);
    }
    const void *caller = __builtin_return_address(0);
    if (!pt_is_bypass_enabled() || pt_is_effective_system_or_playtools_caller(caller)) {
        pt_orig_objc_enumerateClasses(resolvedImage, namePrefix, conformingTo, subclassing, block);
        return;
    }
    pt_objc_enumerateClasses_filtered(resolvedImage, namePrefix, conformingTo, subclassing, block);
}

static void pt_append_unique_cand_path(const char **cands, size_t *cand_count, size_t max_cands, const char *path) {
    if (path == NULL || path[0] == '\0' || *cand_count >= max_cands) {
        return;
    }
    for (size_t i = 0; i < *cand_count; i++) {
        if (strcmp(cands[i], path) == 0) {
            return;
        }
    }
    cands[(*cand_count)++] = path;
}

static unsigned int pt_filter_class_names_in_place(const char **names, unsigned int count) {
    unsigned int writeIdx = 0;
    for (unsigned int i = 0; i < count; i++) {
        if (names[i] != NULL) {
            if (pt_parse_agx_gpu_class_name(names[i], NULL, NULL)) {
                const void *cls = pt_orig_objc_lookUpClass(names[i]);
                names[writeIdx++] = pt_virtualize_agx_class_name(names[i], (cls != NULL) ? (__bridge Class)cls : Nil);
                continue;
            }
            if (pt_is_hidden_objc_class(names[i])) {
                if (names[i][0] == 'N' && names[i][1] == 'S') {
                    const void *cls = pt_orig_objc_lookUpClass(names[i]);
                    if (cls != NULL && !pt_should_hide_resolved_objc_class(names[i], (__bridge Class)cls)) {
                        names[writeIdx++] = names[i];
                        continue;
                    }
                }
                continue;
            }
            const void *cls = pt_orig_objc_lookUpClass(names[i]);
            if (cls != NULL && pt_should_hide_resolved_objc_class(names[i], (__bridge Class)cls)) {
                continue;
            }
        }
        names[writeIdx++] = names[i];
    }
    names[writeIdx] = NULL;
    return writeIdx;
}

static size_t pt_collect_candidate_image_paths_for_ios_path(const char *image,
                                                            const char **out_paths,
                                                            char storage[][PATH_MAX],
                                                            size_t max_cands) {
    size_t cand_count = 0;
    pt_append_unique_cand_path(out_paths, &cand_count, max_cands, image);

    const char *canon = image;
    if (strncmp(image, "/System/iOSSupport/", 19) == 0) {
        canon = image + 18;
        pt_append_unique_cand_path(out_paths, &cand_count, max_cands, canon);
    }

    // Match loaded dyld images whose sanitized canonical path equals `canon`
    // (covers Foundation.framework/Versions/C, Versions/B, nested subframeworks, and /System/iOSSupport/*).
    if (canon[0] == '/' && cand_count < max_cands) {
        uint32_t img_cnt = _dyld_image_count();
        for (uint32_t i = 0; i < img_cnt && cand_count < max_cands; i++) {
            const char *real_img = _dyld_get_image_name(i);
            if (real_img == NULL || real_img[0] != '/') {
                continue;
            }
            const char *san = pt_sanitize_image_path_for_app(real_img);
            if (san != NULL && strcmp(san, canon) == 0) {
                size_t len = strlen(real_img);
                if (len < PATH_MAX) {
                    memcpy(storage[cand_count], real_img, len + 1U);
                    pt_append_unique_cand_path(out_paths, &cand_count, max_cands, storage[cand_count]);
                }
            }
        }
    }

    if (strncmp(canon, "/System/", 8) == 0 && cand_count + 2 <= max_cands) {
        const char *fw = strstr(canon, ".framework/");
        if (fw != NULL && strstr(fw, ".framework/Versions/") == NULL) {
            size_t prefix_len = (size_t)(fw + 10 - canon);
            size_t slot = cand_count;
            int vn = snprintf(storage[slot], PATH_MAX, "%.*s/Versions/A%s", (int)prefix_len, canon, fw + 10);
            if (vn > 0 && (size_t)vn < PATH_MAX) {
                pt_append_unique_cand_path(out_paths, &cand_count, max_cands, storage[slot]);
                if (cand_count < max_cands) {
                    size_t islot = cand_count;
                    char ver_cand[PATH_MAX];
                    strlcpy(ver_cand, storage[slot], sizeof(ver_cand));
                    int ivn = snprintf(storage[islot], PATH_MAX, "/System/iOSSupport%s", ver_cand);
                    if (ivn > 0 && (size_t)ivn < PATH_MAX) {
                        pt_append_unique_cand_path(out_paths, &cand_count, max_cands, storage[islot]);
                    }
                }
            }
        }
        if (cand_count < max_cands) {
            size_t pslot = cand_count;
            int isn = snprintf(storage[pslot], PATH_MAX, "/System/iOSSupport%s", canon);
            if (isn > 0 && (size_t)isn < PATH_MAX) {
                pt_append_unique_cand_path(out_paths, &cand_count, max_cands, storage[pslot]);
            }
        }
    }
    return cand_count;
}

static BOOL pt_is_disallowed_versioned_framework_probe(const char *path) {
    return (path != NULL &&
            (strstr(path, ".framework/Versions/") != NULL ||
             strstr(path, ".bundle/Versions/") != NULL ||
             strstr(path, ".bundle/Contents/MacOS/") != NULL));
}

static void **pt_merge_dedup_ptr_arrays(void **const arrays[8],
                                          const unsigned int counts[8],
                                          size_t cand_count,
                                          BOOL compare_cstr,
                                          unsigned int *out_count) {
    size_t total_raw = 0;
    size_t non_null = 0;
    size_t first_idx = 0;
    for (size_t c = 0; c < cand_count; c++) {
        if (arrays[c] != NULL) {
            if (non_null == 0) {
                first_idx = c;
            }
            non_null++;
            total_raw += counts[c];
        }
    }
    if (non_null == 0) {
        *out_count = 0;
        return NULL;
    }
    if (non_null == 1) {
        *out_count = counts[first_idx];
        return arrays[first_idx];
    }
    void **merged = (void **)malloc((total_raw + 1U) * sizeof(void *));
    if (merged == NULL) {
        for (size_t c = 0; c < cand_count; c++) {
            free((void *)arrays[c]);
        }
        *out_count = 0;
        return NULL;
    }
    size_t ht_cap = 64U;
    while (ht_cap < total_raw * 2U && ht_cap < (1U << 22)) {
        ht_cap <<= 1U;
    }
    const void **ht = (const void **)calloc(ht_cap, sizeof(const void *));
    size_t ht_mask = ht_cap - 1U;
    unsigned int count = 0;
    for (size_t c = 0; c < cand_count; c++) {
        if (arrays[c] == NULL) {
            continue;
        }
        for (unsigned int k = 0; k < counts[c]; k++) {
            void *elem = arrays[c][k];
            if (elem == NULL) {
                continue;
            }
            BOOL dup = NO;
            if (ht != NULL) {
                size_t slot = (compare_cstr
                    ? (size_t)pt_fnv1a_cstr((const char *)elem)
                    : (size_t)(((uintptr_t)elem >> 3) * 11400714819323198485ULL >> 42)) & ht_mask;
                for (size_t probe = 0; probe < ht_cap; probe++) {
                    const void *entry = ht[slot];
                    if (entry == NULL) {
                        ht[slot] = elem;
                        break;
                    }
                    if (entry == elem || (compare_cstr && strcmp((const char *)entry, (const char *)elem) == 0)) {
                        dup = YES;
                        break;
                    }
                    slot = (slot + 1U) & ht_mask;
                }
            } else {
                for (unsigned int m = 0; m < count; m++) {
                    if (merged[m] == elem || (compare_cstr && strcmp((const char *)merged[m], (const char *)elem) == 0)) {
                        dup = YES;
                        break;
                    }
                }
            }
            if (!dup) {
                merged[count++] = elem;
            }
        }
        free((void *)arrays[c]);
    }
    free((void *)ht);
    merged[count] = NULL;
    *out_count = count;
    return merged;
}

static BOOL pt_should_hide_image_probe_path(const char *orig_image, const char *image, const void *caller) {
    BOOL hidden_path = pt_is_reverse_mapped_iossupport(orig_image, image)
        ? pt_is_hidden_path(orig_image, caller)
        : pt_is_hidden_path(image, caller);
    return (pt_is_disallowed_versioned_framework_probe(orig_image) ||
            pt_is_hidden_dyld_image_name(image) ||
            pt_is_post13_7_hidden_framework_path(orig_image) ||
            pt_is_post13_7_hidden_framework_path(image) ||
            hidden_path);
}

static Class *pt_filter_class_list_in_place(Class *classes, unsigned int count, unsigned int *outCount) {
    unsigned int writeIdx = 0;
    for (unsigned int i = 0; i < count; i++) {
        Class cls = classes[i];
        if (cls != Nil && pt_should_hide_resolved_objc_class(class_getName(cls), cls)) {
            continue;
        }
        classes[writeIdx++] = cls;
    }
    PT_FINISH_COMPACTED_LIST(classes, writeIdx, outCount, Nil);
}

static const char **pt_objc_copy_merged_class_names_for_path(const char *image, unsigned int *outCount) {
    const char *cand_paths[8] = { NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL };
    char storage[8][PATH_MAX];
    size_t cand_count = pt_collect_candidate_image_paths_for_ios_path(image, cand_paths, storage, 8);

    const char **arrays[8] = { NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL };
    unsigned int counts[8] = { 0 };
    for (size_t c = 0; c < cand_count; c++) {
        if (cand_paths[c] != NULL) {
            arrays[c] = objc_copyClassNamesForImage(cand_paths[c], &counts[c]);
        }
    }
    unsigned int count = 0;
    const char **names = (const char **)pt_merge_dedup_ptr_arrays(
        (void **const *)arrays, counts, cand_count, YES, &count);
    if (names != NULL) {
        unsigned int writeIdx = pt_filter_class_names_in_place(names, count);
        PT_FINISH_COMPACTED_LIST(names, writeIdx, outCount, NULL);
    }
    if (outCount != NULL) {
        *outCount = 0;
    }
    return NULL;
}

static const char **pt_objc_copyClassNamesForImage(const char *image, unsigned int *outCount) {
    if (image == NULL) {
        if (outCount != NULL) *outCount = 0;
        return NULL;
    }
    const char *orig_image = image;
    char resolved_buf[PATH_MAX];
    image = pt_resolve_virtual_bundle_path(image, resolved_buf, sizeof(resolved_buf));
    if (image == NULL) {
        if (outCount != NULL) *outCount = 0;
        return NULL;
    }
    const void *caller = __builtin_return_address(0);
    if (pt_is_bypass_enabled() && !pt_is_effective_system_or_playtools_caller(caller)) {
        if (pt_should_hide_image_probe_path(orig_image, image, caller)) {
            if (outCount != NULL) *outCount = 0;
            return NULL;
        }
        return pt_objc_copy_merged_class_names_for_path(image, outCount);
    }
    return objc_copyClassNamesForImage(image, outCount);
}

extern Class *pt_orig_objc_copyClassesForImage(const char *image, unsigned int *outCount)
    __asm__("_objc_copyClassesForImage") __attribute__((weak_import));

static Class *pt_objc_copyClassesForImage(const char *image, unsigned int *outCount) {
    if (pt_orig_objc_copyClassesForImage == NULL || image == NULL) {
        if (outCount != NULL) *outCount = 0;
        return NULL;
    }
    const char *orig_image = image;
    char resolved_buf[PATH_MAX];
    image = pt_resolve_virtual_bundle_path(image, resolved_buf, sizeof(resolved_buf));
    if (image == NULL) {
        if (outCount != NULL) *outCount = 0;
        return NULL;
    }
    const void *caller = __builtin_return_address(0);
    if (pt_is_bypass_enabled() && !pt_is_effective_system_or_playtools_caller(caller)) {
        if (pt_should_hide_image_probe_path(orig_image, image, caller)) {
            if (outCount != NULL) *outCount = 0;
            return NULL;
        }
        const char *cand_paths[8] = { NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL };
        char storage[8][PATH_MAX];
        size_t cand_count = pt_collect_candidate_image_paths_for_ios_path(image, cand_paths, storage, 8);
        void **arrays[8] = { NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL };
        unsigned int counts[8] = { 0 };
        for (size_t c = 0; c < cand_count; c++) {
            if (cand_paths[c] != NULL) {
                Class *raw = pt_orig_objc_copyClassesForImage(cand_paths[c], &counts[c]);
                memcpy(&arrays[c], &raw, sizeof(raw));
            }
        }
        unsigned int count = 0;
        void **merged = pt_merge_dedup_ptr_arrays(arrays, counts, cand_count, NO, &count);
        Class *classes = NULL;
        memcpy(&classes, &merged, sizeof(classes));
        if (classes != NULL) {
            return pt_filter_class_list_in_place(classes, count, outCount);
        }
        if (outCount != NULL) *outCount = 0;
        return NULL;
    }
    return pt_orig_objc_copyClassesForImage(image, outCount);
}

extern Class *pt_orig_objc_copyRealizedClassList(unsigned int *outCount)
    __asm__("_objc_copyRealizedClassList") __attribute__((weak_import));

static Class *pt_objc_copyRealizedClassList(unsigned int *outCount) {
    if (pt_orig_objc_copyRealizedClassList == NULL) {
        if (outCount != NULL) *outCount = 0;
        return NULL;
    }
    unsigned int count = 0;
    Class *classes = pt_orig_objc_copyRealizedClassList(&count);
    if (classes != NULL && pt_is_bypass_enabled() &&
        !pt_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return pt_filter_class_list_in_place(classes, count, outCount);
    }
    if (outCount != NULL) {
        *outCount = count;
    }
    return classes;
}

extern const struct mach_header **pt_orig_objc_copyImageHeaders(unsigned int *outCount)
    __asm__("_objc_copyImageHeaders") __attribute__((weak_import));

static const struct mach_header **pt_objc_copyImageHeaders(unsigned int *outCount) {
    if (pt_orig_objc_copyImageHeaders == NULL) {
        if (outCount != NULL) {
            *outCount = 0;
        }
        return NULL;
    }
    const void *caller = __builtin_return_address(0);
    if (pt_is_bypass_enabled() && !pt_is_effective_system_or_playtools_caller(caller)) {
        if (pt_is_compat13_7_active()) {
            if (outCount != NULL) {
                *outCount = 0;
            }
            return NULL;
        }
        unsigned int count = 0;
        const struct mach_header **headers = pt_orig_objc_copyImageHeaders(&count);
        if (headers != NULL) {
            unsigned int writeIdx = 0;
            for (unsigned int i = 0; i < count; i++) {
                const struct mach_header *mh = headers[i];
                if (mh == NULL || pt_is_hidden_dyld_image_header(mh)) {
                    continue;
                }
                const char *img = pt_dyld_lookup_image_name_for_mh(mh);
                if (img != NULL && pt_should_hide_dyld_image(img)) {
                    continue;
                }
                pt_try_sanitize_mach_header_page0_in_place(mh);
                headers[writeIdx++] = mh;
            }
            if (writeIdx == 0) {
                free(headers);
                headers = NULL;
            } else {
                headers[writeIdx] = NULL;
            }
            if (outCount != NULL) {
                *outCount = writeIdx;
            }
        } else if (outCount != NULL) {
            *outCount = 0;
        }
        return headers;
    }
    return pt_orig_objc_copyImageHeaders(outCount);
}

extern const char **pt_orig_objc_copyClassNamesForImageHeader(const void *mh, unsigned int *outCount)
    __asm__("_objc_copyClassNamesForImageHeader") __attribute__((weak_import));

static const char **pt_objc_copyClassNamesForImageHeader(const void *mh, unsigned int *outCount) {
    if (pt_orig_objc_copyClassNamesForImageHeader == NULL || mh == NULL) {
        if (outCount != NULL) {
            *outCount = 0;
        }
        return NULL;
    }
    const struct mach_header *real_mh = pt_uncloak_shadow_mach_header((const struct mach_header *)mh);
    const void *caller = __builtin_return_address(0);
    if (pt_is_bypass_enabled() && !pt_is_effective_system_or_playtools_caller(caller)) {
        const char *img_name = pt_dyld_lookup_image_name_for_mh(real_mh);
        const char *sanitized_img = (img_name != NULL && strncmp(img_name, "/System/iOSSupport/", 19) == 0)
            ? (img_name + 18)
            : img_name;
        if (pt_is_hidden_dyld_image_header(real_mh) ||
            (img_name != NULL && (pt_is_hidden_dyld_image_name(img_name) ||
                                  pt_is_post13_7_hidden_framework_path(img_name) ||
                                  pt_is_hidden_path(sanitized_img, caller)))) {
            if (outCount != NULL) {
                *outCount = 0;
            }
            return NULL;
        }
        if (img_name != NULL && strncmp(img_name, "/System/", 8) == 0) {
            unsigned int mergedCount = 0;
            const char **merged = pt_objc_copy_merged_class_names_for_path(img_name, &mergedCount);
            if (merged != NULL) {
                if (outCount != NULL) {
                    *outCount = mergedCount;
                }
                return merged;
            }
        }
        unsigned int count = 0;
        const char **names = pt_orig_objc_copyClassNamesForImageHeader((const void *)real_mh, &count);
        if (names != NULL) {
            unsigned int writeIdx = pt_filter_class_names_in_place(names, count);
            if (writeIdx == 0) {
                free((void *)names);
                names = NULL;
            }
            if (outCount != NULL) {
                *outCount = writeIdx;
            }
        } else if (outCount != NULL) {
            *outCount = 0;
        }
        return names;
    }
    return pt_orig_objc_copyClassNamesForImageHeader((const void *)real_mh, outCount);
}

static Class *pt_objc_copy_class_list_for_caller(unsigned int *outCount, const void *caller) {
    unsigned int count = 0;
    Class *classes = objc_copyClassList(&count);
    if (classes != NULL && pt_is_bypass_enabled() &&
        !pt_is_effective_system_or_playtools_caller(caller)) {
        return pt_filter_class_list_in_place(classes, count, outCount);
    }
    if (outCount != NULL) {
        *outCount = count;
    }
    return classes;
}

static Class *pt_objc_copyClassList(unsigned int *outCount) {
    return pt_objc_copy_class_list_for_caller(outCount, __builtin_return_address(0));
}

static int pt_objc_getClassList(Class *buffer, int bufferCount) {
    const void *caller = __builtin_return_address(0);
    if (!pt_is_bypass_enabled() ||
        pt_is_effective_system_or_playtools_caller(caller)) {
        return objc_getClassList(buffer, bufferCount);
    }
    unsigned int count = 0;
    Class *classes = pt_objc_copy_class_list_for_caller(&count, caller);
    if (classes == NULL) {
        return 0;
    }
    if (buffer != NULL && bufferCount > 0) {
        int limit = (int)count < bufferCount ? (int)count : bufferCount;
        for (int i = 0; i < limit; i++) {
            buffer[i] = classes[i];
        }
    }
    free(classes);
    return (int)count;
}

static inline BOOL pt_is_playtools_injected_method(Method m, SEL sel) {
    if (m == NULL || sel == NULL) {
        return NO;
    }
    if (!pt_is_registered_hidden_swizzle_selector(sel) &&
        !pt_is_hidden_objc_selector_name(sel_getName(sel))) {
        return NO;
    }
    const void *imp = (const void *)method_getImplementation(m);
    return pt_is_address_in_playtools(imp) || pt_is_swizzled_orig_imp(imp);
}

#define PT_SWIZZLED_METHOD_BACKUP_SLOTS 2048U
typedef struct {
    Method orig_method;
    Method backup_method;
    IMP hook_imp;
    IMP orig_imp;
    IMP *orig_slot_ptr;
    _Atomic uint64_t seq;
} pt_swizzled_method_backup_slot_t;

static os_unfair_lock s_swizzled_method_backups_lock = OS_UNFAIR_LOCK_INIT;
static pt_swizzled_method_backup_slot_t s_swizzled_method_backup_slots[PT_SWIZZLED_METHOD_BACKUP_SLOTS];

static inline size_t pt_swizzled_method_hash(uintptr_t key) {
    uint64_t h = ((uint64_t)(key >> 2) * 11400714819323198485ULL);
    return (size_t)((h >> 53) & (PT_SWIZZLED_METHOD_BACKUP_SLOTS - 1U));
}

__attribute__((visibility("hidden"))) void pt_register_swizzled_method_backup_with_slot(Method orig_method,
                                                                                        Method backup_method,
                                                                                        IMP hook_imp,
                                                                                        IMP orig_imp,
                                                                                        IMP *orig_slot_ptr) {
    if (orig_method == NULL || backup_method == NULL || hook_imp == NULL || orig_imp == NULL) {
        return;
    }
    uintptr_t key = (uintptr_t)orig_method;
    size_t start = pt_swizzled_method_hash(key);
    os_unfair_lock_lock(&s_swizzled_method_backups_lock);
    for (size_t probe = 0; probe < PT_SWIZZLED_METHOD_BACKUP_SLOTS; probe++) {
        size_t idx = (start + probe) & (PT_SWIZZLED_METHOD_BACKUP_SLOTS - 1U);
        pt_swizzled_method_backup_slot_t *slot = &s_swizzled_method_backup_slots[idx];
        Method cur = slot->orig_method;
        if (cur == orig_method || cur == NULL) {
            uint64_t s = atomic_load_explicit(&slot->seq, memory_order_relaxed);
            atomic_store_explicit(&slot->seq, s + 1U, memory_order_release);
            atomic_thread_fence(memory_order_release);
            slot->orig_method = orig_method;
            slot->backup_method = backup_method;
            slot->hook_imp = hook_imp;
            slot->orig_imp = orig_imp;
            slot->orig_slot_ptr = orig_slot_ptr;
            atomic_store_explicit(&slot->seq, s + 2U, memory_order_release);
            break;
        }
    }
    os_unfair_lock_unlock(&s_swizzled_method_backups_lock);
}

__attribute__((visibility("hidden"))) void pt_register_swizzled_method_backup(Method orig_method,
                                                                              Method backup_method,
                                                                              IMP hook_imp,
                                                                              IMP orig_imp) {
    pt_register_swizzled_method_backup_with_slot(orig_method, backup_method, hook_imp, orig_imp, NULL);
}

static BOOL pt_lookup_swizzled_method_backup_ex(Method m,
                                                Method *out_backup,
                                                IMP *out_hook,
                                                IMP *out_orig,
                                                IMP **out_slot_ptr) {
    if (m == NULL) {
        return NO;
    }
    uintptr_t key = (uintptr_t)m;
    size_t start = pt_swizzled_method_hash(key);
    for (size_t probe = 0; probe < PT_SWIZZLED_METHOD_BACKUP_SLOTS; probe++) {
        size_t idx = (start + probe) & (PT_SWIZZLED_METHOD_BACKUP_SLOTS - 1U);
        pt_swizzled_method_backup_slot_t *slot = &s_swizzled_method_backup_slots[idx];
        Method cur = NULL;
        Method bk = NULL;
        IMP hk = NULL;
        IMP og = NULL;
        IMP *sp = NULL;
        BOOL resolved = NO;
        for (int retry = 0; retry < 4; retry++) {
            uint64_t s1 = atomic_load_explicit(&slot->seq, memory_order_acquire);
            if ((s1 & 1ULL) != 0ULL) {
                continue;
            }
            if (s1 == 0ULL) {
                return NO;
            }
            cur = slot->orig_method;
            bk = slot->backup_method;
            hk = slot->hook_imp;
            og = slot->orig_imp;
            sp = slot->orig_slot_ptr;
            atomic_thread_fence(memory_order_acquire);
            uint64_t s2 = atomic_load_explicit(&slot->seq, memory_order_acquire);
            if (s1 == s2) {
                resolved = YES;
                break;
            }
        }
        if (!resolved) {
            os_unfair_lock_lock(&s_swizzled_method_backups_lock);
            cur = slot->orig_method;
            bk = slot->backup_method;
            hk = slot->hook_imp;
            og = slot->orig_imp;
            sp = slot->orig_slot_ptr;
            os_unfair_lock_unlock(&s_swizzled_method_backups_lock);
        }
        if (cur == NULL) {
            return NO;
        }
        if (cur == m) {
            if (out_backup != NULL) *out_backup = bk;
            if (out_hook != NULL) *out_hook = hk;
            if (out_orig != NULL) *out_orig = og;
            if (out_slot_ptr != NULL) *out_slot_ptr = sp;
            return YES;
        }
    }
    return NO;
}

static BOOL pt_lookup_swizzled_method_backup(Method m,
                                             Method *out_backup,
                                             IMP *out_hook,
                                             IMP *out_orig) {
    return pt_lookup_swizzled_method_backup_ex(m, out_backup, out_hook, out_orig, NULL);
}

static void pt_sync_swizzled_backup_slot_for_backup_method(Method backup_m, IMP new_imp) {
    if (backup_m == NULL || new_imp == NULL) {
        return;
    }
    IMP *slot_ptr = NULL;
    os_unfair_lock_lock(&s_swizzled_method_backups_lock);
    for (size_t i = 0; i < PT_SWIZZLED_METHOD_BACKUP_SLOTS; i++) {
        pt_swizzled_method_backup_slot_t *slot = &s_swizzled_method_backup_slots[i];
        if (slot->orig_method != NULL && slot->backup_method == backup_m) {
            slot_ptr = slot->orig_slot_ptr;
            break;
        }
    }
    os_unfair_lock_unlock(&s_swizzled_method_backups_lock);
    if (slot_ptr != NULL) {
        __atomic_store_n(slot_ptr, new_imp, __ATOMIC_RELEASE);
    }
}

static IMP pt_resolve_guest_visible_swizzled_imp(Method m, IMP imp) {
    if (imp == NULL) {
        return NULL;
    }
    const void *stripped = pt_strip_code_ptr((const void *)imp);
    if (!pt_is_address_in_playtools(stripped)) {
        const void *orig = pt_lookup_swizzled_raw_orig_imp(stripped);
        return (orig != NULL) ? (IMP)orig : imp;
    }
    if (m != NULL) {
        Method backup_m = NULL;
        IMP hook_imp = NULL;
        IMP orig_imp = NULL;
        if (pt_lookup_swizzled_method_backup(m, &backup_m, &hook_imp, &orig_imp) &&
            hook_imp != NULL &&
            pt_strip_code_ptr((const void *)imp) == pt_strip_code_ptr((const void *)hook_imp)) {
            if (backup_m != NULL) {
                IMP cur_backup = method_getImplementation(backup_m);
                if (cur_backup != NULL &&
                    (orig_imp == NULL ||
                     pt_strip_code_ptr((const void *)cur_backup) != pt_strip_code_ptr((const void *)orig_imp))) {
                    return cur_backup;
                }
            }
            const void *raw_orig = pt_lookup_swizzled_raw_orig_imp((const void *)imp);
            if (raw_orig != NULL) {
                return (IMP)raw_orig;
            }
            if (orig_imp != NULL) {
                return orig_imp;
            }
        }
    }
    const void *orig = pt_lookup_swizzled_raw_orig_imp((const void *)imp);
    if (orig != NULL) {
        return (IMP)orig;
    }
    return imp;
}

static Method pt_class_get_method_common(Class cls, SEL name, BOOL isClassMethod, const void *caller) {
    if (!pt_is_valid_user_pointer((__bridge const void *)cls) ||
        !pt_is_valid_user_pointer((const void *)name)) {
        return NULL;
    }
    int is_sys_caller = -1;
    if (pt_is_bypass_enabled()) {
        BOOL checkMeta = isClassMethod ? YES : class_isMetaClass(cls);
        if (pt_is_hidden_post13_7_method(cls, name, checkMeta) ||
            pt_is_hidden_macos_only_method(cls, name, checkMeta)) {
            is_sys_caller = pt_is_effective_system_or_playtools_caller(caller) ? 1 : 0;
            if (is_sys_caller == 0) {
                return NULL;
            }
        }
    }
    Method m = isClassMethod ? class_getClassMethod(cls, name) : class_getInstanceMethod(cls, name);
    if (m != NULL && pt_is_bypass_enabled() && pt_is_playtools_injected_method(m, name)) {
        if (is_sys_caller < 0) {
            is_sys_caller = pt_is_effective_system_or_playtools_caller(caller) ? 1 : 0;
        }
        if (is_sys_caller == 0) {
            return NULL;
        }
    }
    return m;
}

static Method pt_class_getInstanceMethod(Class cls, SEL name) {
    return pt_class_get_method_common(cls, name, NO, __builtin_return_address(0));
}

static Method pt_class_getClassMethod(Class cls, SEL name) {
    return pt_class_get_method_common(cls, name, YES, __builtin_return_address(0));
}

static IMP pt_method_getImplementation(Method m) {
    if (m == NULL) {
        return NULL;
    }
    IMP imp = method_getImplementation(m);
    if (imp != NULL && pt_is_bypass_enabled() &&
        !pt_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        SEL sel = method_getName(m);
        if (sel != NULL && pt_is_playtools_injected_method(m, sel)) {
            return NULL;
        }
        return pt_resolve_guest_visible_swizzled_imp(m, imp);
    }
    return imp;
}

extern IMP pt_orig_object_getMethodImplementation(__unsafe_unretained id obj, SEL name) __asm__("_object_getMethodImplementation") __attribute__((weak_import));

static IMP pt_get_method_imp_common(Class cls, __unsafe_unretained id obj, SEL name, BOOL isObjectForm, const void *caller) {
    int is_sys_caller = -1;
    if (cls != Nil && pt_is_bypass_enabled()) {
        BOOL isMeta = class_isMetaClass(cls);
        if (pt_is_hidden_post13_7_method(cls, name, isMeta) ||
            pt_is_hidden_macos_only_method(cls, name, isMeta)) {
            is_sys_caller = pt_is_effective_system_or_playtools_caller(caller) ? 1 : 0;
            if (is_sys_caller == 0) {
                return class_getMethodImplementation(cls, sel_registerName("__pt_ps_nonexistent_sel_lookup__"));
            }
        }
    }
    IMP imp = isObjectForm
        ? ((&pt_orig_object_getMethodImplementation != NULL) ? pt_orig_object_getMethodImplementation(obj, name) : NULL)
        : class_getMethodImplementation(cls, name);
    if (imp != NULL && cls != Nil && pt_is_bypass_enabled()) {
        if (is_sys_caller < 0) {
            is_sys_caller = pt_is_effective_system_or_playtools_caller(caller) ? 1 : 0;
        }
        if (is_sys_caller == 0) {
            Method m = class_getInstanceMethod(cls, name);
            if (m != NULL && pt_is_playtools_injected_method(m, name)) {
                return class_getMethodImplementation(cls, sel_registerName("__pt_ps_nonexistent_sel_lookup__"));
            }
            return pt_resolve_guest_visible_swizzled_imp(m, imp);
        }
    }
    return imp;
}

static IMP pt_class_getMethodImplementation(Class cls, SEL name) {
    if (!pt_is_valid_user_pointer((__bridge const void *)cls) ||
        !pt_is_valid_user_pointer((const void *)name)) {
        return NULL;
    }
    return pt_get_method_imp_common(cls, nil, name, NO, __builtin_return_address(0));
}

static IMP pt_object_getMethodImplementation(__unsafe_unretained id obj, SEL name) {
    if (obj == nil || !pt_is_valid_user_pointer((const void *)name)) {
        return (&pt_orig_object_getMethodImplementation != NULL) ? pt_orig_object_getMethodImplementation(obj, name) : NULL;
    }
    return pt_get_method_imp_common(object_getClass(obj), obj, name, YES, __builtin_return_address(0));
}

static Method *pt_class_copyMethodList(Class cls, unsigned int *outCount) {
    unsigned int count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    if (methods != NULL && pt_is_bypass_enabled() &&
        !pt_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        BOOL isMeta = class_isMetaClass(cls);
        unsigned int writeIdx = 0;
        for (unsigned int i = 0; i < count; i++) {
            Method m = methods[i];
            if (m != NULL) {
                SEL sel = method_getName(m);
                if (sel != NULL &&
                    (pt_is_playtools_injected_method(m, sel) ||
                     pt_is_hidden_post13_7_method(cls, sel, isMeta) ||
                     pt_is_hidden_macos_only_method(cls, sel, isMeta))) {
                    continue;
                }
            }
            methods[writeIdx++] = m;
        }
        PT_FINISH_COMPACTED_LIST(methods, writeIdx, outCount, NULL);
    }
    if (outCount != NULL) {
        *outCount = count;
    }
    return methods;
}

#define PT_PROTECTED_METHOD_CAP 1024U
typedef struct {
    Method method;
    IMP hook_imp;
    IMP orig_imp;
} pt_protected_method_entry_t;

static os_unfair_lock s_protected_methods_lock = OS_UNFAIR_LOCK_INIT;
static pt_protected_method_entry_t s_protected_methods[PT_PROTECTED_METHOD_CAP];
static size_t s_protected_methods_count = 0;

static void pt_record_protected_method(Method m, IMP hook_imp, IMP orig_imp) {
    if (m == NULL || hook_imp == NULL || orig_imp == NULL) {
        return;
    }
    os_unfair_lock_lock(&s_protected_methods_lock);
    for (size_t i = 0; i < s_protected_methods_count; i++) {
        if (s_protected_methods[i].method == m) {
            s_protected_methods[i].hook_imp = hook_imp;
            s_protected_methods[i].orig_imp = orig_imp;
            os_unfair_lock_unlock(&s_protected_methods_lock);
            return;
        }
    }
    if (s_protected_methods_count < PT_PROTECTED_METHOD_CAP) {
        s_protected_methods[s_protected_methods_count++] = (pt_protected_method_entry_t){
            .method = m,
            .hook_imp = hook_imp,
            .orig_imp = orig_imp,
        };
    }
    os_unfair_lock_unlock(&s_protected_methods_lock);
}

static BOOL pt_lookup_protected_method(Method m, IMP *out_hook, IMP *out_orig) {
    if (m == NULL) {
        return NO;
    }
    BOOL found = NO;
    os_unfair_lock_lock(&s_protected_methods_lock);
    for (size_t i = 0; i < s_protected_methods_count; i++) {
        if (s_protected_methods[i].method == m) {
            if (out_hook != NULL) *out_hook = s_protected_methods[i].hook_imp;
            if (out_orig != NULL) *out_orig = s_protected_methods[i].orig_imp;
            found = YES;
            break;
        }
    }
    os_unfair_lock_unlock(&s_protected_methods_lock);
    return found;
}

static IMP s_nsobject_notFoundIMP = NULL;

__attribute__((visibility("hidden"))) BOOL pt_is_msg_forward_imp(IMP imp) {
    if (imp == NULL) {
        return NO;
    }
    const void *stripped = pt_strip_code_ptr((const void *)imp);
    if (stripped == pt_strip_code_ptr((const void *)&_objc_msgForward)) {
        return YES;
    }
    if (s_nsobject_notFoundIMP != NULL &&
        stripped == pt_strip_code_ptr((const void *)s_nsobject_notFoundIMP)) {
        return YES;
    }
    return NO;
}

static const void *pt_resolve_effective_cloaked_orig(Method m,
                                                      const void *cloaked_orig,
                                                      BOOL already_checked_backup,
                                                      Method backup_m,
                                                      IMP *io_hook_imp,
                                                      IMP *io_backup_orig) {
    const void *effective = cloaked_orig;
    if (already_checked_backup ||
        pt_lookup_swizzled_method_backup(m, &backup_m, io_hook_imp, io_backup_orig)) {
        if (backup_m != NULL) {
            IMP cur_bk = method_getImplementation(backup_m);
            if (cur_bk != NULL && !pt_is_msg_forward_imp(cur_bk)) {
                effective = (const void *)cur_bk;
            }
        }
    }
    return effective;
}

// Returns YES if caller should return `*out_ret` immediately; otherwise caller mutates with `*out_new_imp`
// and if `*out_return_prev` is YES returns `*out_prev_ret` instead of the raw setter return value.
static BOOL pt_prepare_protected_method_mutation(Method m,
                                                 IMP imp,
                                                 IMP *out_ret,
                                                 IMP *out_new_imp,
                                                 BOOL *out_return_prev,
                                                 IMP *out_prev_ret) {
    *out_new_imp = imp;
    *out_return_prev = NO;
    IMP cur = method_getImplementation(m);
    BOOL isMsgForward = pt_is_msg_forward_imp(imp);
    Method backup_m = NULL;
    IMP hook_imp = NULL;
    IMP backup_orig = NULL;
    IMP *orig_slot_ptr = NULL;
    BOOL has_backup = (cur != NULL) && pt_lookup_swizzled_method_backup_ex(m, &backup_m, &hook_imp, &backup_orig, &orig_slot_ptr);
    if (!isMsgForward &&
        has_backup &&
        backup_m != NULL &&
        hook_imp != NULL &&
        pt_strip_code_ptr((const void *)cur) == pt_strip_code_ptr((const void *)hook_imp)) {
        IMP prev_backup = method_setImplementation(backup_m, imp);
        if (orig_slot_ptr != NULL) {
            __atomic_store_n(orig_slot_ptr, imp, __ATOMIC_RELEASE);
        }
        *out_ret = prev_backup ?: backup_orig;
        return YES;
    }
    const void *cloaked_orig = (cur != NULL) ? pt_lookup_swizzled_raw_orig_imp((const void *)cur) : NULL;
    if (cloaked_orig != NULL) {
        IMP effective_orig = (IMP)pt_resolve_effective_cloaked_orig(
            m, cloaked_orig, backup_m != NULL, backup_m, &hook_imp, &backup_orig);
        pt_record_protected_method(m, cur, effective_orig);
        if (pt_strip_code_ptr((const void *)imp) == pt_strip_code_ptr((const void *)effective_orig)) {
            *out_ret = effective_orig;
            return YES;
        }
        *out_return_prev = YES;
        *out_prev_ret = cur;
        return NO;
    }
    IMP saved_hook = NULL;
    IMP saved_orig = NULL;
    if (pt_lookup_protected_method(m, &saved_hook, &saved_orig) &&
        saved_hook != NULL &&
        pt_strip_code_ptr((const void *)imp) == pt_strip_code_ptr((const void *)saved_orig)) {
        *out_new_imp = saved_hook;
    }
    return NO;
}

static IMP pt_method_setImplementation(Method m, IMP imp) {
    if (m == NULL || imp == NULL) {
        return NULL;
    }
    IMP new_imp = imp;
    if (pt_is_bypass_enabled() &&
        !pt_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        SEL sel = method_getName(m);
        if (sel != NULL && pt_is_playtools_injected_method(m, sel)) {
            return NULL;
        }
        IMP quick_ret = NULL;
        IMP prev_ret = NULL;
        BOOL return_prev = NO;
        if (pt_prepare_protected_method_mutation(m, imp, &quick_ret, &new_imp, &return_prev, &prev_ret)) {
            return quick_ret;
        }
        if (return_prev) {
            (void)method_setImplementation(m, new_imp);
            return prev_ret;
        }
    }
    return method_setImplementation(m, new_imp);
}

static IMP pt_class_replaceMethod(Class cls, SEL name, IMP imp, const char *types) {
    if (imp == NULL ||
        !pt_is_valid_user_pointer((__bridge const void *)cls) ||
        !pt_is_valid_user_pointer((const void *)name)) {
        return NULL;
    }
    IMP new_imp = imp;
    if (pt_is_bypass_enabled() &&
        !pt_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        Method m = class_getInstanceMethod(cls, name);
        if (m != NULL && pt_is_playtools_injected_method(m, name)) {
            return NULL;
        }
        Class superCls = class_getSuperclass(cls);
        Method superM = (superCls != Nil) ? class_getInstanceMethod(superCls, name) : NULL;
        if (m != NULL && m != superM) {
            IMP quick_ret = NULL;
            IMP prev_ret = NULL;
            BOOL return_prev = NO;
            if (pt_prepare_protected_method_mutation(m, imp, &quick_ret, &new_imp, &return_prev, &prev_ret)) {
                return quick_ret;
            }
            if (return_prev) {
                (void)class_replaceMethod(cls, name, new_imp, types);
                return prev_ret;
            }
        }
    }
    return class_replaceMethod(cls, name, new_imp, types);
}

static void pt_exchange_try_redirect_backup(Method m, Method *eff, IMP *imp, BOOL other_is_msg_fwd) {
    Method backup = NULL;
    IMP hook = NULL;
    IMP backupOrig = NULL;
    if (!other_is_msg_fwd &&
        *imp != NULL &&
        pt_lookup_swizzled_method_backup(m, &backup, &hook, &backupOrig) &&
        backup != NULL && hook != NULL &&
        pt_strip_code_ptr((const void *)*imp) == pt_strip_code_ptr((const void *)hook)) {
        *eff = backup;
        *imp = NULL;
    }
}

static BOOL pt_exchange_check_cloaked_orig(Method m, Method eff, IMP imp, IMP other_imp, const void **out_orig) {
    const void *orig = (imp != NULL) ? pt_lookup_swizzled_raw_orig_imp((const void *)imp) : NULL;
    if (orig != NULL) {
        Method bk = NULL;
        IMP hook = NULL;
        IMP bkOrig = NULL;
        orig = pt_resolve_effective_cloaked_orig(m, orig, NO, bk, &hook, &bkOrig);
        pt_record_protected_method(eff, imp, (IMP)orig);
        if (other_imp != NULL && pt_strip_code_ptr((const void *)other_imp) == pt_strip_code_ptr(orig)) {
            return NO;
        }
    }
    *out_orig = orig;
    return YES;
}

static void pt_method_exchangeImplementations(Method m1, Method m2) {
    if (m1 == NULL || m2 == NULL) {
        return;
    }
    Method eff1 = m1, eff2 = m2;
    IMP imp1 = NULL, imp2 = NULL;
    const void *orig1 = NULL, *orig2 = NULL;
    BOOL appCaller = (pt_is_bypass_enabled() &&
                      !pt_is_effective_system_or_playtools_caller(__builtin_return_address(0)));
    if (appCaller) {
        SEL s1 = method_getName(m1);
        SEL s2 = method_getName(m2);
        if ((s1 != NULL && pt_is_playtools_injected_method(m1, s1)) ||
            (s2 != NULL && pt_is_playtools_injected_method(m2, s2))) {
            return;
        }
        imp1 = method_getImplementation(m1);
        imp2 = method_getImplementation(m2);
        BOOL imp1IsMsgFwd = pt_is_msg_forward_imp(imp1);
        BOOL imp2IsMsgFwd = pt_is_msg_forward_imp(imp2);
        pt_exchange_try_redirect_backup(m1, &eff1, &imp1, imp2IsMsgFwd);
        pt_exchange_try_redirect_backup(m2, &eff2, &imp2, imp1IsMsgFwd);
        if (!pt_exchange_check_cloaked_orig(m1, eff1, imp1, imp2, &orig1) ||
            !pt_exchange_check_cloaked_orig(m2, eff2, imp2, imp1, &orig2)) {
            return;
        }
    }
    method_exchangeImplementations(eff1, eff2);
    if (appCaller) {
        if (eff1 != m1) {
            pt_sync_swizzled_backup_slot_for_backup_method(eff1, method_getImplementation(eff1));
        }
        if (eff2 != m2) {
            pt_sync_swizzled_backup_slot_for_backup_method(eff2, method_getImplementation(eff2));
        }
        if (orig1 != NULL && imp1 != NULL) {
            pt_record_protected_method(eff2, imp1, (IMP)orig1);
        }
        if (orig2 != NULL && imp2 != NULL) {
            pt_record_protected_method(eff1, imp2, (IMP)orig2);
        }
    }
}

static BOOL pt_is_hidden_objc_ivar_type_str(const char *s) {
    if (s == NULL || s[0] == '\0') {
        return NO;
    }
    static const char *const kTypeTokens[] = {
        "UINS", "NSWindow", "NSView", "NSApplication", "NSMenu",
        "NSToolbar", "NSTouchBar", "NSCursor", "PlayTools",
        "PlayCover", "MacOver", "AGXG"
    };
    return pt_cstr_has_any_substr(s, kTypeTokens, sizeof(kTypeTokens) / sizeof(kTypeTokens[0]));
}

static BOOL pt_is_class_in_app_bundle(Class cls) {
    if (cls == Nil) {
        return NO;
    }
    pt_ensure_bundle_path_map();
    if (s_real_app_bundle_len == 0) {
        return NO;
    }
    Class cur = cls;
    for (int hops = 0; hops < 8 && cur != Nil; hops++) {
        const char *img = class_getImageName(cur);
        if (img != NULL && img[0] != '\0') {
            return (pt_match_prefix_modulo_private(img, s_real_app_bundle_dir, s_real_app_bundle_len) != NULL);
        }
        cur = class_getSuperclass(cur);
    }
    return NO;
}

static BOOL pt_ivar_is_inherited_from_non_app_class(Class cls, const char *name, Ivar iv, BOOL isClassVar) {
    if (!pt_is_class_in_app_bundle(cls)) {
        return YES;
    }
    if (name == NULL || iv == NULL) {
        return NO;
    }
    Class sup = class_getSuperclass(cls);
    for (int hops = 0; hops < 16 && sup != Nil; hops++) {
        if (!pt_is_class_in_app_bundle(sup)) {
            break;
        }
        sup = class_getSuperclass(sup);
    }
    if (sup == Nil) {
        return NO;
    }
    Ivar superIv = isClassVar ? class_getClassVariable(sup, name) : class_getInstanceVariable(sup, name);
    return (superIv != NULL && superIv == iv);
}

static BOOL pt_is_hidden_objc_ivar(Ivar ivar, const char *ivarName) {
    const char *name = (ivarName != NULL) ? ivarName : ((ivar != NULL) ? ivar_getName(ivar) : NULL);
    static const char *const kIvarSubstrs[] = {
        "UINS", "NSWindow", "NSMenu", "NSToolbar", "NSTouchBar", "NSCursor",
        "PlayTools", "PlayCover", "MacOver", "MacCatalyst", "macCatalyst", "iOSAppOnMac"
    };
    if (name != NULL &&
        (PT_HAS_PREFIX_LIT(name, "_uins") ||
         pt_cstr_has_any_substr(name, kIvarSubstrs, sizeof(kIvarSubstrs) / sizeof(kIvarSubstrs[0])))) {
        return YES;
    }
    const char *enc = (ivar != NULL) ? ivar_getTypeEncoding(ivar) : NULL;
    return (enc != NULL && pt_is_hidden_objc_ivar_type_str(enc));
}

static Ivar *pt_class_copyIvarList(Class cls, unsigned int *outCount) {
    if (!pt_is_valid_user_pointer((__bridge const void *)cls)) {
        if (outCount != NULL) *outCount = 0;
        return NULL;
    }
    unsigned int count = 0;
    Ivar *ivars = class_copyIvarList(cls, &count);
    if (ivars != NULL && count > 0 && pt_is_bypass_enabled() &&
        !pt_is_class_in_app_bundle(cls) &&
        !pt_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        unsigned int writeIdx = 0;
        for (unsigned int i = 0; i < count; i++) {
            Ivar iv = ivars[i];
            if (iv != NULL && pt_is_hidden_objc_ivar(iv, NULL)) {
                continue;
            }
            ivars[writeIdx++] = iv;
        }
        PT_FINISH_COMPACTED_LIST(ivars, writeIdx, outCount, NULL);
    }
    if (outCount != NULL) {
        *outCount = count;
    }
    return ivars;
}

static Ivar pt_class_get_ivar_common(Class cls, const char *name, BOOL isClassVar, const void *caller) {
    if (!pt_is_valid_user_pointer((__bridge const void *)cls) ||
        !pt_is_valid_user_pointer(name)) {
        return NULL;
    }
    Ivar iv = isClassVar ? class_getClassVariable(cls, name) : class_getInstanceVariable(cls, name);
    if (iv != NULL && pt_is_bypass_enabled() &&
        !pt_is_effective_system_or_playtools_caller(caller) &&
        pt_ivar_is_inherited_from_non_app_class(cls, name, iv, isClassVar) &&
        pt_is_hidden_objc_ivar(iv, name)) {
        return NULL;
    }
    return iv;
}

static Ivar pt_class_getInstanceVariable(Class cls, const char *name) {
    return pt_class_get_ivar_common(cls, name, NO, __builtin_return_address(0));
}

static Ivar pt_class_getClassVariable(Class cls, const char *name) {
    return pt_class_get_ivar_common(cls, name, YES, __builtin_return_address(0));
}

static const char *pt_ivar_getTypeEncoding(Ivar v) {
    const char *enc = ivar_getTypeEncoding(v);
    if (enc != NULL && enc[0] == '@' &&
        pt_is_bypass_enabled() &&
        !pt_is_effective_system_or_playtools_caller(__builtin_return_address(0)) &&
        pt_is_hidden_objc_ivar_type_str(enc)) {
        return "@";
    }
    return enc;
}

static BOOL pt_class_respondsToSelector(Class cls, SEL sel) {
    if (!pt_is_valid_user_pointer((__bridge const void *)cls) ||
        !pt_is_valid_user_pointer((const void *)sel)) {
        return NO;
    }
    const void *caller = __builtin_return_address(0);
    int is_sys_caller = -1;
    if (pt_is_bypass_enabled()) {
        BOOL isMeta = class_isMetaClass(cls);
        if (pt_is_hidden_post13_7_method(cls, sel, isMeta) ||
            pt_is_hidden_macos_only_method(cls, sel, isMeta)) {
            is_sys_caller = pt_is_effective_system_or_playtools_caller(caller) ? 1 : 0;
            if (is_sys_caller == 0) {
                return NO;
            }
        }
    }
    BOOL orig = class_respondsToSelector(cls, sel);
    if (orig && pt_is_bypass_enabled()) {
        Method m = class_getInstanceMethod(cls, sel);
        if (m != NULL && pt_is_playtools_injected_method(m, sel)) {
            if (is_sys_caller < 0) {
                is_sys_caller = pt_is_effective_system_or_playtools_caller(caller) ? 1 : 0;
            }
            if (is_sys_caller == 0) {
                return NO;
            }
        }
    }
    return orig;
}

static objc_property_t pt_class_getProperty(Class cls, const char *name) {
    if (!pt_is_valid_user_pointer((__bridge const void *)cls) ||
        !pt_is_valid_user_pointer(name)) {
        return NULL;
    }
    if (pt_is_hidden_objc_property(cls, name) &&
        !pt_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return NULL;
    }
    return class_getProperty(cls, name);
}

static objc_property_t *pt_class_copyPropertyList(Class cls, unsigned int *outCount) {
    if (!pt_is_valid_user_pointer((__bridge const void *)cls)) {
        if (outCount != NULL) {
            *outCount = 0;
        }
        return NULL;
    }
    unsigned int count = 0;
    objc_property_t *props = class_copyPropertyList(cls, &count);
    if (props != NULL && count > 0 && pt_is_bypass_enabled() &&
        !pt_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        unsigned int writeIdx = 0;
        for (unsigned int i = 0; i < count; i++) {
            objc_property_t p = props[i];
            const char *pname = (p != NULL) ? property_getName(p) : NULL;
            if (pname != NULL && pt_is_hidden_objc_property(cls, pname)) {
                continue;
            }
            props[writeIdx++] = p;
        }
        PT_FINISH_COMPACTED_LIST(props, writeIdx, outCount, NULL);
    }
    if (outCount != NULL) {
        *outCount = count;
    }
    return props;
}

static os_unfair_lock s_cloak_bitmap_lock = OS_UNFAIR_LOCK_INIT;
static _Atomic uint64_t s_cloak_c0_bitmap[4];
static _Atomic uint64_t s_cloak_bitmap_reg_gen = UINT64_MAX;
static _Atomic uint64_t s_cloak_bitmap_dyld_gen = UINT64_MAX;
static _Atomic uint32_t s_cloak_bitmap_img_count = UINT32_MAX;

static void pt_refresh_cloak_c0_bitmap_if_needed(void) {
    pt_ensure_internal_hidden_classes_registered();
    uint64_t reg_gen = pt_hidden_registry_generation();
    BOOL cb_ready = atomic_load_explicit(&s_dyld_master_callbacks_ready, memory_order_acquire);
    uint64_t dyld_gen = atomic_load_explicit(&s_dyld_generation, memory_order_acquire);
    uint32_t img_count = cb_ready ? 0U : _dyld_image_count();
    if (reg_gen == atomic_load_explicit(&s_cloak_bitmap_reg_gen, memory_order_acquire) &&
        dyld_gen == atomic_load_explicit(&s_cloak_bitmap_dyld_gen, memory_order_acquire) &&
        (cb_ready || img_count == atomic_load_explicit(&s_cloak_bitmap_img_count, memory_order_acquire))) {
        return;
    }

    uint64_t words[4] = { 0ULL, 0ULL, 0ULL, 0ULL };
    pt_copy_hidden_class_firstchar_bitmap(words);

    static const char kStaticPrefixes[] = { '_', 'A', 'B', 'C', 'M', 'N', 'P', 'S', 'U', 'V', 'W' };
    for (size_t i = 0; i < sizeof(kStaticPrefixes); i++) {
        uint8_t ch = (uint8_t)kStaticPrefixes[i];
        words[ch >> 6] |= (1ULL << (ch & 63U));
    }

    uint32_t scanned_img_count = _dyld_image_count();
    if (pt_registered_hidden_image_header_count() > 0 || pt_registered_hidden_module_count() > 0) {
        pt_enter_internal_scope();
        for (uint32_t idx = 0; idx < scanned_img_count; idx++) {
            const struct mach_header *mh = _dyld_get_image_header(idx);
            const char *img_name = _dyld_get_image_name(idx);
            if (mh == NULL || mh->magic != MH_MAGIC_64) {
                continue;
            }
            if ((((const struct mach_header_64 *)mh)->flags & MH_DYLIB_IN_CACHE) != 0U) {
                continue;
            }
            if (!pt_is_hidden_dyld_image_header(mh) &&
                (img_name == NULL || !pt_is_registered_hidden_module(img_name))) {
                continue;
            }
            if (img_name != NULL && img_name[0] != '\0') {
                unsigned int cls_cnt = 0;
                const char **cls_names = objc_copyClassNamesForImage(img_name, &cls_cnt);
                if (cls_names != NULL) {
                    for (unsigned int k = 0; k < cls_cnt; k++) {
                        if (cls_names[k] != NULL && cls_names[k][0] != '\0') {
                            uint8_t c0 = (uint8_t)cls_names[k][0];
                            words[c0 >> 6] |= (1ULL << (c0 & 63U));
                        }
                    }
                    free(cls_names);
                }
            }
        }
        pt_leave_internal_scope();
    }

    os_unfair_lock_lock(&s_cloak_bitmap_lock);
    uint64_t post_reg_gen = pt_hidden_registry_generation();
    BOOL post_cb_ready = atomic_load_explicit(&s_dyld_master_callbacks_ready, memory_order_acquire);
    uint64_t post_dyld_gen = atomic_load_explicit(&s_dyld_generation, memory_order_acquire);
    uint32_t post_img_count = post_cb_ready ? scanned_img_count : _dyld_image_count();
    if (post_reg_gen != reg_gen || post_dyld_gen != dyld_gen || post_img_count > scanned_img_count) {
        os_unfair_lock_unlock(&s_cloak_bitmap_lock);
        return;
    }
    for (size_t w = 0; w < 4; w++) {
        atomic_store_explicit(&s_cloak_c0_bitmap[w], words[w], memory_order_release);
    }
    atomic_store_explicit(&s_cloak_bitmap_reg_gen, post_reg_gen, memory_order_release);
    atomic_store_explicit(&s_cloak_bitmap_dyld_gen, post_dyld_gen, memory_order_release);
    atomic_store_explicit(&s_cloak_bitmap_img_count, scanned_img_count, memory_order_release);
    os_unfair_lock_unlock(&s_cloak_bitmap_lock);
}

static inline BOOL pt_is_fast_cloakable_class_name(const char *cname) {
    if (cname == NULL || cname[0] == '\0') {
        return NO;
    }
    pt_refresh_cloak_c0_bitmap_if_needed();
    uint8_t c0 = (uint8_t)cname[0];
    uint64_t word = atomic_load_explicit(&s_cloak_c0_bitmap[c0 >> 6], memory_order_acquire);
    return ((word >> (c0 & 63U)) & 1ULL) != 0ULL;
}

static const char *pt_cloak_class_name_for_app(Class cls, const char *orig) {
    if (orig == NULL) {
        return orig;
    }
    if (orig[0] == '_' && orig[1] == 'N' &&
        pt_is_compat13_7_active() &&
        strcmp(orig, "_NSSwiftProcessInfo") == 0) {
        return "NSProcessInfo";
    }
    if (orig[0] == 'A' && orig[1] == 'G' && orig[2] == 'X' &&
        pt_parse_agx_gpu_class_name(orig, NULL, NULL)) {
        return pt_virtualize_agx_class_name(orig, cls);
    }
    BOOL is_heap_hidden = (cls != Nil && pt_is_hidden_runtime_class_ptr((__bridge const void *)cls));
    if (!is_heap_hidden &&
        !pt_is_fast_cloakable_class_name(orig) &&
        !(cls != Nil && pt_is_class_in_hidden_image(cls))) {
        return orig;
    }
    if (pt_should_cloak_runtime_class_for_app(orig, cls)) {
        Class vis = pt_visible_superclass_for_hidden_class(cls);
        const char *vname = (vis != Nil) ? class_getName(vis) : "NSObject";
        return (vname != NULL) ? vname : "NSObject";
    }
    return orig;
}

static _Atomic(const void *) s_cached_swift_pi_cls_ptr = NULL;
static _Atomic(const void *) s_cached_ns_pi_cls_ptr = NULL;

static Class pt_visible_superclass_without_name_lookup(Class cls) {
    Class cur = (cls != Nil) ? class_getSuperclass(cls) : Nil;
    for (int hops = 0; hops < 16 && cur != Nil; hops++) {
        const void *cur_ptr = (__bridge const void *)cur;
        if (!pt_is_address_in_playtools(cur_ptr) &&
            !pt_is_hidden_runtime_class_ptr(cur_ptr) &&
            !pt_is_address_in_hidden_dyld_image(cur_ptr)) {
            return cur;
        }
        cur = class_getSuperclass(cur);
    }
    const void *nsObj = pt_orig_objc_lookUpClass("NSObject");
    return (nsObj != NULL) ? (__bridge Class)nsObj : cls;
}

static const void *pt_cloak_hidden_obj_class(__unsafe_unretained id obj, Class cls, BOOL no_name_lookup) {
    if (class_isMetaClass(cls)) {
        Class target = (__bridge Class)(__bridge const void *)obj;
        Class vis = no_name_lookup
            ? pt_visible_superclass_without_name_lookup(target)
            : pt_visible_superclass_for_hidden_class(target);
        return (__bridge const void *)((vis != Nil) ? object_getClass((__bridge id)(__bridge const void *)vis) : cls);
    }
    return (__bridge const void *)(no_name_lookup
        ? pt_visible_superclass_without_name_lookup(cls)
        : pt_visible_superclass_for_hidden_class(cls));
}

static const void *pt_object_getClass(__unsafe_unretained id obj) {
    if (obj == nil) {
        return NULL;
    }
    Class cls = object_getClass(obj);
    if (cls == Nil ||
        !atomic_load_explicit(&s_libsystem_ready, memory_order_acquire) ||
        !pt_is_bypass_enabled()) {
        return (__bridge const void *)cls;
    }
    // Check immediate caller BEFORE touching class_getName(cls): libswiftCore's
    // _swift_initClassMetadataImpl (under /usr/lib/swift) calls object_getClass on
    // partially-initialized generic Swift metadata where class_getName crashes in
    // objc_class::installMangledNameForLazilyNamedClass. For libswiftCore / wrapper
    // callers (e.g. Swift type(of:)), use pointer/address checks only (zero class_getName).
    const void *caller = __builtin_return_address(0);
    if (pt_is_system_or_playtools_caller(caller)) {
        if (pt_is_effective_system_or_playtools_caller(caller)) {
            return (__bridge const void *)cls;
        }
        const void *cls_ptr = (__bridge const void *)cls;
        const void *swift_pi = atomic_load_explicit(&s_cached_swift_pi_cls_ptr, memory_order_acquire);
        BOOL is_swift_pi = (swift_pi != NULL && cls_ptr == swift_pi && pt_is_compat13_7_active());
        BOOL is_hidden_ptr = NO;
        if (!is_swift_pi) {
            if (pt_is_address_in_playtools(cls_ptr) || pt_is_hidden_runtime_class_ptr(cls_ptr)) {
                is_hidden_ptr = YES;
            } else if (pt_is_address_in_hidden_dyld_image(cls_ptr)) {
                const char *img_path = dyld_image_path_containing_address(cls_ptr);
                BOOL is_agx = (img_path != NULL && strstr(img_path, "AGXMetal") != NULL);
                if (!is_agx) {
                    is_hidden_ptr = YES;
                } else {
                    const char *raw_agx = class_getName(cls);
                    size_t apfx = 0;
                    if (!pt_parse_agx_gpu_class_name(raw_agx, &apfx, NULL)) {
                        is_hidden_ptr = YES;
                    }
                }
            }
        }
        if (is_swift_pi || is_hidden_ptr) {
            if (is_swift_pi) {
                const void *ns_pi = atomic_load_explicit(&s_cached_ns_pi_cls_ptr, memory_order_acquire);
                return (ns_pi != NULL) ? ns_pi : cls_ptr;
            }
            return pt_cloak_hidden_obj_class(obj, cls, YES);
        }
        return cls_ptr;
    }
    size_t vis_slot = 0U;
    uint64_t vis_tag = 0ULL;
    if (pt_vis_cls_fast_cache_hit(cls, &vis_slot, &vis_tag)) {
        return (__bridge const void *)cls;
    }
    if (pt_is_hidden_runtime_class_ptr((__bridge const void *)cls)) {
        return pt_cloak_hidden_obj_class(obj, cls, NO);
    }
    const char *cname = class_getName(cls);
    if (cname != NULL &&
        cname[0] == 'A' && cname[1] == 'G' && cname[2] == 'X' &&
        pt_parse_agx_gpu_class_name(cname, NULL, NULL)) {
        // Record AGX class virtualization mapping so NSClassFromString stays consistent.
        (void)pt_virtualize_agx_class_name(cname, cls);
        return (__bridge const void *)cls;
    }
    if (cname != NULL &&
        cname[0] == '_' && cname[1] == 'N' &&
        pt_is_compat13_7_active() &&
        strcmp(cname, "_NSSwiftProcessInfo") == 0) {
        return (__bridge const void *)[NSProcessInfo class];
    }
    BOOL in_hidden_img = pt_is_class_in_hidden_image(cls);
    if (!in_hidden_img && (cname == NULL || !pt_is_fast_cloakable_class_name(cname))) {
        pt_vis_cls_fast_cache_store_uncloaked(cls, vis_slot, vis_tag);
        return (__bridge const void *)cls;
    }
    if (in_hidden_img || pt_should_cloak_runtime_class_for_app(cname, cls)) {
        return pt_cloak_hidden_obj_class(obj, cls, NO);
    }
    pt_vis_cls_fast_cache_store_uncloaked(cls, vis_slot, vis_tag);
    return (__bridge const void *)cls;
}

static const char *pt_class_getName(Class cls) {
    const char *orig = class_getName(cls);
    if (orig == NULL || !pt_is_bypass_enabled()) {
        return orig;
    }
    size_t vis_slot = 0U;
    uint64_t vis_tag = 0ULL;
    if (pt_vis_cls_fast_cache_hit(cls, &vis_slot, &vis_tag)) {
        return orig;
    }
    if (!pt_is_fast_cloakable_class_name(orig) &&
        !pt_is_hidden_runtime_class_ptr((__bridge const void *)cls) &&
        !pt_is_class_in_hidden_image(cls)) {
        pt_vis_cls_fast_cache_store_uncloaked(cls, vis_slot, vis_tag);
        return orig;
    }
    if (!pt_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        const char *cloaked = pt_cloak_class_name_for_app(cls, orig);
        if (cloaked == orig) {
            pt_vis_cls_fast_cache_store_uncloaked(cls, vis_slot, vis_tag);
        }
        return cloaked;
    }
    return orig;
}

static const char *pt_object_getClassName(__unsafe_unretained id obj) {
    const char *orig = object_getClassName(obj);
    if (orig == NULL || !pt_is_bypass_enabled()) {
        return orig;
    }
    Class cls = (obj != nil) ? object_getClass(obj) : Nil;
    size_t vis_slot = 0U;
    uint64_t vis_tag = 0ULL;
    if (cls != Nil && pt_vis_cls_fast_cache_hit(cls, &vis_slot, &vis_tag)) {
        return orig;
    }
    if (!pt_is_fast_cloakable_class_name(orig) &&
        !(cls != Nil && pt_is_hidden_runtime_class_ptr((__bridge const void *)cls)) &&
        !(cls != Nil && pt_is_class_in_hidden_image(cls))) {
        if (cls != Nil) {
            pt_vis_cls_fast_cache_store_uncloaked(cls, vis_slot, vis_tag);
        }
        return orig;
    }
    if (!pt_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        const char *cloaked = pt_cloak_class_name_for_app(cls, orig);
        if (cloaked == orig && cls != Nil) {
            pt_vis_cls_fast_cache_store_uncloaked(cls, vis_slot, vis_tag);
        }
        return cloaked;
    }
    return orig;
}

extern NSString *pt_orig_NSStringFromClass(Class aClass) __asm__("_NSStringFromClass");

static NSString *pt_NSStringFromClass(Class aClass) {
    if (aClass != Nil && pt_is_bypass_enabled()) {
        size_t vis_slot = 0U;
        uint64_t vis_tag = 0ULL;
        if (pt_vis_cls_fast_cache_hit(aClass, &vis_slot, &vis_tag)) {
            return pt_orig_NSStringFromClass(aClass);
        }
        const char *raw = class_getName(aClass);
        if (raw != NULL &&
            !pt_is_fast_cloakable_class_name(raw) &&
            !pt_is_hidden_runtime_class_ptr((__bridge const void *)aClass) &&
            !pt_is_class_in_hidden_image(aClass)) {
            pt_vis_cls_fast_cache_store_uncloaked(aClass, vis_slot, vis_tag);
            return pt_orig_NSStringFromClass(aClass);
        }
        if (!pt_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
            if (raw != NULL) {
                const char *cloaked = pt_cloak_class_name_for_app(aClass, raw);
                if (cloaked != NULL && cloaked != raw) {
                    NSString *s = [NSString stringWithUTF8String:cloaked];
                    if (s != nil) {
                        return s;
                    }
                } else {
                    pt_vis_cls_fast_cache_store_uncloaked(aClass, vis_slot, vis_tag);
                }
            }
        }
    }
    return pt_orig_NSStringFromClass(aClass);
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
extern int32_t NSVersionOfRunTimeLibrary(const char *libraryName);
extern int32_t NSVersionOfLinkTimeLibrary(const char *libraryName);

static int32_t pt_spoofed_short_library_version_if_needed(const char *libraryName, int32_t orig) {
    if (libraryName == NULL || libraryName[0] == '\0') {
        return orig;
    }
    uint32_t clamp = pt_get_compat_version_clamp();
    BOOL is13 = (clamp == 0x000D0700U);
    BOOL is18 = (clamp == 0x00120300U);
    if (!is13 && !is18) {
        return orig;
    }
    static const struct {
        const char *name;
        int32_t v13;
        int32_t v18;
    } kLibVersions[] = {
        { "Foundation", (1677 << 16) | (104 << 8), (3339 << 16) },
        { "CoreFoundation", (1677 << 16) | (104 << 8), (3339 << 16) },
        { "UIKit", (3698 << 16) | (54 << 8), (8315 << 16) },
        { "UIKitCore", (3698 << 16) | (54 << 8), (8315 << 16) },
        { "WebKit", (609 << 16) | (4 << 8), (620 << 16) | (2 << 8) },
        { "JavaScriptCore", (609 << 16) | (4 << 8), (620 << 16) | (2 << 8) },
        { "CFNetwork", (1128 << 16), (3826 << 16) },
        { "CoreGraphics", (1355 << 16) | (13 << 8), (1889 << 16) | (3 << 8) },
        { "QuartzCore", (841 << 16) | (20 << 8), (1150 << 16) | (29 << 8) },
        { "Metal", (212 << 16) | (7 << 8), (367 << 16) | (6 << 8) },
        { "CoreMotion", (2418 << 16) | (2 << 8), (2956 << 16) },
        { "AVFoundation", (1800 << 16) | (12 << 8), (2315 << 16) | (6 << 8) },
        { "Security", (59306 << 16) | (140 << 8), (int32_t)((61439U << 16) | (80U << 8)) },
        { "System", (1281 << 16) | (100 << 8), (1351 << 16) },
        { "libSystem.B", (1281 << 16) | (100 << 8), (1351 << 16) },
        { "objc", (781 << 16) | (2 << 8), (940 << 16) },
        { "libobjc.A", (781 << 16) | (2 << 8), (940 << 16) },
        { "Photos", (161 << 16), (730 << 16) },
        { "GameController", (101 << 16), (1200 << 16) },
        { "SwiftUI", (1403 << 16), (6330 << 16) },
        { "CoreLocation", (2400 << 16), (2956 << 16) },
        { "CoreText", (644 << 16), (840 << 16) },
        { "CoreImage", (940 << 16), (1500 << 16) },
        { "ImageIO", (1972 << 16), (2646 << 16) },
        { "Network", (1880 << 16), (4277 << 16) },
        { "CoreAudio", (1104 << 16), (1490 << 16) },
        { "AudioToolbox", (1104 << 16), (1490 << 16) },
        { "CoreBluetooth", (1256 << 16), (1855 << 16) },
        { "StoreKit", (379 << 16), (1055 << 16) },
        { "dispatch", (1173 << 16) | (100 << 8), (1504 << 16) | (60 << 8) },
        { "libdispatch", (1173 << 16) | (100 << 8), (1504 << 16) | (60 << 8) },
        { "dyld", (750 << 16) | (6 << 8), (1260 << 16) },
        { "libdyld", (750 << 16) | (6 << 8), (1260 << 16) },
        { "swiftCore", (1103 << 16) | (8 << 8), (6000 << 16) },
        { "libswiftCore", (1103 << 16) | (8 << 8), (6000 << 16) },
        { "icucore", (64200 << 16) | (1 << 8), (74 << 16) | (2 << 8) },
        { "libicucore.A", (64200 << 16) | (1 << 8), (74 << 16) | (2 << 8) },
    };
    for (size_t i = 0; i < sizeof(kLibVersions) / sizeof(kLibVersions[0]); i++) {
        if (strcmp(libraryName, kLibVersions[i].name) == 0) {
            int32_t v = is13 ? kLibVersions[i].v13 : kLibVersions[i].v18;
            return (v != -1) ? v : orig;
        }
    }
    return orig;
}

static BOOL pt_is_hidden_short_library_name(const char *libraryName) {
    if (libraryName == NULL || libraryName[0] == '\0') {
        return NO;
    }
    static const char *const kHiddenSubstrs[] = { "PlayTools", "AKInterface", "UserPlugins" };
    static const char *const kHiddenExact[] = {
        "Rosetta", "libRosetta", "oah", "liboah", "UniversalAccess", "SMC"
    };
    static const char *const kCompat13Exact[] = {
        "swift_Concurrency", "libswift_Concurrency",
        "swift_StringProcessing", "libswift_StringProcessing"
    };
    if (pt_is_registered_hidden_module(libraryName) ||
        pt_cstr_has_any_substr(libraryName, kHiddenSubstrs, sizeof(kHiddenSubstrs) / sizeof(kHiddenSubstrs[0])) ||
        PT_HAS_PREFIX_LIT(libraryName, "AGXMetal") ||
        pt_cstr_in_list(libraryName, kHiddenExact, sizeof(kHiddenExact) / sizeof(kHiddenExact[0])) ||
        (pt_is_compat13_7_active() &&
         pt_cstr_in_list(libraryName, kCompat13Exact, sizeof(kCompat13Exact) / sizeof(kCompat13Exact[0])))) {
        return YES;
    }
    char fwPath[256];
    int n = snprintf(fwPath, sizeof(fwPath), "/%s.framework/%s", libraryName, libraryName);
    if (n > 0 && (size_t)n < sizeof(fwPath) &&
        (pt_is_macos_only_framework_path(fwPath) || pt_is_post13_7_hidden_framework_path(fwPath))) {
        return YES;
    }
    static const char *const kLibFmts[] = { "/usr/lib/%s.dylib", "/usr/lib/lib%s.dylib" };
    for (size_t i = 0; i < sizeof(kLibFmts) / sizeof(kLibFmts[0]); i++) {
        n = snprintf(fwPath, sizeof(fwPath), kLibFmts[i], libraryName);
        if (n > 0 && (size_t)n < sizeof(fwPath) &&
            (pt_is_hidden_dyld_image_name(fwPath) || pt_is_post13_7_hidden_framework_path(fwPath))) {
            return YES;
        }
    }
    return NO;
}

static int32_t pt_ns_version_of_library_common(const char *libraryName,
                                               const void *caller,
                                               int32_t (*orig_fn)(const char *)) {
    BOOL appCaller = (libraryName != NULL &&
                      pt_is_bypass_enabled() &&
                      !pt_is_effective_system_or_playtools_caller(caller));
    if (appCaller && pt_is_hidden_short_library_name(libraryName)) {
        return -1;
    }
    int32_t orig = orig_fn(libraryName);
    if (orig != -1 && appCaller) {
        return pt_spoofed_short_library_version_if_needed(libraryName, orig);
    }
    return orig;
}

static int32_t pt_NSVersionOfRunTimeLibrary(const char *libraryName) {
    return pt_ns_version_of_library_common(libraryName, __builtin_return_address(0), NSVersionOfRunTimeLibrary);
}

static int32_t pt_NSVersionOfLinkTimeLibrary(const char *libraryName) {
    return pt_ns_version_of_library_common(libraryName, __builtin_return_address(0), NSVersionOfLinkTimeLibrary);
}
#pragma clang diagnostic pop

static uint32_t pt_dyld_image_count(void) {
    if (pt_is_bypass_enabled() &&
        !pt_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        pt_shield_hit(PT_SHIELD_DYLD_IMAGE_CLOAK);
        return pt_dyld_virtual_count();
    }
    return _dyld_image_count();
}

static const char *pt_dyld_get_image_name(uint32_t image_index) {
    const void *caller = __builtin_return_address(0);
    if (pt_is_bypass_enabled() && !pt_is_effective_system_or_playtools_caller(caller)) {
        pt_shield_hit(PT_SHIELD_DYLD_IMAGE_CLOAK);
        uint32_t real_idx = 0;
        if (!pt_dyld_virtual_to_real_index(image_index, &real_idx)) {
            return NULL;
        }
        const char *name = _dyld_get_image_name(real_idx);
        if (name != NULL) {
            return pt_sanitize_image_path_for_app(name);
        }
        return name;
    }
    return _dyld_get_image_name(image_index);
}

#ifndef MH_DYLIB_IN_CACHE
#define MH_DYLIB_IN_CACHE 0x80000000U
#endif

#define PT_MAX_SHADOW_MACH_HEADERS 256U

typedef struct {
    const struct mach_header *real_mh;
    const struct mach_header *shadow_mh;
    vm_size_t alloc_size;
} pt_shadow_mach_header_entry_t;

static os_unfair_lock s_shadow_mh_lock = OS_UNFAIR_LOCK_INIT;
static pt_shadow_mach_header_entry_t s_shadow_mh_entries[PT_MAX_SHADOW_MACH_HEADERS];
static uint32_t s_shadow_mh_count = 0;
static _Atomic uint32_t s_shadow_mh_count_atomic = 0;

#define PT_NO_SHADOW_MH_SLOTS 256U
typedef struct {
    _Atomic(uintptr_t) mh;
    _Atomic(uint64_t) tag;
} pt_no_shadow_mh_slot_t;
static pt_no_shadow_mh_slot_t s_no_shadow_mh_cache[PT_NO_SHADOW_MH_SLOTS];

static inline size_t pt_no_shadow_mh_slot_idx(uintptr_t mh_ptr) {
    uint64_t h = ((uint64_t)(mh_ptr >> 4) * 11400714819323198485ULL);
    return (size_t)((h >> 56) & (PT_NO_SHADOW_MH_SLOTS - 1U));
}

static BOOL pt_lc_dylib_name_should_drop(const char *name) {
    if (name == NULL || name[0] == '\0') {
        return NO;
    }
    return pt_is_hidden_dyld_image_name(name) ||
           strstr(name, "/Users/") != NULL ||
           strcasestr(name, "PlayCover") != NULL ||
           strcasestr(name, "MacOver") != NULL ||
           strcasestr(name, "app.makedie") != NULL;
}

static BOOL pt_extract_backup_main_code_signature(uint32_t *out_dataoff, uint32_t *out_datasize) {
    size_t bkp_len = 0;
    const uint8_t *bkp = pt_try_get_cached_backup_main_mach_header_lockfree(&bkp_len);
    if (bkp == NULL || bkp_len < sizeof(struct mach_header_64)) {
        return NO;
    }
    const struct mach_header_64 *bmh = (const struct mach_header_64 *)bkp;
    if (bmh->magic != MH_MAGIC_64 || bmh->sizeofcmds == 0 || bmh->sizeofcmds > (1U << 20)) {
        return NO;
    }
    size_t total = sizeof(struct mach_header_64) + (size_t)bmh->sizeofcmds;
    if (total > bkp_len) {
        return NO;
    }
    size_t off = sizeof(struct mach_header_64);
    for (uint32_t i = 0; i < bmh->ncmds && off + sizeof(struct load_command) <= total; i++) {
        const struct load_command *lc = (const struct load_command *)(bkp + off);
        if (lc->cmdsize < sizeof(struct load_command) || off + lc->cmdsize > total) {
            break;
        }
        if (lc->cmd == LC_CODE_SIGNATURE && lc->cmdsize >= sizeof(struct linkedit_data_command)) {
            const struct linkedit_data_command *cs = (const struct linkedit_data_command *)lc;
            if (cs->datasize > 0U) {
                if (out_dataoff != NULL) {
                    *out_dataoff = cs->dataoff;
                }
                if (out_datasize != NULL) {
                    *out_datasize = cs->datasize;
                }
                return YES;
            }
        }
        off += lc->cmdsize;
    }
    return NO;
}

__attribute__((visibility("hidden")))
BOOL pt_mach_header_64_extract_linkedit_mapped_bounds(const struct mach_header_64 *mh,
                                                      uint64_t *out_fileoff,
                                                      uint64_t *out_mapped_span) {
    if (mh == NULL || mh->magic != MH_MAGIC_64 ||
        mh->sizeofcmds == 0U || mh->sizeofcmds > (1U << 20)) {
        return NO;
    }
    const uint8_t *base = (const uint8_t *)mh;
    size_t total = sizeof(struct mach_header_64) + (size_t)mh->sizeofcmds;
    size_t off = sizeof(struct mach_header_64);
    for (uint32_t i = 0; i < mh->ncmds && off + sizeof(struct load_command) <= total; i++) {
        const struct load_command *lc = (const struct load_command *)(base + off);
        if (lc->cmdsize < sizeof(struct load_command) || off + lc->cmdsize > total) {
            break;
        }
        if (lc->cmd == LC_SEGMENT_64 && lc->cmdsize >= sizeof(struct segment_command_64)) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
            if (strncmp(seg->segname, "__LINKEDIT", 16) == 0) {
                if (seg->vmsize == 0ULL || seg->filesize == 0ULL) {
                    return NO;
                }
                uint64_t page_sz = (vm_page_size > 0) ? (uint64_t)vm_page_size : 16384ULL;
                uint64_t rounded_file = (seg->filesize <= UINT64_MAX - (page_sz - 1ULL))
                    ? ((seg->filesize + (page_sz - 1ULL)) & ~(page_sz - 1ULL))
                    : seg->filesize;
                uint64_t mapped_span = (seg->vmsize < rounded_file) ? seg->vmsize : rounded_file;
                if (mapped_span == 0ULL) {
                    return NO;
                }
                if (out_fileoff != NULL) {
                    *out_fileoff = seg->fileoff;
                }
                if (out_mapped_span != NULL) {
                    *out_mapped_span = mapped_span;
                }
                return YES;
            }
        }
        off += lc->cmdsize;
    }
    return NO;
}

static BOOL pt_can_safely_apply_backup_code_signature(const struct mach_header_64 *mh,
                                                      const struct linkedit_data_command *live_cs,
                                                      uint32_t backup_dataoff,
                                                      uint32_t backup_datasize) {
    if (mh == NULL || live_cs == NULL || backup_datasize == 0U) {
        return NO;
    }
    // Keep dataoff aligned with the live mapped code signature so in-memory readers
    // still land on CSMAGIC_EMBEDDED_SIGNATURE instead of arbitrary __LINKEDIT data.
    if (backup_dataoff != live_cs->dataoff) {
        return NO;
    }
    uint64_t linkedit_fileoff = 0ULL;
    uint64_t linkedit_mapped_span = 0ULL;
    if (!pt_mach_header_64_extract_linkedit_mapped_bounds(mh, &linkedit_fileoff, &linkedit_mapped_span)) {
        return NO;
    }
    if ((uint64_t)backup_dataoff < linkedit_fileoff) {
        return NO;
    }
    uint64_t rel_off = (uint64_t)backup_dataoff - linkedit_fileoff;
    if (rel_off > linkedit_mapped_span ||
        (uint64_t)backup_datasize > linkedit_mapped_span - rel_off) {
        return NO;
    }
    return YES;
}

static BOOL pt_copy_lc_str_from_cmd(const struct load_command *lc,
                                    size_t min_hdr_size,
                                    uint32_t str_offset,
                                    char *out_buf,
                                    size_t out_cap) {
    if (lc->cmdsize < min_hdr_size || str_offset < min_hdr_size || str_offset >= lc->cmdsize) {
        return NO;
    }
    size_t maxn = lc->cmdsize - str_offset;
    size_t slen = strnlen((const char *)lc + str_offset, maxn);
    if (slen >= out_cap) {
        return NO;
    }
    memcpy(out_buf, (const char *)lc + str_offset, slen);
    out_buf[slen] = '\0';
    return YES;
}

static BOOL pt_mach_header_64_needs_shadow(const struct mach_header_64 *mh) {
    if (mh == NULL || mh->magic != MH_MAGIC_64 || (mh->flags & MH_DYLIB_IN_CACHE) != 0) {
        return NO;
    }
    if (mh->sizeofcmds == 0 || mh->sizeofcmds > (1U << 20)) {
        return NO;
    }
    uint32_t backup_cs_dataoff = 0U;
    uint32_t backup_cs_datasize = 0U;
    BOOL has_backup_cs = (mh == (const struct mach_header_64 *)pt_get_main_executable_header())
        ? pt_extract_backup_main_code_signature(&backup_cs_dataoff, &backup_cs_datasize)
        : NO;
    const uint8_t *base = (const uint8_t *)mh;
    size_t total = sizeof(struct mach_header_64) + (size_t)mh->sizeofcmds;
    size_t off = sizeof(struct mach_header_64);
    for (uint32_t i = 0; i < mh->ncmds && off + sizeof(struct load_command) <= total; i++) {
        const struct load_command *lc = (const struct load_command *)(base + off);
        if (lc->cmdsize < sizeof(struct load_command) || off + lc->cmdsize > total) {
            break;
        }
        if (lc->cmd == LC_BUILD_VERSION && lc->cmdsize >= sizeof(struct build_version_command)) {
            const struct build_version_command *bv = (const struct build_version_command *)lc;
            uint32_t clamp = pt_get_compat_version_clamp();
            if (bv->platform == PLATFORM_MACCATALYST || bv->platform == 1U ||
                (clamp != 0 && (bv->minos > clamp || bv->sdk > clamp))) {
                return YES;
            }
        } else if (has_backup_cs &&
                   lc->cmd == LC_CODE_SIGNATURE &&
                   lc->cmdsize >= sizeof(struct linkedit_data_command)) {
            const struct linkedit_data_command *cs = (const struct linkedit_data_command *)lc;
            if ((cs->dataoff != backup_cs_dataoff || cs->datasize != backup_cs_datasize) &&
                pt_can_safely_apply_backup_code_signature(mh, cs, backup_cs_dataoff, backup_cs_datasize)) {
                return YES;
            }
        } else if (lc->cmd == LC_VERSION_MIN_MACOSX) {
            return YES;
        } else if ((lc->cmd == LC_LOAD_DYLIB || lc->cmd == LC_LOAD_WEAK_DYLIB ||
                    lc->cmd == LC_REEXPORT_DYLIB || lc->cmd == LC_LOAD_UPWARD_DYLIB ||
                    lc->cmd == LC_LAZY_LOAD_DYLIB || lc->cmd == LC_ID_DYLIB)) {
            char nbuf[PATH_MAX];
            const struct dylib_command *dc = (const struct dylib_command *)lc;
            if (lc->cmdsize >= sizeof(struct dylib_command) &&
                pt_copy_lc_str_from_cmd(lc, sizeof(struct dylib_command), dc->dylib.name.offset, nbuf, sizeof(nbuf)) &&
                (pt_lc_dylib_name_should_drop(nbuf) || strncmp(nbuf, "/System/iOSSupport/", 19) == 0)) {
                return YES;
            }
        } else if (lc->cmd == LC_RPATH) {
            char pbuf[PATH_MAX];
            const struct rpath_command *rc = (const struct rpath_command *)lc;
            if (lc->cmdsize >= sizeof(struct rpath_command) &&
                pt_copy_lc_str_from_cmd(lc, sizeof(struct rpath_command), rc->path.offset, pbuf, sizeof(pbuf)) &&
                (pt_lc_dylib_name_should_drop(pbuf) || strncmp(pbuf, "/System/iOSSupport", 18) == 0)) {
                return YES;
            }
        }
        off += lc->cmdsize;
    }
    return NO;
}

static BOOL pt_header_has_ios_or_catalyst_build_version(const struct mach_header_64 *mh) {
    const uint8_t *base = (const uint8_t *)mh;
    size_t total = sizeof(struct mach_header_64) + (size_t)mh->sizeofcmds;
    size_t off = sizeof(struct mach_header_64);
    for (uint32_t i = 0; i < mh->ncmds && off + sizeof(struct load_command) <= total; i++) {
        const struct load_command *lc = (const struct load_command *)(base + off);
        if (lc->cmdsize < sizeof(struct load_command) || off + lc->cmdsize > total) {
            break;
        }
        if (lc->cmd == LC_BUILD_VERSION && lc->cmdsize >= sizeof(struct build_version_command)) {
            const struct build_version_command *bv = (const struct build_version_command *)lc;
            if (bv->platform == PLATFORM_IOS || bv->platform == PLATFORM_MACCATALYST) {
                return YES;
            }
        }
        off += lc->cmdsize;
    }
    return NO;
}

__attribute__((visibility("hidden")))
BOOL pt_build_sanitized_mach_header_copy(const struct mach_header_64 *src_mh,
                                         uint8_t *dst_buf,
                                         size_t dst_cap,
                                         size_t *out_sanitized_len) {
    if (src_mh == NULL || dst_buf == NULL || !pt_is_valid_user_pointer(src_mh) ||
        src_mh->magic != MH_MAGIC_64 ||
        src_mh->sizeofcmds == 0 || src_mh->sizeofcmds > (1U << 20)) {
        return NO;
    }
    size_t total = sizeof(struct mach_header_64) + (size_t)src_mh->sizeofcmds;
    if (dst_cap < total) {
        return NO;
    }
    memset(dst_buf, 0, total);

    const uint8_t *src = (const uint8_t *)src_mh;
    struct mach_header_64 new_hdr = *src_mh;
    uint32_t backup_cs_dataoff = 0U;
    uint32_t backup_cs_datasize = 0U;
    BOOL has_backup_cs = (src_mh == (const struct mach_header_64 *)pt_get_main_executable_header())
        ? pt_extract_backup_main_code_signature(&backup_cs_dataoff, &backup_cs_datasize)
        : NO;
    BOOL prefer_ios_or_catalyst = pt_header_has_ios_or_catalyst_build_version(src_mh);
    BOOL emitted_build_version = NO;
    size_t write_off = sizeof(struct mach_header_64);
    uint32_t new_ncmds = 0;
    size_t read_off = sizeof(struct mach_header_64);

    for (uint32_t i = 0; i < src_mh->ncmds && read_off + sizeof(struct load_command) <= total; i++) {
        const struct load_command *lc = (const struct load_command *)(src + read_off);
        if (lc->cmdsize < sizeof(struct load_command) || read_off + lc->cmdsize > total) {
            break;
        }
        uint32_t cmd = lc->cmd;
        uint32_t cmdsize = lc->cmdsize;
        read_off += cmdsize;

        if (has_backup_cs &&
            cmd == LC_CODE_SIGNATURE &&
            cmdsize >= sizeof(struct linkedit_data_command) &&
            pt_can_safely_apply_backup_code_signature(src_mh,
                                                      (const struct linkedit_data_command *)lc,
                                                      backup_cs_dataoff,
                                                      backup_cs_datasize)) {
            if (write_off + cmdsize > total) {
                return NO;
            }
            memcpy(dst_buf + write_off, lc, cmdsize);
            struct linkedit_data_command *out_cs = (struct linkedit_data_command *)(dst_buf + write_off);
            out_cs->dataoff = backup_cs_dataoff;
            out_cs->datasize = backup_cs_datasize;
            write_off += cmdsize;
            new_ncmds++;
            continue;
        }

        if (cmd == LC_BUILD_VERSION && cmdsize >= sizeof(struct build_version_command)) {
            const struct build_version_command *src_bv = (const struct build_version_command *)lc;
            uint32_t plat = src_bv->platform;
            if (plat == 1U || plat == 7U || plat == PLATFORM_MACCATALYST || plat == PLATFORM_IOS) {
                if (prefer_ios_or_catalyst && (plat == 1U || plat == 7U)) {
                    continue;
                }
                if (emitted_build_version) {
                    continue;
                }
                if (write_off + cmdsize > total) {
                    return NO;
                }
                memcpy(dst_buf + write_off, lc, cmdsize);
                struct build_version_command *bv = (struct build_version_command *)(dst_buf + write_off);
                uint32_t orig_plat = bv->platform;
                if (orig_plat != PLATFORM_IOS) {
                    bv->platform = PLATFORM_IOS;
                }
                if (orig_plat == 1U || orig_plat == 7U) {
                    uint32_t eff = pt_packed_effective_ios_version();
                    bv->minos = eff;
                    bv->sdk = eff;
                } else {
                    uint32_t clamp = pt_get_compat_version_clamp();
                    if (clamp != 0) {
                        if (bv->minos > clamp) {
                            bv->minos = clamp;
                        }
                        if (bv->sdk > clamp) {
                            bv->sdk = clamp;
                        }
                    }
                }
                emitted_build_version = YES;
                write_off += cmdsize;
                new_ncmds++;
                continue;
            }
        }
        if (cmd == LC_VERSION_MIN_MACOSX && cmdsize >= sizeof(struct version_min_command)) {
            if (write_off + cmdsize > total) {
                return NO;
            }
            memcpy(dst_buf + write_off, lc, cmdsize);
            struct version_min_command *vmc = (struct version_min_command *)(dst_buf + write_off);
            uint32_t eff = pt_packed_effective_ios_version();
            vmc->cmd = LC_VERSION_MIN_IPHONEOS;
            vmc->version = eff;
            vmc->sdk = eff;
            write_off += cmdsize;
            new_ncmds++;
            continue;
        }
        if (cmd == LC_LOAD_DYLIB || cmd == LC_LOAD_WEAK_DYLIB ||
            cmd == LC_REEXPORT_DYLIB || cmd == LC_LOAD_UPWARD_DYLIB ||
            cmd == LC_LAZY_LOAD_DYLIB || cmd == LC_ID_DYLIB) {
            char nbuf[PATH_MAX];
            if (cmdsize < sizeof(struct dylib_command)) {
                continue;
            }
            const struct dylib_command *dc = (const struct dylib_command *)lc;
            if (!pt_copy_lc_str_from_cmd(lc, sizeof(struct dylib_command), dc->dylib.name.offset, nbuf, sizeof(nbuf))) {
                continue;
            }
            char rewritten[PATH_MAX];
            const char *replacement = NULL;
            if (pt_lc_dylib_name_should_drop(nbuf)) {
                if (cmd != LC_ID_DYLIB) {
                    continue;
                }
                static const char kFallbackIdDylib[] = "/usr/lib/libobjc.A.dylib";
                static const char kTinyIdDylib[] = "/usr/lib/dyld";
                static const char kMicroIdDylib[] = "/a";
                size_t fb_aligned = (sizeof(struct dylib_command) + sizeof(kFallbackIdDylib) + 7U) & ~7ULL;
                size_t tiny_aligned = (sizeof(struct dylib_command) + sizeof(kTinyIdDylib) + 7U) & ~7ULL;
                if (fb_aligned <= (size_t)cmdsize) {
                    replacement = kFallbackIdDylib;
                } else if (tiny_aligned <= (size_t)cmdsize) {
                    replacement = kTinyIdDylib;
                } else {
                    replacement = kMicroIdDylib;
                }
            }
            if (replacement == NULL && strncmp(nbuf, "/System/iOSSupport/usr/lib/swift/libswift", 41) == 0) {
                if (cmd == LC_REEXPORT_DYLIB) {
                    replacement = nbuf + 18;
                } else {
                    snprintf(rewritten, sizeof(rewritten), "@rpath/%s", nbuf + 33);
                    replacement = rewritten;
                }
            } else if (replacement == NULL && strncmp(nbuf, "/System/iOSSupport/", 19) == 0) {
                replacement = nbuf + 18;
            }
            if (replacement != NULL) {
                size_t rlen = strlen(replacement);
                size_t raw_sz = sizeof(struct dylib_command) + rlen + 1U;
                size_t aligned_sz = (raw_sz + 7U) & ~7ULL;
                if ((aligned_sz <= (size_t)cmdsize || cmd == LC_ID_DYLIB) && write_off + aligned_sz <= total) {
                    struct dylib_command ndc = *dc;
                    ndc.cmdsize = (uint32_t)aligned_sz;
                    ndc.dylib.name.offset = (uint32_t)sizeof(struct dylib_command);
                    memcpy(dst_buf + write_off, &ndc, sizeof(ndc));
                    memcpy(dst_buf + write_off + sizeof(ndc), replacement, rlen + 1U);
                    write_off += aligned_sz;
                    new_ncmds++;
                }
                continue;
            }
        }
        if (cmd == LC_RPATH) {
            char pbuf[PATH_MAX];
            if (cmdsize < sizeof(struct rpath_command)) {
                continue;
            }
            const struct rpath_command *rc = (const struct rpath_command *)lc;
            if (!pt_copy_lc_str_from_cmd(lc, sizeof(struct rpath_command), rc->path.offset, pbuf, sizeof(pbuf))) {
                continue;
            }
            if (pt_lc_dylib_name_should_drop(pbuf) ||
                strncmp(pbuf, "/System/iOSSupport", 18) == 0) {
                continue;
            }
        }
        if (write_off + cmdsize > total) {
            return NO;
        }
        memcpy(dst_buf + write_off, lc, cmdsize);
        write_off += cmdsize;
        new_ncmds++;
    }

    new_hdr.ncmds = new_ncmds;
    new_hdr.sizeofcmds = (uint32_t)(write_off - sizeof(struct mach_header_64));
    memcpy(dst_buf, &new_hdr, sizeof(new_hdr));
    if (write_off + sizeof(struct load_command) <= total) {
        size_t remaining = total - write_off;
        size_t max_steps = remaining / sizeof(struct load_command);
        uint32_t dropped = (src_mh->ncmds > new_ncmds) ? (src_mh->ncmds - new_ncmds) : 1U;
        size_t steps = (size_t)dropped;
        if (steps > max_steps) {
            steps = max_steps;
        }
        size_t tail_off = write_off;
        for (size_t s = 0; s < steps; s++) {
            size_t step_size = (s + 1U < steps)
                ? sizeof(struct load_command)
                : (total - tail_off);
            struct load_command tail_sentinel = {
                .cmd = 0U,
                .cmdsize = (uint32_t)step_size,
            };
            memcpy(dst_buf + tail_off, &tail_sentinel, sizeof(tail_sentinel));
            tail_off += step_size;
        }
    }
    if (out_sanitized_len != NULL) {
        *out_sanitized_len = write_off;
    }
    return YES;
}

static const struct mach_header *pt_build_shadow_mach_header_locked(const struct mach_header_64 *src_mh,
                                                                    vm_size_t *out_alloc_size) {
    size_t total = sizeof(struct mach_header_64) + (size_t)src_mh->sizeofcmds;
    vm_size_t page_sz = (vm_page_size > 0) ? (vm_size_t)vm_page_size : 16384U;
    vm_size_t alloc_sz = ((vm_size_t)total + page_sz - 1U) & ~(page_sz - 1U);
    vm_address_t vm_addr = 0;
    if (vm_allocate(mach_task_self(), &vm_addr, alloc_sz, VM_FLAGS_ANYWHERE) != KERN_SUCCESS || vm_addr == 0) {
        return NULL;
    }
    uint8_t *dst = (uint8_t *)(uintptr_t)vm_addr;
    memset(dst, 0, (size_t)alloc_sz);
    if (!pt_build_sanitized_mach_header_copy(src_mh, dst, (size_t)alloc_sz, NULL)) {
        (void)vm_deallocate(mach_task_self(), vm_addr, alloc_sz);
        return NULL;
    }
    (void)vm_protect(mach_task_self(), vm_addr, alloc_sz, FALSE, VM_PROT_READ);
    if (out_alloc_size != NULL) {
        *out_alloc_size = alloc_sz;
    }
    return (const struct mach_header *)dst;
}

__attribute__((visibility("hidden")))
const struct mach_header *pt_maybe_shadow_mach_header(const struct mach_header *real_mh) {
    if (real_mh == NULL || !pt_is_valid_user_pointer((const void *)real_mh)) {
        return real_mh;
    }
    const struct mach_header_64 *mh64 = (const struct mach_header_64 *)real_mh;
    if (mh64->magic == MH_MAGIC_64 && (mh64->flags & MH_DYLIB_IN_CACHE) != 0) {
        return real_mh;
    }
    if (atomic_load_explicit(&s_shadow_mh_count_atomic, memory_order_acquire) > 0) {
        os_unfair_lock_lock(&s_shadow_mh_lock);
        for (uint32_t i = 0; i < s_shadow_mh_count; i++) {
            if (s_shadow_mh_entries[i].real_mh == real_mh ||
                s_shadow_mh_entries[i].shadow_mh == real_mh) {
                const struct mach_header *res = s_shadow_mh_entries[i].shadow_mh;
                os_unfair_lock_unlock(&s_shadow_mh_lock);
                return res;
            }
        }
        os_unfair_lock_unlock(&s_shadow_mh_lock);
    }

    uint64_t cur_tag = 0;
    size_t neg_idx = 0;
    BOOL can_cache_negative = (atomic_load_explicit(&s_pt_loaded, memory_order_acquire) &&
                               atomic_load_explicit(&s_pt_bypass_inited, memory_order_acquire));
    if (can_cache_negative) {
        uint64_t dyld_gen = atomic_load_explicit(&s_dyld_generation, memory_order_acquire);
        uint64_t reg_gen = pt_hidden_registry_generation();
        uint64_t clamp = (uint64_t)pt_get_compat_version_clamp();
        cur_tag = ((dyld_gen << 32) ^ (reg_gen << 12) ^ (clamp << 1)) | 1ULL;
        neg_idx = pt_no_shadow_mh_slot_idx((uintptr_t)real_mh);
        pt_no_shadow_mh_slot_t *slot = &s_no_shadow_mh_cache[neg_idx];
        uint64_t t1 = atomic_load_explicit(&slot->tag, memory_order_acquire);
        if (t1 == cur_tag) {
            uintptr_t m = atomic_load_explicit(&slot->mh, memory_order_acquire);
            atomic_thread_fence(memory_order_acquire);
            uint64_t t2 = atomic_load_explicit(&slot->tag, memory_order_acquire);
            if (t1 == t2 && m == (uintptr_t)real_mh) {
                return real_mh;
            }
        }
    }

    if (!pt_mach_header_64_needs_shadow(mh64)) {
        if (can_cache_negative) {
            pt_no_shadow_mh_slot_t *slot = &s_no_shadow_mh_cache[neg_idx];
            os_unfair_lock_lock(&s_shadow_mh_lock);
            atomic_store_explicit(&slot->tag, 0ULL, memory_order_release);
            atomic_thread_fence(memory_order_release);
            atomic_store_explicit(&slot->mh, (uintptr_t)real_mh, memory_order_release);
            atomic_store_explicit(&slot->tag, cur_tag, memory_order_release);
            os_unfair_lock_unlock(&s_shadow_mh_lock);
        }
        return real_mh;
    }

    os_unfair_lock_lock(&s_shadow_mh_lock);
    for (uint32_t i = 0; i < s_shadow_mh_count; i++) {
        if (s_shadow_mh_entries[i].real_mh == real_mh) {
            const struct mach_header *res = s_shadow_mh_entries[i].shadow_mh;
            os_unfair_lock_unlock(&s_shadow_mh_lock);
            return res;
        }
    }
    const struct mach_header *shadow = real_mh;
    if (s_shadow_mh_count < PT_MAX_SHADOW_MACH_HEADERS) {
        vm_size_t alloc_sz = 0;
        const struct mach_header *built = pt_build_shadow_mach_header_locked(mh64, &alloc_sz);
        if (built != NULL) {
            s_shadow_mh_entries[s_shadow_mh_count++] = (pt_shadow_mach_header_entry_t){
                .real_mh = real_mh,
                .shadow_mh = built,
                .alloc_size = alloc_sz
            };
            atomic_store_explicit(&s_shadow_mh_count_atomic, s_shadow_mh_count, memory_order_release);
            shadow = built;
        }
    }
    os_unfair_lock_unlock(&s_shadow_mh_lock);
    return shadow;
}

__attribute__((visibility("hidden")))
const struct mach_header *pt_uncloak_shadow_mach_header(const struct mach_header *mh) {
    if (mh == NULL || atomic_load_explicit(&s_shadow_mh_count_atomic, memory_order_acquire) == 0) {
        return mh;
    }
    os_unfair_lock_lock(&s_shadow_mh_lock);
    for (uint32_t i = 0; i < s_shadow_mh_count; i++) {
        if (s_shadow_mh_entries[i].shadow_mh == mh) {
            const struct mach_header *real_mh = s_shadow_mh_entries[i].real_mh;
            os_unfair_lock_unlock(&s_shadow_mh_lock);
            return real_mh;
        }
    }
    os_unfair_lock_unlock(&s_shadow_mh_lock);
    return mh;
}

__attribute__((visibility("hidden")))
BOOL pt_is_hidden_vm_region_range(uintptr_t addr, uintptr_t size) {
    if (addr == 0) {
        return NO;
    }
    uintptr_t end = (size > 0 && addr + size > addr) ? (addr + size) : (addr + 1U);
    uintptr_t shm_base = 0;
    uintptr_t shm_size = 0;
    if (pt_telemetry_get_shm_range(&shm_base, &shm_size) && shm_base != 0 && shm_size > 0) {
        uintptr_t shm_end = shm_base + shm_size;
        if (addr < shm_end && end > shm_base) {
            return YES;
        }
    }
    if (pt_synthetic_input_get_shm_range(&shm_base, &shm_size) && shm_base != 0 && shm_size > 0) {
        uintptr_t shm_end = shm_base + shm_size;
        if (addr < shm_end && end > shm_base) {
            return YES;
        }
    }
    if (atomic_load_explicit(&s_shadow_mh_count_atomic, memory_order_acquire) > 0) {
        BOOL locked = pt_other_threads_may_be_suspended()
            ? os_unfair_lock_trylock(&s_shadow_mh_lock)
            : (os_unfair_lock_lock(&s_shadow_mh_lock), YES);
        if (locked) {
            for (uint32_t i = 0; i < s_shadow_mh_count; i++) {
                uintptr_t sbase = (uintptr_t)s_shadow_mh_entries[i].shadow_mh;
                uintptr_t send = sbase + (uintptr_t)s_shadow_mh_entries[i].alloc_size;
                if (addr < send && end > sbase) {
                    os_unfair_lock_unlock(&s_shadow_mh_lock);
                    return YES;
                }
            }
            os_unfair_lock_unlock(&s_shadow_mh_lock);
        } else {
            return YES;
        }
    }

    if (pt_other_threads_may_be_suspended()) {
        return pt_range_overlaps_hidden_playtools_image(addr, (size_t)(end - addr));
    }

    const struct mach_header *mh = dyld_image_header_containing_address((const void *)addr);
    if (mh != NULL && pt_is_hidden_dyld_image_header(mh)) {
        return YES;
    }
    const char *path = dyld_image_path_containing_address((const void *)addr);
    if (path != NULL && pt_should_hide_dyld_image(path)) {
        return YES;
    }
    return NO;
}

static uint8_t *pt_getsectiondata(const struct mach_header_64 *mhp,
                                  const char *segname,
                                  const char *sectname,
                                  unsigned long *size) {
    const struct mach_header_64 *real_mh =
        (const struct mach_header_64 *)pt_uncloak_shadow_mach_header((const struct mach_header *)mhp);
    return getsectiondata(real_mh, segname, sectname, size);
}

static uint8_t *pt_getsegmentdata(const struct mach_header_64 *mhp,
                                  const char *segname,
                                  unsigned long *size) {
    const struct mach_header_64 *real_mh =
        (const struct mach_header_64 *)pt_uncloak_shadow_mach_header((const struct mach_header *)mhp);
    return getsegmentdata(real_mh, segname, size);
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
static char *pt_getsectdatafromheader_64(const struct mach_header_64 *mhp,
                                         const char *segname,
                                         const char *sectname,
                                         uint64_t *size) {
    const struct mach_header_64 *real_mh =
        (const struct mach_header_64 *)pt_uncloak_shadow_mach_header((const struct mach_header *)mhp);
    return getsectdatafromheader_64(real_mh, segname, sectname, size);
}
#pragma clang diagnostic pop

typedef struct {
    uintptr_t start;
    uintptr_t end;
} pt_sanitized_cow_range_t;

static os_unfair_lock s_inplace_mh_lock = OS_UNFAIR_LOCK_INIT;
static const struct mach_header **s_inplace_mh_checked = NULL;
static size_t s_inplace_mh_checked_count = 0;
static size_t s_inplace_mh_checked_cap = 0;
static os_unfair_lock s_sanitized_cow_ranges_lock = OS_UNFAIR_LOCK_INIT;
static pt_sanitized_cow_range_t *s_sanitized_cow_ranges = NULL;
static size_t s_sanitized_cow_range_count = 0;
static size_t s_sanitized_cow_range_cap = 0;
static _Atomic size_t s_sanitized_cow_range_count_atomic = 0;

static void pt_record_sanitized_mach_header_cow_range(uintptr_t start, size_t len) {
    if (start == 0U || len == 0U || start + len <= start) {
        return;
    }
    uintptr_t end = start + (uintptr_t)len;
    os_unfair_lock_lock(&s_sanitized_cow_ranges_lock);
    for (size_t i = 0; i < s_sanitized_cow_range_count; i++) {
        if (s_sanitized_cow_ranges[i].start == start && s_sanitized_cow_ranges[i].end == end) {
            os_unfair_lock_unlock(&s_sanitized_cow_ranges_lock);
            return;
        }
    }
    if (s_sanitized_cow_range_count >= s_sanitized_cow_range_cap && s_sanitized_cow_range_cap < 16384U) {
        size_t new_cap = (s_sanitized_cow_range_cap == 0U) ? 64U : (s_sanitized_cow_range_cap * 2U);
        if (new_cap > 16384U) {
            new_cap = 16384U;
        }
        pt_sanitized_cow_range_t *grown =
            (pt_sanitized_cow_range_t *)realloc(s_sanitized_cow_ranges, new_cap * sizeof(pt_sanitized_cow_range_t));
        if (grown != NULL) {
            s_sanitized_cow_ranges = grown;
            s_sanitized_cow_range_cap = new_cap;
        }
    }
    if (s_sanitized_cow_range_count < s_sanitized_cow_range_cap) {
        s_sanitized_cow_ranges[s_sanitized_cow_range_count++] = (pt_sanitized_cow_range_t){
            .start = start,
            .end = end,
        };
        atomic_store_explicit(&s_sanitized_cow_range_count_atomic,
                              s_sanitized_cow_range_count,
                              memory_order_release);
    }
    os_unfair_lock_unlock(&s_sanitized_cow_ranges_lock);
}

__attribute__((visibility("hidden")))
BOOL pt_is_sanitized_mach_header_cow_range(uintptr_t cur_addr, uintptr_t cur_size) {
    if (cur_addr == 0U ||
        atomic_load_explicit(&s_sanitized_cow_range_count_atomic, memory_order_acquire) == 0U) {
        return NO;
    }
    uintptr_t cur_end = (cur_size > 0U && cur_addr + cur_size > cur_addr) ? (cur_addr + cur_size) : (cur_addr + 1U);
    BOOL hit = NO;
    if (pt_other_threads_may_be_suspended()) {
        if (!os_unfair_lock_trylock(&s_sanitized_cow_ranges_lock)) {
            return NO;
        }
    } else {
        os_unfair_lock_lock(&s_sanitized_cow_ranges_lock);
    }
    for (size_t i = 0; i < s_sanitized_cow_range_count; i++) {
        if (cur_addr < s_sanitized_cow_ranges[i].end && cur_end > s_sanitized_cow_ranges[i].start) {
            hit = YES;
            break;
        }
    }
    os_unfair_lock_unlock(&s_sanitized_cow_ranges_lock);
    return hit;
}

static void pt_try_sanitize_mach_header_page0_impl(const struct mach_header *mh, BOOL allow_early_exec_page);

__attribute__((visibility("hidden"))) void pt_try_sanitize_mach_header_page0_in_place(const struct mach_header *mh) {
    pt_try_sanitize_mach_header_page0_impl(mh, NO);
}

__attribute__((visibility("hidden"))) void pt_sanitize_main_image_header_early(void) {
    if (!pt_is_bypass_enabled()) {
        return;
    }
    uint32_t img_count = _dyld_image_count();
    for (uint32_t i = 0; i < img_count; i++) {
        const struct mach_header *mh = _dyld_get_image_header(i);
        if (mh == NULL || mh->magic != MH_MAGIC_64) {
            continue;
        }
        if ((((const struct mach_header_64 *)mh)->flags & MH_DYLIB_IN_CACHE) != 0U) {
            continue;
        }
        if (pt_is_hidden_dyld_image_header(mh)) {
            continue;
        }
        const char *img = _dyld_get_image_name(i);
        if (img != NULL && pt_should_hide_dyld_image(img)) {
            continue;
        }
        pt_try_sanitize_mach_header_page0_impl(mh, YES);
    }
}

typedef struct {
    const struct mach_header *mh;
    uint8_t state; // 1 = in_progress, 2 = done
} pt_inplace_mh_entry_t;

static pt_inplace_mh_entry_t *s_inplace_mh_entries = NULL;

static int pt_inplace_mh_begin(const struct mach_header *mh) {
    for (;;) {
        os_unfair_lock_lock(&s_inplace_mh_lock);
        ssize_t found = -1;
        for (size_t i = 0; i < s_inplace_mh_checked_count; i++) {
            if (s_inplace_mh_entries[i].mh == mh) {
                found = (ssize_t)i;
                break;
            }
        }
        if (found >= 0) {
            uint8_t st = s_inplace_mh_entries[found].state;
            os_unfair_lock_unlock(&s_inplace_mh_lock);
            if (st == 2U) {
                return 0; // already done
            }
            sched_yield();
            continue;
        }
        if (s_inplace_mh_checked_count >= s_inplace_mh_checked_cap) {
            size_t new_cap = (s_inplace_mh_checked_cap == 0U) ? 64U : (s_inplace_mh_checked_cap * 2U);
            if (new_cap <= 16384U) {
                pt_inplace_mh_entry_t *grown =
                    (pt_inplace_mh_entry_t *)realloc(s_inplace_mh_entries, new_cap * sizeof(pt_inplace_mh_entry_t));
                if (grown != NULL) {
                    s_inplace_mh_entries = grown;
                    s_inplace_mh_checked_cap = new_cap;
                }
            }
        }
        if (s_inplace_mh_checked_count < s_inplace_mh_checked_cap) {
            s_inplace_mh_entries[s_inplace_mh_checked_count++] = (pt_inplace_mh_entry_t){
                .mh = mh,
                .state = 1U,
            };
            os_unfair_lock_unlock(&s_inplace_mh_lock);
            return 1; // claimed
        }
        os_unfair_lock_unlock(&s_inplace_mh_lock);
        return 0;
    }
}

static void pt_inplace_mh_finish(const struct mach_header *mh) {
    os_unfair_lock_lock(&s_inplace_mh_lock);
    for (size_t i = 0; i < s_inplace_mh_checked_count; i++) {
        if (s_inplace_mh_entries[i].mh == mh) {
            s_inplace_mh_entries[i].state = 2U;
            break;
        }
    }
    os_unfair_lock_unlock(&s_inplace_mh_lock);
}

static void pt_try_sanitize_mach_header_page0_impl(const struct mach_header *mh, BOOL allow_early_exec_page) {
    if (mh == NULL || !pt_is_bypass_enabled() || !pt_is_valid_user_pointer((const void *)mh)) {
        return;
    }
    if (mh->magic != MH_MAGIC_64) {
        return;
    }
    const struct mach_header_64 *mh64 = (const struct mach_header_64 *)mh;
    // Never mutate shared-cache images in place.
    if ((mh64->flags & 0x80000000U) != 0U) {
        return;
    }
    if (!allow_early_exec_page && pt_inplace_mh_begin(mh) == 0) {
        return;
    }

    if (pt_is_hidden_dyld_image_header(mh)) {
        if (!allow_early_exec_page) pt_inplace_mh_finish(mh);
        return;
    }
    const char *img = pt_dyld_lookup_image_name_for_mh(mh);
    if (img != NULL && pt_should_hide_dyld_image(img)) {
        if (!allow_early_exec_page) pt_inplace_mh_finish(mh);
        return;
    }
    if (!pt_mach_header_64_needs_shadow(mh64)) {
        if (!allow_early_exec_page) pt_inplace_mh_finish(mh);
        return;
    }
    size_t total = sizeof(struct mach_header_64) + (size_t)mh64->sizeofcmds;
    vm_size_t page_sz = (vm_page_size > 0) ? (vm_size_t)vm_page_size : 16384U;
    size_t page_end = (total + (size_t)page_sz - 1U) & ~((size_t)page_sz - 1U);
    if (page_end == 0U || page_end > (256U * 1024U)) {
        if (!allow_early_exec_page) pt_inplace_mh_finish(mh);
        return;
    }
    // W^X safety guard: only sanitize a header page containing instructions when running
    // single-threaded in early init before guest code begins executing, and only without CS_RUNTIME.
    BOOL has_exec_in_header_pages = NO;
    const uint8_t *lc_ptr = (const uint8_t *)mh64 + sizeof(struct mach_header_64);
    size_t lc_off = 0;
    for (uint32_t i = 0; i < mh64->ncmds && lc_off + sizeof(struct load_command) <= mh64->sizeofcmds; i++) {
        const struct load_command *lc = (const struct load_command *)(lc_ptr + lc_off);
        if (lc->cmdsize < sizeof(struct load_command) || lc_off + lc->cmdsize > mh64->sizeofcmds) {
            if (!allow_early_exec_page) pt_inplace_mh_finish(mh);
            return;
        }
        if (lc->cmd == LC_SEGMENT_64 && lc->cmdsize >= sizeof(struct segment_command_64)) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
            if (strncmp(seg->segname, "__TEXT", 16) == 0 &&
                seg->nsects <= (lc->cmdsize - sizeof(struct segment_command_64)) / sizeof(struct section_64)) {
                const struct section_64 *sects = (const struct section_64 *)(seg + 1);
                for (uint32_t s = 0; s < seg->nsects; s++) {
                    if (sects[s].size == 0) {
                        continue;
                    }
                    BOOL is_exec = ((sects[s].flags & (S_ATTR_PURE_INSTRUCTIONS | S_ATTR_SOME_INSTRUCTIONS)) != 0U ||
                                    strncmp(sects[s].sectname, "__text", 16) == 0 ||
                                    strncmp(sects[s].sectname, "__stubs", 16) == 0 ||
                                    strncmp(sects[s].sectname, "__auth_stubs", 16) == 0);
                    if (is_exec && (size_t)sects[s].offset < page_end) {
                        has_exec_in_header_pages = YES;
                        break;
                    }
                }
            }
        }
        if (has_exec_in_header_pages) {
            break;
        }
        lc_off += lc->cmdsize;
    }

    if (has_exec_in_header_pages) {
        if (!allow_early_exec_page) {
            pt_inplace_mh_finish(mh);
            return;
        }
        uint32_t cs_flags = 0;
        if (csops(getpid(), PT_RUNTIME_CS_OPS_STATUS, &cs_flags, sizeof(cs_flags)) != 0 ||
            (cs_flags & PT_RUNTIME_CS_RUNTIME) != 0U) {
            return;
        }
    }
    if (!allow_early_exec_page) {
        // Never mutate load commands in-place once guest threads may read them concurrently;
        // shadow mach_header copies handle runtime readers safely.
        pt_inplace_mh_finish(mh);
        return;
    }

    uint8_t *scratch = (uint8_t *)calloc(1, total);
    if (scratch == NULL) {
        return;
    }
    size_t san_len = 0;
    if (pt_build_sanitized_mach_header_copy(mh64, scratch, total, &san_len) && san_len <= total) {
        kern_return_t kr = vm_protect(mach_task_self(),
                                      (vm_address_t)(uintptr_t)mh64,
                                      (vm_size_t)page_end,
                                      FALSE,
                                      VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
        if (kr == KERN_SUCCESS) {
            pt_record_sanitized_mach_header_cow_range((uintptr_t)mh64, page_end);
            memcpy((void *)mh64, scratch, total);
            if (has_exec_in_header_pages) {
                sys_icache_invalidate((void *)mh64, page_end);
            }
            kern_return_t restore_kr = vm_protect(mach_task_self(),
                                                  (vm_address_t)(uintptr_t)mh64,
                                                  (vm_size_t)page_end,
                                                  FALSE,
                                                  VM_PROT_READ | VM_PROT_EXECUTE);
            if (restore_kr != KERN_SUCCESS) {
                (void)vm_protect(mach_task_self(),
                                 (vm_address_t)(uintptr_t)mh64,
                                 (vm_size_t)page_end,
                                 FALSE,
                                 VM_PROT_READ);
            }
            (void)pt_inplace_mh_begin(mh);
            pt_inplace_mh_finish(mh);
        }
    }
    free(scratch);
}

static const struct mach_header *pt_dyld_get_image_header(uint32_t image_index) {
    if (pt_is_bypass_enabled() &&
        !pt_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        uint32_t real_idx = 0;
        if (!pt_dyld_virtual_to_real_index(image_index, &real_idx)) {
            return NULL;
        }
        const struct mach_header *mh = _dyld_get_image_header(real_idx);
        if (mh != NULL) {
            pt_try_sanitize_mach_header_page0_in_place(mh);
        }
        return mh;
    }
    return _dyld_get_image_header(image_index);
}

static intptr_t pt_dyld_get_image_vmaddr_slide(uint32_t image_index) {
    if (pt_is_bypass_enabled() &&
        !pt_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        uint32_t real_idx = 0;
        if (!pt_dyld_virtual_to_real_index(image_index, &real_idx)) {
            return 0;
        }
        return _dyld_get_image_vmaddr_slide(real_idx);
    }
    return _dyld_get_image_vmaddr_slide(image_index);
}

#define PT_MAX_APP_DYLD_CALLBACKS 64

typedef void (*pt_dyld_image_callback_t)(const struct mach_header *mh, intptr_t vmaddr_slide);

typedef struct {
    const struct mach_header *mh;
    intptr_t slide;
} pt_visible_dyld_image_t;

typedef struct {
    pt_dyld_image_callback_t func;
    BOOL replaying;
    pt_visible_dyld_image_t *queued;
    size_t queued_count;
    size_t queued_cap;
} pt_app_dyld_listener_t;

static pt_app_dyld_listener_t s_app_dyld_listeners[PT_MAX_APP_DYLD_CALLBACKS];
static uint32_t s_app_dyld_add_callback_count = 0;
static pt_dyld_image_callback_t s_app_dyld_remove_callbacks[PT_MAX_APP_DYLD_CALLBACKS];
static uint32_t s_app_dyld_remove_callback_count = 0;
static const struct mach_header **s_hidden_dyld_headers = NULL;
static size_t s_hidden_dyld_header_count = 0;
static size_t s_hidden_dyld_header_cap = 0;
static pt_visible_dyld_image_t *s_visible_dyld_images = NULL;
static size_t s_visible_dyld_count = 0;
static size_t s_visible_dyld_cap = 0;
static pthread_mutex_t s_app_dyld_mutex = PTHREAD_MUTEX_INITIALIZER;
static pthread_once_t s_dyld_master_once = PTHREAD_ONCE_INIT;
static _Atomic BOOL s_replaying_initial = NO;
static _Atomic uint64_t s_dyld_replay_tid = 0;

static BOOL pt_visible_dyld_list_append(pt_visible_dyld_image_t **list,
                                        size_t *count,
                                        size_t *cap,
                                        const struct mach_header *mh,
                                        intptr_t slide) {
    if (*count >= *cap) {
        size_t new_cap = (*cap == 0) ? 64 : (*cap * 2);
        pt_visible_dyld_image_t *grown =
            (pt_visible_dyld_image_t *)realloc(*list, new_cap * sizeof(pt_visible_dyld_image_t));
        if (grown == NULL) {
            return NO;
        }
        *list = grown;
        *cap = new_cap;
    }
    (*list)[(*count)++] = (pt_visible_dyld_image_t){ .mh = mh, .slide = slide };
    return YES;
}

static BOOL pt_visible_dyld_list_contains(const pt_visible_dyld_image_t *list,
                                          size_t count,
                                          const struct mach_header *mh,
                                          intptr_t slide) {
    for (size_t i = 0; i < count; i++) {
        if (list[i].mh == mh && list[i].slide == slide) {
            return YES;
        }
    }
    return NO;
}

__attribute__((visibility("hidden"))) const char *pt_dyld_lookup_image_name_for_mh(const struct mach_header *mh) {
    if (mh == NULL) {
        return NULL;
    }
    const char *path = dyld_image_path_containing_address((const void *)mh);
    if (path != NULL) {
        return path;
    }
    uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count; i++) {
        if (_dyld_get_image_header(i) == mh) {
            return _dyld_get_image_name(i);
        }
    }
    return NULL;
}

static void pt_master_dyld_add_image_callback(const struct mach_header *mh, intptr_t vmaddr_slide) {
    atomic_fetch_add_explicit(&s_dyld_generation, 1, memory_order_release);
    // Look up image name before taking s_app_dyld_mutex to avoid ABBA lock inversion with dyld.
    const char *name = pt_dyld_lookup_image_name_for_mh(mh);
    BOOL is_hidden = ((name != NULL && pt_should_hide_dyld_image(name)) || pt_is_hidden_dyld_image_header(mh));
    if (!is_hidden && mh != NULL && pt_is_bypass_enabled()) {
        pt_try_sanitize_mach_header_page0_in_place(mh);
    }

    pthread_mutex_lock(&s_app_dyld_mutex);
    if (is_hidden) {
        BOOL found = NO;
        for (size_t i = 0; i < s_hidden_dyld_header_count; i++) {
            if (s_hidden_dyld_headers[i] == mh) {
                found = YES;
                break;
            }
        }
        if (!found) {
            if (s_hidden_dyld_header_count >= s_hidden_dyld_header_cap &&
                s_hidden_dyld_header_cap < 65536U) {
                size_t new_cap = (s_hidden_dyld_header_cap == 0U) ? 256U : (s_hidden_dyld_header_cap * 2U);
                if (new_cap > 65536U) {
                    new_cap = 65536U;
                }
                const struct mach_header **grown =
                    (const struct mach_header **)realloc(s_hidden_dyld_headers,
                                                         new_cap * sizeof(const struct mach_header *));
                if (grown != NULL) {
                    s_hidden_dyld_headers = grown;
                    s_hidden_dyld_header_cap = new_cap;
                }
            }
            if (s_hidden_dyld_header_count < s_hidden_dyld_header_cap) {
                s_hidden_dyld_headers[s_hidden_dyld_header_count++] = mh;
            }
        }
        pthread_mutex_unlock(&s_app_dyld_mutex);
        return;
    }

    BOOL already_visible = NO;
    for (size_t i = 0; i < s_visible_dyld_count; i++) {
        if (s_visible_dyld_images[i].mh == mh) {
            s_visible_dyld_images[i].slide = vmaddr_slide;
            already_visible = YES;
            break;
        }
    }
    if (!already_visible) {
        pt_visible_dyld_list_append(&s_visible_dyld_images,
                                    &s_visible_dyld_count,
                                    &s_visible_dyld_cap,
                                    mh,
                                    vmaddr_slide);
    }

    if (atomic_load_explicit(&s_replaying_initial, memory_order_acquire)) {
        uint64_t tid = 0;
        pthread_threadid_np(NULL, &tid);
        if (tid != 0 && tid == atomic_load_explicit(&s_dyld_replay_tid, memory_order_acquire)) {
            pthread_mutex_unlock(&s_app_dyld_mutex);
            return;
        }
    }

    if (already_visible) {
        pthread_mutex_unlock(&s_app_dyld_mutex);
        return;
    }

    pt_dyld_image_callback_t local_cbs[PT_MAX_APP_DYLD_CALLBACKS];
    uint32_t local_cb_count = 0;
    for (uint32_t j = 0; j < s_app_dyld_add_callback_count; j++) {
        pt_app_dyld_listener_t *l = &s_app_dyld_listeners[j];
        if (l->func == NULL) {
            continue;
        }
        if (l->replaying) {
            pt_visible_dyld_list_append(&l->queued,
                                        &l->queued_count,
                                        &l->queued_cap,
                                        mh,
                                        vmaddr_slide);
        } else if (local_cb_count < PT_MAX_APP_DYLD_CALLBACKS) {
            local_cbs[local_cb_count++] = l->func;
        }
    }
    pthread_mutex_unlock(&s_app_dyld_mutex);
    for (uint32_t j = 0; j < local_cb_count; j++) {
        local_cbs[j](mh, vmaddr_slide);
    }
    if (name != NULL &&
        (strstr(name, "/System/Library/") != NULL ||
         strstr(name, "/System/iOSSupport/") != NULL ||
         strstr(name, "/usr/lib/swift/") != NULL)) {
        ps_notify_compat_image_loaded();
    }
}

static void pt_evict_mach_header_caches_on_unload(const struct mach_header *mh) {
    if (mh == NULL) {
        return;
    }
    vm_address_t dealloc_addrs[PT_MAX_SHADOW_MACH_HEADERS];
    vm_size_t dealloc_sizes[PT_MAX_SHADOW_MACH_HEADERS];
    uint32_t dealloc_count = 0;

    os_unfair_lock_lock(&s_shadow_mh_lock);
    for (uint32_t i = 0; i < s_shadow_mh_count;) {
        if (s_shadow_mh_entries[i].real_mh == mh || s_shadow_mh_entries[i].shadow_mh == mh) {
            if (s_shadow_mh_entries[i].shadow_mh != NULL &&
                s_shadow_mh_entries[i].alloc_size > 0 &&
                dealloc_count < PT_MAX_SHADOW_MACH_HEADERS) {
                dealloc_addrs[dealloc_count] = (vm_address_t)(uintptr_t)s_shadow_mh_entries[i].shadow_mh;
                dealloc_sizes[dealloc_count] = s_shadow_mh_entries[i].alloc_size;
                dealloc_count++;
            }
            s_shadow_mh_entries[i] = s_shadow_mh_entries[--s_shadow_mh_count];
            atomic_store_explicit(&s_shadow_mh_count_atomic, s_shadow_mh_count, memory_order_release);
        } else {
            i++;
        }
    }
    for (size_t i = 0; i < PT_NO_SHADOW_MH_SLOTS; i++) {
        if (atomic_load_explicit(&s_no_shadow_mh_cache[i].mh, memory_order_relaxed) == (uintptr_t)mh) {
            atomic_store_explicit(&s_no_shadow_mh_cache[i].tag, 0ULL, memory_order_release);
            atomic_store_explicit(&s_no_shadow_mh_cache[i].mh, 0U, memory_order_release);
        }
    }
    os_unfair_lock_unlock(&s_shadow_mh_lock);

    for (uint32_t i = 0; i < dealloc_count; i++) {
        (void)vm_deallocate(mach_task_self(), dealloc_addrs[i], dealloc_sizes[i]);
    }

    os_unfair_lock_lock(&s_inplace_mh_lock);
    for (size_t i = 0; i < s_inplace_mh_checked_count;) {
        if (s_inplace_mh_checked[i] == mh) {
            s_inplace_mh_checked[i] = s_inplace_mh_checked[--s_inplace_mh_checked_count];
        } else {
            i++;
        }
    }
    os_unfair_lock_unlock(&s_inplace_mh_lock);

    os_unfair_lock_lock(&s_sanitized_cow_ranges_lock);
    for (size_t i = 0; i < s_sanitized_cow_range_count;) {
        if (s_sanitized_cow_ranges[i].start == (uintptr_t)mh) {
            s_sanitized_cow_ranges[i] = s_sanitized_cow_ranges[--s_sanitized_cow_range_count];
        } else {
            i++;
        }
    }
    atomic_store_explicit(&s_sanitized_cow_range_count_atomic,
                          s_sanitized_cow_range_count,
                          memory_order_release);
    os_unfair_lock_unlock(&s_sanitized_cow_ranges_lock);
}

static void pt_master_dyld_remove_image_callback(const struct mach_header *mh, intptr_t vmaddr_slide) {
    atomic_fetch_add_explicit(&s_dyld_generation, 1, memory_order_release);
    pt_evict_mach_header_caches_on_unload(mh);
    pt_dyld_evict_load_notify_image(mh);
    const char *name = pt_dyld_lookup_image_name_for_mh(mh);
    BOOL is_hidden = ((name != NULL && pt_should_hide_dyld_image(name)) || pt_is_hidden_dyld_image_header(mh));
    pthread_mutex_lock(&s_app_dyld_mutex);
    for (size_t i = 0; i < s_hidden_dyld_header_count; i++) {
        if (s_hidden_dyld_headers[i] == mh) {
            is_hidden = YES;
            s_hidden_dyld_headers[i] = s_hidden_dyld_headers[--s_hidden_dyld_header_count];
            break;
        }
    }
    for (size_t i = 0; i < s_visible_dyld_count; i++) {
        if (s_visible_dyld_images[i].mh == mh) {
            if (i + 1 < s_visible_dyld_count) {
                memmove(&s_visible_dyld_images[i],
                        &s_visible_dyld_images[i + 1],
                        (s_visible_dyld_count - 1 - i) * sizeof(pt_visible_dyld_image_t));
            }
            s_visible_dyld_count--;
            break;
        }
    }
    if (is_hidden) {
        pthread_mutex_unlock(&s_app_dyld_mutex);
        return;
    }
    uint32_t cb_count = s_app_dyld_remove_callback_count;
    pt_dyld_image_callback_t local_cbs[PT_MAX_APP_DYLD_CALLBACKS];
    for (uint32_t j = 0; j < cb_count; j++) {
        local_cbs[j] = s_app_dyld_remove_callbacks[j];
    }
    pthread_mutex_unlock(&s_app_dyld_mutex);
    for (uint32_t j = 0; j < cb_count; j++) {
        if (local_cbs[j] != NULL) {
            local_cbs[j](mh, vmaddr_slide);
        }
    }
}

__attribute__((visibility("hidden"))) _Atomic bool s_dyld_master_callbacks_ready = false;

static void pt_init_dyld_master_callbacks(void) {
    uint64_t tid = 0;
    pthread_threadid_np(NULL, &tid);
    atomic_store_explicit(&s_dyld_replay_tid, tid, memory_order_release);
    atomic_store_explicit(&s_replaying_initial, YES, memory_order_release);
    _dyld_register_func_for_add_image(pt_master_dyld_add_image_callback);
    atomic_store_explicit(&s_replaying_initial, NO, memory_order_release);
    atomic_store_explicit(&s_dyld_replay_tid, 0, memory_order_release);
    _dyld_register_func_for_remove_image(pt_master_dyld_remove_image_callback);
    atomic_fetch_add_explicit(&s_dyld_generation, 1, memory_order_acq_rel);
    atomic_store_explicit(&s_dyld_master_callbacks_ready, true, memory_order_release);
}

__attribute__((visibility("hidden"))) void pt_ensure_dyld_master_callbacks(void) {
    pthread_once(&s_dyld_master_once, pt_init_dyld_master_callbacks);
}

static void pt_dyld_register_func_for_add_image(void (*func)(const struct mach_header *mh, intptr_t vmaddr_slide)) {
    if (func == NULL) {
        return;
    }
    if (!pt_is_bypass_enabled() || pt_is_system_or_playtools_caller((const void *)func)) {
        _dyld_register_func_for_add_image(func);
        return;
    }
    pt_ensure_dyld_master_callbacks();

    pthread_mutex_lock(&s_app_dyld_mutex);
    BOOL has_slot = (s_app_dyld_add_callback_count < PT_MAX_APP_DYLD_CALLBACKS);
    uint32_t slot_idx = 0;
    if (has_slot) {
        slot_idx = s_app_dyld_add_callback_count++;
        s_app_dyld_listeners[slot_idx] = (pt_app_dyld_listener_t){
            .func = func,
            .replaying = YES,
            .queued = NULL,
            .queued_count = 0,
            .queued_cap = 0,
        };
    }
    size_t replay_count = s_visible_dyld_count;
    size_t replay_cap = replay_count;
    pt_visible_dyld_image_t *replay_buf = NULL;
    if (replay_count > 0) {
        replay_buf = (pt_visible_dyld_image_t *)malloc(replay_count * sizeof(pt_visible_dyld_image_t));
        if (replay_buf != NULL) {
            memcpy(replay_buf, s_visible_dyld_images, replay_count * sizeof(pt_visible_dyld_image_t));
        } else {
            replay_count = 0;
            replay_cap = 0;
        }
    }
    pthread_mutex_unlock(&s_app_dyld_mutex);

    for (size_t i = 0; i < replay_count; i++) {
        func(replay_buf[i].mh, replay_buf[i].slide);
    }

    if (has_slot) {
        pthread_mutex_lock(&s_app_dyld_mutex);
        while (s_app_dyld_listeners[slot_idx].queued_count > 0) {
            pt_app_dyld_listener_t *l = &s_app_dyld_listeners[slot_idx];
            pt_visible_dyld_image_t *batch = l->queued;
            size_t n = l->queued_count;
            l->queued = NULL;
            l->queued_count = 0;
            l->queued_cap = 0;
            pthread_mutex_unlock(&s_app_dyld_mutex);

            for (size_t k = 0; k < n; k++) {
                if (!pt_visible_dyld_list_contains(replay_buf, replay_count, batch[k].mh, batch[k].slide)) {
                    func(batch[k].mh, batch[k].slide);
                    pt_visible_dyld_list_append(&replay_buf,
                                                &replay_count,
                                                &replay_cap,
                                                batch[k].mh,
                                                batch[k].slide);
                }
            }
            free(batch);
            pthread_mutex_lock(&s_app_dyld_mutex);
        }
        s_app_dyld_listeners[slot_idx].replaying = NO;
        pthread_mutex_unlock(&s_app_dyld_mutex);
    }

    free(replay_buf);
}

static void pt_dyld_register_func_for_remove_image(void (*func)(const struct mach_header *mh, intptr_t vmaddr_slide)) {
    if (func == NULL) {
        return;
    }
    if (!pt_is_bypass_enabled() || pt_is_system_or_playtools_caller((const void *)func)) {
        _dyld_register_func_for_remove_image(func);
        return;
    }
    pt_ensure_dyld_master_callbacks();
    pthread_mutex_lock(&s_app_dyld_mutex);
    if (s_app_dyld_remove_callback_count < PT_MAX_APP_DYLD_CALLBACKS) {
        s_app_dyld_remove_callbacks[s_app_dyld_remove_callback_count++] = func;
    }
    pthread_mutex_unlock(&s_app_dyld_mutex);
}

extern const char *dyld_image_path_containing_address(const void *addr);
static const char *pt_dyld_image_path_containing_address(const void *addr) {
    const void *caller = __builtin_return_address(0);
    BOOL hide = (pt_is_bypass_enabled() &&
                 !pt_is_in_internal_scope() &&
                 !pt_is_system_or_playtools_caller(caller));
    if (hide) {
        addr = pt_resolve_interposed_target(addr);
        if (pt_is_address_in_playtools(addr)) {
            return NULL;
        }
    }
    const char *path = dyld_image_path_containing_address(addr);
    if (hide) {
        if (path != NULL && pt_should_hide_dyld_image(path)) {
            return NULL;
        }
        const struct mach_header *hdr = dyld_image_header_containing_address(addr);
        if (hdr != NULL && pt_is_hidden_dyld_image_header(hdr)) {
            return NULL;
        }
        if (path != NULL) {
            return pt_sanitize_image_path_for_app(path);
        }
    }
    return path;
}

extern const struct mach_header *dyld_image_header_containing_address(const void *addr);
static const struct mach_header *pt_dyld_image_header_containing_address(const void *addr) {
    const void *caller = __builtin_return_address(0);
    BOOL hide = (pt_is_bypass_enabled() &&
                 !pt_is_in_internal_scope() &&
                 !pt_is_system_or_playtools_caller(caller));
    if (hide) {
        addr = pt_resolve_interposed_target(addr);
        if (pt_is_address_in_playtools(addr)) {
            return NULL;
        }
    }
    const struct mach_header *hdr = dyld_image_header_containing_address(addr);
    if (hdr != NULL && hide) {
        const char *path = dyld_image_path_containing_address(addr);
        if (pt_is_hidden_dyld_image_header(hdr) ||
            (path != NULL && pt_should_hide_dyld_image(path))) {
            return NULL;
        }
        pt_try_sanitize_mach_header_page0_in_place(hdr);
    }
    return hdr;
}

static int pt_dladdr(const void *addr, Dl_info *info) {
    BOOL hide = (pt_is_bypass_enabled() &&
                 !pt_is_effective_system_or_playtools_caller(__builtin_return_address(0)));
    const void *orig_addr = addr;
    if (hide) {
        // Resolve swizzled IMPs and C interpose replacements back to their original
        // system/app target BEFORE any hidden-image check so dladdr agrees with
        // dyld_image_path_containing_address and dyld_image_header_containing_address.
        addr = pt_resolve_interposed_target(addr);
        if (pt_is_address_in_playtools(addr)) {
            if (info != NULL) {
                memset(info, 0, sizeof(*info));
            }
            return 0;
        }
    }
    int ret = dladdr(addr, info);
    if (ret != 0 && info != NULL && hide) {
        if ((info->dli_fname != NULL && pt_should_hide_dyld_image(info->dli_fname)) ||
            (info->dli_fbase != NULL &&
             pt_is_hidden_dyld_image_header((const struct mach_header *)info->dli_fbase))) {
            PT_DEBUG_TRACE("dyld", "cloaked dladdr fname=%s", info->dli_fname ?: "(null)");
            memset(info, 0, sizeof(*info));
            return 0;
        }
        if (info->dli_fname != NULL) {
            info->dli_fname = pt_sanitize_image_path_for_app(info->dli_fname);
        }
        if (info->dli_sname != NULL &&
            (strstr(info->dli_sname, "isiOSAppOnVision") != NULL ||
             strstr(info->dli_sname, "macCatalystVersion") != NULL ||
             (pt_is_compat13_7_active() &&
              (strstr(info->dli_sname, "isiOSAppOnMac") != NULL ||
               strstr(info->dli_sname, "_NSSwiftProcessInfo") != NULL)))) {
            info->dli_sname = NULL;
            info->dli_saddr = NULL;
        } else if (addr != orig_addr &&
                   info->dli_saddr != NULL &&
                   pt_strip_code_ptr(info->dli_saddr) == pt_strip_code_ptr(addr)) {
            const void *stripped_orig = pt_strip_code_ptr(orig_addr);
            if (info->dli_fbase == NULL || (uintptr_t)stripped_orig >= (uintptr_t)info->dli_fbase) {
                info->dli_saddr = (void *)stripped_orig;
            }
        }
    }
    return ret;
}


typedef BOOL (*pt_nsobj_bool_sel_fn)(__unsafe_unretained id, SEL, SEL);
typedef id (*pt_nsobj_id_sel_fn)(__unsafe_unretained id, SEL, SEL);
typedef IMP (*pt_nsobj_imp_sel_fn)(__unsafe_unretained id, SEL, SEL);
typedef BOOL (*pt_nsobj_bool_proto_fn)(__unsafe_unretained id, SEL, __unsafe_unretained Protocol *);

static _Atomic(IMP) s_orig_nsobject_respondsToSelector = NULL;
static _Atomic(IMP) s_orig_nsobject_instancesRespondToSelector = NULL;
static _Atomic(IMP) s_orig_nsobject_methodSignatureForSelector = NULL;
static _Atomic(IMP) s_orig_nsobject_instanceMethodSignatureForSelector = NULL;
static _Atomic(IMP) s_orig_nsobject_methodForSelector = NULL;
static _Atomic(IMP) s_orig_nsobject_instanceMethodForSelector = NULL;
static _Atomic(IMP) s_orig_nsobject_conformsToProtocol_inst = NULL;
static _Atomic(IMP) s_orig_nsobject_conformsToProtocol_cls = NULL;

static BOOL ps_nsobject_conforms_common(__unsafe_unretained id self,
                                        SEL _cmd,
                                        __unsafe_unretained Protocol *proto,
                                        const void *caller,
                                        _Atomic(IMP) *origSlot) {
    if (proto != nil && pt_is_bypass_enabled() &&
        !pt_is_effective_system_or_playtools_caller(caller) &&
        pt_should_hide_objc_protocol(proto, NULL)) {
        return NO;
    }
    IMP orig = atomic_load_explicit(origSlot, memory_order_acquire);
    return orig != NULL ? ((pt_nsobj_bool_proto_fn)orig)(self, _cmd, proto) : NO;
}

static BOOL ps_hook_nsobject_conformsToProtocol_inst(__unsafe_unretained id self, SEL _cmd, __unsafe_unretained Protocol *proto) {
    return ps_nsobject_conforms_common(self, _cmd, proto, __builtin_return_address(0), &s_orig_nsobject_conformsToProtocol_inst);
}

static BOOL ps_hook_nsobject_conformsToProtocol_cls(__unsafe_unretained id self, SEL _cmd, __unsafe_unretained Protocol *proto) {
    return ps_nsobject_conforms_common(self, _cmd, proto, __builtin_return_address(0), &s_orig_nsobject_conformsToProtocol_cls);
}

static inline BOOL ps_should_hide_selector_for_target_class(Class targetCls, SEL aSelector, const void *caller) {
    if (targetCls == Nil ||
        aSelector == NULL ||
        !pt_is_bypass_enabled()) {
        return NO;
    }
    BOOL maybeStaticHidden = pt_is_in_hidden_static_sel_set(aSelector);
    BOOL maybeSwizzledHidden = (!maybeStaticHidden && pt_is_registered_hidden_swizzle_selector(aSelector));
    if (!maybeStaticHidden && !maybeSwizzledHidden) {
        const char *sname = sel_getName(aSelector);
        if (sname == NULL || (sname[0] != 'p' && sname[0] != 'k')) {
            return NO;
        }
        if (!pt_is_hidden_objc_selector_name(sname)) {
            return NO;
        }
    }
    if (maybeStaticHidden) {
        BOOL isMeta = class_isMetaClass(targetCls);
        if (pt_is_hidden_post13_7_method(targetCls, aSelector, isMeta) ||
            pt_is_hidden_macos_only_method(targetCls, aSelector, isMeta)) {
            return !pt_is_effective_system_or_playtools_caller(caller);
        }
    } else if (!class_isMetaClass(targetCls) &&
               pt_is_hidden_macos_only_method(targetCls, aSelector, NO)) {
        return !pt_is_effective_system_or_playtools_caller(caller);
    }
    Method m = class_getInstanceMethod(targetCls, aSelector);
    if (m == NULL || !pt_is_playtools_injected_method(m, aSelector)) {
        return NO;
    }
    return !pt_is_effective_system_or_playtools_caller(caller);
}

static BOOL ps_hook_nsobject_respondsToSelector(__unsafe_unretained id self, SEL _cmd, SEL aSelector) {
    if (!pt_is_valid_user_pointer((const void *)aSelector)) {
        return NO;
    }
    IMP origFn = atomic_load_explicit(&s_orig_nsobject_respondsToSelector, memory_order_acquire);
    BOOL orig = origFn != NULL ? ((pt_nsobj_bool_sel_fn)origFn)(self, _cmd, aSelector) : NO;
    if (orig && ps_should_hide_selector_for_target_class(object_getClass(self), aSelector, __builtin_return_address(0))) {
        return NO;
    }
    return orig;
}

static BOOL ps_hook_nsobject_instancesRespondToSelector(__unsafe_unretained id self, SEL _cmd, SEL aSelector) {
    if (!pt_is_valid_user_pointer((const void *)aSelector)) {
        return NO;
    }
    IMP origFn = atomic_load_explicit(&s_orig_nsobject_instancesRespondToSelector, memory_order_acquire);
    BOOL orig = origFn != NULL ? ((pt_nsobj_bool_sel_fn)origFn)(self, _cmd, aSelector) : NO;
    if (orig && ps_should_hide_selector_for_target_class((__bridge Class)(__bridge const void *)self, aSelector, __builtin_return_address(0))) {
        return NO;
    }
    return orig;
}

static id ps_hook_nsobject_methodSignatureForSelector(__unsafe_unretained id self, SEL _cmd, SEL aSelector) {
    if (!pt_is_valid_user_pointer((const void *)aSelector)) {
        return nil;
    }
    if (ps_should_hide_selector_for_target_class(object_getClass(self), aSelector, __builtin_return_address(0))) {
        return nil;
    }
    IMP origFn = atomic_load_explicit(&s_orig_nsobject_methodSignatureForSelector, memory_order_acquire);
    return origFn != NULL ? ((pt_nsobj_id_sel_fn)origFn)(self, _cmd, aSelector) : nil;
}

static id ps_hook_nsobject_instanceMethodSignatureForSelector(__unsafe_unretained id self, SEL _cmd, SEL aSelector) {
    if (!pt_is_valid_user_pointer((const void *)aSelector)) {
        return nil;
    }
    if (ps_should_hide_selector_for_target_class((__bridge Class)(__bridge const void *)self, aSelector, __builtin_return_address(0))) {
        return nil;
    }
    IMP origFn = atomic_load_explicit(&s_orig_nsobject_instanceMethodSignatureForSelector, memory_order_acquire);
    return origFn != NULL ? ((pt_nsobj_id_sel_fn)origFn)(self, _cmd, aSelector) : nil;
}

static IMP ps_nsobject_method_for_sel_common(__unsafe_unretained id self,
                                             SEL _cmd,
                                             Class cls,
                                             SEL aSelector,
                                             const void *caller,
                                             _Atomic(IMP) *origSlot) {
    if (pt_is_valid_user_pointer((const void *)aSelector) &&
        ps_should_hide_selector_for_target_class(cls, aSelector, caller) &&
        s_nsobject_notFoundIMP != NULL) {
        return s_nsobject_notFoundIMP;
    }
    IMP origFn = atomic_load_explicit(origSlot, memory_order_acquire);
    IMP imp = origFn != NULL ? ((pt_nsobj_imp_sel_fn)origFn)(self, _cmd, aSelector) : s_nsobject_notFoundIMP;
    if (imp != NULL &&
        pt_is_bypass_enabled() &&
        !pt_is_effective_system_or_playtools_caller(caller)) {
        Method m = (cls != Nil && pt_is_valid_user_pointer((const void *)aSelector))
            ? class_getInstanceMethod(cls, aSelector)
            : NULL;
        return pt_resolve_guest_visible_swizzled_imp(m, imp);
    }
    return imp;
}

static IMP ps_hook_nsobject_methodForSelector(__unsafe_unretained id self, SEL _cmd, SEL aSelector) {
    return ps_nsobject_method_for_sel_common(
        self, _cmd, object_getClass(self), aSelector, __builtin_return_address(0), &s_orig_nsobject_methodForSelector);
}

static IMP ps_hook_nsobject_instanceMethodForSelector(__unsafe_unretained id self, SEL _cmd, SEL aSelector) {
    return ps_nsobject_method_for_sel_common(
        self, _cmd, (__bridge Class)(__bridge const void *)self, aSelector, __builtin_return_address(0), &s_orig_nsobject_instanceMethodForSelector);
}

__attribute__((visibility("hidden"))) void ps_install_nsobject_reflection_hooks(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        pt_ensure_internal_hidden_classes_registered();
        pt_refresh_cloak_c0_bitmap_if_needed();
        const void *swiftPICls = pt_orig_objc_lookUpClass("_NSSwiftProcessInfo");
        if (swiftPICls != NULL) {
            atomic_store_explicit(&s_cached_swift_pi_cls_ptr, swiftPICls, memory_order_release);
        }
        const void *nsPICls = pt_orig_objc_lookUpClass("NSProcessInfo");
        if (nsPICls != NULL) {
            atomic_store_explicit(&s_cached_ns_pi_cls_ptr, nsPICls, memory_order_release);
        }
        Class nsObjCls = objc_getClass("NSObject");
        if (nsObjCls == Nil) {
            return;
        }
        Class nsObjMeta = object_getClass((id)nsObjCls);
        s_nsobject_notFoundIMP = [nsObjCls instanceMethodForSelector:sel_registerName("__pt_ps_nonexistent_sel_lookup__")];
        const struct {
            SEL sel;
            BOOL isClassMethod;
            IMP hook;
            _Atomic(IMP) *origSlot;
        } kHooks[] = {
            { @selector(respondsToSelector:), NO, (IMP)ps_hook_nsobject_respondsToSelector, &s_orig_nsobject_respondsToSelector },
            { @selector(instancesRespondToSelector:), YES, (IMP)ps_hook_nsobject_instancesRespondToSelector, &s_orig_nsobject_instancesRespondToSelector },
            { @selector(methodSignatureForSelector:), NO, (IMP)ps_hook_nsobject_methodSignatureForSelector, &s_orig_nsobject_methodSignatureForSelector },
            { @selector(instanceMethodSignatureForSelector:), YES, (IMP)ps_hook_nsobject_instanceMethodSignatureForSelector, &s_orig_nsobject_instanceMethodSignatureForSelector },
            { @selector(methodForSelector:), NO, (IMP)ps_hook_nsobject_methodForSelector, &s_orig_nsobject_methodForSelector },
            { @selector(instanceMethodForSelector:), YES, (IMP)ps_hook_nsobject_instanceMethodForSelector, &s_orig_nsobject_instanceMethodForSelector },
            { @selector(conformsToProtocol:), NO, (IMP)ps_hook_nsobject_conformsToProtocol_inst, &s_orig_nsobject_conformsToProtocol_inst },
            { @selector(conformsToProtocol:), YES, (IMP)ps_hook_nsobject_conformsToProtocol_cls, &s_orig_nsobject_conformsToProtocol_cls },
        };
        for (size_t i = 0; i < sizeof(kHooks) / sizeof(kHooks[0]); i++) {
            Class targetCls = kHooks[i].isClassMethod ? nsObjMeta : nsObjCls;
            if (targetCls == Nil) {
                continue;
            }
            Method m = kHooks[i].isClassMethod
                ? class_getClassMethod(nsObjCls, kHooks[i].sel)
                : class_getInstanceMethod(nsObjCls, kHooks[i].sel);
            if (m == NULL) {
                continue;
            }
            IMP origBefore = method_getImplementation(m);
            IMP hook = kHooks[i].hook;
            if (origBefore != NULL && origBefore != hook && !pt_is_msg_forward_imp(origBefore)) {
                atomic_store_explicit(kHooks[i].origSlot, origBefore, memory_order_release);
                IMP prev = class_replaceMethod(targetCls, kHooks[i].sel, hook, method_getTypeEncoding(m));
                IMP orig = (prev != NULL && prev != hook) ? prev : origBefore;
                if (orig != origBefore) {
                    atomic_store_explicit(kHooks[i].origSlot, orig, memory_order_release);
                }
                pt_register_swizzled_imp((const void *)hook, (const void *)orig);
            }
        }
    });
}

PT_INTERPOSE_WEAK_NAMED(pt_dyld_for_each_objc_class, pt_orig_sym_dyld_for_each_objc_class, "_dyld_for_each_objc_class")
PT_INTERPOSE_WEAK_NAMED(pt_dyld_for_each_objc_protocol, pt_orig_sym_dyld_for_each_objc_protocol, "_dyld_for_each_objc_protocol")
PT_INTERPOSE_WEAK_NAMED(pt_dyld_visit_objc_classes, pt_orig_sym_dyld_visit_objc_classes, "_dyld_visit_objc_classes")
PT_INTERPOSE_WEAK_NAMED(pt_dyld_get_objc_selector, pt_orig_sym_dyld_get_objc_selector, "_dyld_get_objc_selector")

PT_INTERPOSE(pt_objc_getClass, objc_getClass)
PT_INTERPOSE(pt_objc_disposeClassPair, objc_disposeClassPair)
PT_INTERPOSE(pt_objc_lookUpClass, objc_lookUpClass)
PT_INTERPOSE(pt_objc_getMetaClass, objc_getMetaClass)
PT_INTERPOSE(pt_objc_getRequiredClass, objc_getRequiredClass)
PT_INTERPOSE(pt_NSClassFromString, NSClassFromString)
PT_INTERPOSE_NAMED(pt_NSStringFromClass, pt_orig_NSStringFromClass, "NSStringFromClass")
PT_INTERPOSE_NAMED(pt_NSProtocolFromString, pt_orig_NSProtocolFromString, "NSProtocolFromString")
PT_INTERPOSE(pt_objc_copyImageNames, objc_copyImageNames)
PT_INTERPOSE_WEAK_NAMED_FLAGS(pt_objc_copyImageHeaders, pt_orig_objc_copyImageHeaders, "objc_copyImageHeaders", PT_DLSYM_FLAG_HIDE_IN_COMPAT13_7)
PT_INTERPOSE(pt_class_getImageName, class_getImageName)
PT_INTERPOSE(pt_objc_copyClassNamesForImage, objc_copyClassNamesForImage)
PT_INTERPOSE_WEAK_NAMED(pt_objc_copyClassesForImage, pt_orig_objc_copyClassesForImage, "objc_copyClassesForImage")
PT_INTERPOSE_WEAK_NAMED(pt_objc_copyClassNamesForImageHeader, pt_orig_objc_copyClassNamesForImageHeader, "objc_copyClassNamesForImageHeader")
PT_INTERPOSE(pt_objc_copyClassList, objc_copyClassList)
PT_INTERPOSE(pt_objc_getClassList, objc_getClassList)
PT_INTERPOSE_WEAK_NAMED(pt_objc_copyRealizedClassList, pt_orig_objc_copyRealizedClassList, "objc_copyRealizedClassList")
PT_INTERPOSE_WEAK_NAMED_FLAGS(pt_objc_enumerateClasses, pt_orig_objc_enumerateClasses, "objc_enumerateClasses", PT_DLSYM_FLAG_HIDE_IN_COMPAT13_7)
PT_INTERPOSE(pt_class_getInstanceMethod, class_getInstanceMethod)
PT_INTERPOSE(pt_class_getClassMethod, class_getClassMethod)
PT_INTERPOSE(pt_method_getImplementation, method_getImplementation)
PT_INTERPOSE(pt_class_getMethodImplementation, class_getMethodImplementation)
PT_INTERPOSE_WEAK_NAMED(pt_object_getMethodImplementation, pt_orig_object_getMethodImplementation, "object_getMethodImplementation")
PT_INTERPOSE(pt_class_copyMethodList, class_copyMethodList)
PT_INTERPOSE(pt_method_setImplementation, method_setImplementation)
PT_INTERPOSE(pt_class_replaceMethod, class_replaceMethod)
PT_INTERPOSE(pt_method_exchangeImplementations, method_exchangeImplementations)
PT_INTERPOSE(pt_class_copyIvarList, class_copyIvarList)
PT_INTERPOSE(pt_class_getInstanceVariable, class_getInstanceVariable)
PT_INTERPOSE(pt_class_getClassVariable, class_getClassVariable)
PT_INTERPOSE(pt_ivar_getTypeEncoding, ivar_getTypeEncoding)
PT_INTERPOSE(pt_class_respondsToSelector, class_respondsToSelector)
PT_INTERPOSE(pt_class_getProperty, class_getProperty)
PT_INTERPOSE(pt_class_copyPropertyList, class_copyPropertyList)
PT_INTERPOSE(pt_object_getClass, object_getClass)
PT_INTERPOSE(pt_class_getName, class_getName)
PT_INTERPOSE(pt_object_getClassName, object_getClassName)
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
PT_INTERPOSE(pt_NSVersionOfRunTimeLibrary, NSVersionOfRunTimeLibrary)
PT_INTERPOSE(pt_NSVersionOfLinkTimeLibrary, NSVersionOfLinkTimeLibrary)
#pragma clang diagnostic pop
PT_INTERPOSE(pt_objc_getProtocol, objc_getProtocol)
PT_INTERPOSE(pt_objc_copyProtocolList, objc_copyProtocolList)
PT_INTERPOSE(pt_class_copyProtocolList, class_copyProtocolList)
PT_INTERPOSE(pt_class_conformsToProtocol, class_conformsToProtocol)
PT_INTERPOSE(pt_protocol_conformsToProtocol, protocol_conformsToProtocol)
PT_INTERPOSE(pt_protocol_copyPropertyList, protocol_copyPropertyList)
PT_INTERPOSE_WEAK_NAMED(pt_protocol_copyPropertyList2, pt_orig_protocol_copyPropertyList2, "protocol_copyPropertyList2")
PT_INTERPOSE(pt_protocol_getProperty, protocol_getProperty)
PT_INTERPOSE(pt_protocol_getMethodDescription, protocol_getMethodDescription)
PT_INTERPOSE(pt_protocol_copyMethodDescriptionList, protocol_copyMethodDescriptionList)
PT_INTERPOSE(pt_protocol_copyProtocolList, protocol_copyProtocolList)
PT_INTERPOSE(pt_dyld_image_count, _dyld_image_count)
PT_INTERPOSE(pt_dyld_get_image_name, _dyld_get_image_name)
PT_INTERPOSE(pt_dyld_get_image_header, _dyld_get_image_header)
PT_INTERPOSE(pt_dyld_get_image_vmaddr_slide, _dyld_get_image_vmaddr_slide)
PT_INTERPOSE(pt_dyld_register_func_for_add_image, _dyld_register_func_for_add_image)
PT_INTERPOSE(pt_dyld_register_func_for_remove_image, _dyld_register_func_for_remove_image)
PT_INTERPOSE(pt_dyld_image_path_containing_address, dyld_image_path_containing_address)
PT_INTERPOSE(pt_dyld_image_header_containing_address, dyld_image_header_containing_address)
PT_INTERPOSE(pt_getsectiondata, getsectiondata)
PT_INTERPOSE(pt_getsegmentdata, getsegmentdata)
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
PT_INTERPOSE(pt_getsectdatafromheader_64, getsectdatafromheader_64)
#pragma clang diagnostic pop
PT_INTERPOSE(pt_dladdr, dladdr)
