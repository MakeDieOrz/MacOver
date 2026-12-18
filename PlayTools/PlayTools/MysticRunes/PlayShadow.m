//
//  PlayShadow.m
//  PlayTools
//

#import "../Subsystems/PSInternal.h"

@protocol PlayShadowExternalSelectors <NSObject>
@optional
+ (void)requestTrackingAuthorizationWithCompletionHandler:(void (^)(NSInteger status))completion;
+ (NSInteger)trackingAuthorizationStatus;
- (BOOL)isAgeRangeRequestAvailable;
@end

static void ps_swizzle_method_impl(Class cls, SEL origSelector, SEL newSelector, BOOL isClassMethod) {
    if (cls == Nil || origSelector == NULL || newSelector == NULL) {
        return;
    }
    Class targetCls = isClassMethod ? object_getClass((id)cls) : cls;
    Method originalMethod = isClassMethod
        ? class_getClassMethod(cls, origSelector)
        : class_getInstanceMethod(cls, origSelector);
    Method swizzledMethod = isClassMethod
        ? class_getClassMethod([PSSwizzleHooks class], newSelector)
        : class_getInstanceMethod([PSSwizzleHooks class], newSelector);
    if (targetCls == Nil || !originalMethod || !swizzledMethod) {
        return;
    }

    const char *origTypes = method_getTypeEncoding(originalMethod);
    const char *swizzledTypes = method_getTypeEncoding(swizzledMethod);
    IMP hookIMP = method_getImplementation(swizzledMethod);
    IMP origIMP = method_getImplementation(originalMethod);
    if (origIMP == NULL || origIMP == hookIMP || pt_is_msg_forward_imp(origIMP)) {
        return;
    }
    class_replaceMethod(targetCls, newSelector, origIMP, origTypes);
    pt_register_hidden_swizzle_selector(newSelector);

    const char *methodTypes = (origTypes != NULL) ? origTypes : swizzledTypes;
    IMP actualOrig = origIMP;
    if (!class_addMethod(targetCls, origSelector, hookIMP, methodTypes)) {
        IMP prevIMP = class_replaceMethod(targetCls, origSelector, hookIMP, methodTypes);
        if (pt_is_msg_forward_imp(prevIMP)) {
            class_replaceMethod(targetCls, origSelector, prevIMP, origTypes);
            return;
        }
        actualOrig = (prevIMP != NULL && prevIMP != hookIMP) ? prevIMP : origIMP;
        if (actualOrig != origIMP) {
            class_replaceMethod(targetCls, newSelector, actualOrig, origTypes);
        }
    }
    pt_register_swizzled_imp((const void *)hookIMP, (const void *)actualOrig);
    pt_register_swizzled_method_backup(
        class_getInstanceMethod(targetCls, origSelector),
        class_getInstanceMethod(targetCls, newSelector),
        hookIMP,
        actualOrig
    );
}

static void ps_replace_method_impl(Class cls, SEL origSelector, SEL newSelector, BOOL isClassMethod) {
    if (cls == Nil || origSelector == NULL || newSelector == NULL) {
        return;
    }
    Class targetCls = isClassMethod ? object_getClass((id)cls) : cls;
    Method originalMethod = isClassMethod
        ? class_getClassMethod(cls, origSelector)
        : class_getInstanceMethod(cls, origSelector);
    Method swizzledMethod = isClassMethod
        ? class_getClassMethod([PSSwizzleHooks class], newSelector)
        : class_getInstanceMethod([PSSwizzleHooks class], newSelector);
    if (targetCls == Nil || !originalMethod || !swizzledMethod) {
        return;
    }
    IMP hookIMP = method_getImplementation(swizzledMethod);
    IMP origIMP = method_getImplementation(originalMethod);
    if (origIMP == NULL || origIMP == hookIMP || pt_is_msg_forward_imp(origIMP)) {
        return;
    }
    const char *origTypes = method_getTypeEncoding(originalMethod);
    IMP prevIMP = class_replaceMethod(targetCls, origSelector, hookIMP, origTypes);
    if (pt_is_msg_forward_imp(prevIMP)) {
        class_replaceMethod(targetCls, origSelector, prevIMP, origTypes);
        return;
    }
    IMP actualOrig = (prevIMP != NULL && prevIMP != hookIMP) ? prevIMP : origIMP;
    pt_register_swizzled_imp((const void *)hookIMP, (const void *)actualOrig);
}

__attribute__((visibility("hidden"))) void ps_swizzle_instance_method(Class cls, SEL origSelector, SEL newSelector) {
    ps_swizzle_method_impl(cls, origSelector, newSelector, NO);
}

__attribute__((visibility("hidden"))) void ps_replace_instance_method(Class cls, SEL origSelector, SEL newSelector) {
    ps_replace_method_impl(cls, origSelector, newSelector, NO);
}

__attribute__((visibility("hidden"))) void ps_swizzle_class_method(Class cls, SEL origSelector, SEL newSelector) {
    ps_swizzle_method_impl(cls, origSelector, newSelector, YES);
}

__attribute__((visibility("hidden"))) void ps_replace_class_method(Class cls, SEL origSelector, SEL newSelector) {
    ps_replace_method_impl(cls, origSelector, newSelector, YES);
}

__attribute__((visibility("hidden"))) void ps_replace_imp_with_backup(Class cls,
                                                                      SEL origSel,
                                                                      IMP hookIMP,
                                                                      IMP *outOrigIMP,
                                                                      BOOL isClassMethod) {
    if (cls == Nil || origSel == NULL || hookIMP == NULL) {
        return;
    }
    Class targetCls = isClassMethod ? object_getClass((id)cls) : cls;
    Method origMethod = isClassMethod
        ? class_getClassMethod(cls, origSel)
        : class_getInstanceMethod(cls, origSel);
    if (targetCls == Nil || origMethod == NULL) {
        return;
    }
    IMP prev = method_getImplementation(origMethod);
    if (prev == NULL || prev == hookIMP || pt_is_msg_forward_imp(prev)) {
        return;
    }
    const char *types = method_getTypeEncoding(origMethod);
    if (outOrigIMP != NULL && __atomic_load_n(outOrigIMP, __ATOMIC_ACQUIRE) == NULL) {
        __atomic_store_n(outOrigIMP, prev, __ATOMIC_RELEASE);
    }
    IMP replaced = class_replaceMethod(targetCls, origSel, hookIMP, types);
    if (pt_is_msg_forward_imp(replaced)) {
        class_replaceMethod(targetCls, origSel, replaced, types);
        return;
    }
    IMP actualOrig = (replaced != NULL && replaced != hookIMP) ? replaced : prev;
    if (outOrigIMP != NULL && actualOrig != prev) {
        __atomic_store_n(outOrigIMP, actualOrig, __ATOMIC_RELEASE);
    }
    pt_register_swizzled_imp((const void *)hookIMP, (const void *)actualOrig);
    char backupName[256];
    const char *origName = sel_getName(origSel);
    if (origName != NULL &&
        snprintf(backupName, sizeof(backupName), "%s%s",
                 isClassMethod ? "__pt_orig_cls_" : "__pt_orig_", origName) < (int)sizeof(backupName)) {
        SEL backupSel = sel_registerName(backupName);
        if (backupSel != NULL) {
            class_replaceMethod(targetCls, backupSel, actualOrig, types);
            pt_register_hidden_swizzle_selector(backupSel);
            pt_register_swizzled_method_backup_with_slot(
                class_getInstanceMethod(targetCls, origSel),
                class_getInstanceMethod(targetCls, backupSel),
                hookIMP,
                actualOrig,
                outOrigIMP
            );
        }
    }
}

__attribute__((visibility("hidden"))) void ps_install_dynamic_hook_groups(ps_dynamic_hook_group_t *groups,
                                                                          size_t groupCount) {
    if (groups == NULL) {
        return;
    }
    for (size_t i = 0; i < groupCount; i++) {
        ps_dynamic_hook_group_t *g = &groups[i];
        if (g->className == NULL ||
            atomic_load_explicit(&g->installed, memory_order_acquire)) {
            continue;
        }
        Class cls = objc_getClass(g->className);
        if (cls == Nil) {
            continue;
        }
        dispatch_once(&g->onceToken, ^{
            for (size_t h = 0; h < g->hiddenClassCount; h++) {
                if (g->hiddenClasses[h] != NULL) {
                    pt_register_hidden_class(g->hiddenClasses[h]);
                }
            }
            for (size_t s = 0; s < g->specCount; s++) {
                const ps_dynamic_hook_spec_t *sp = &g->specs[s];
                if (sp->origSelectorName == NULL || sp->hookSelectorName == NULL) {
                    continue;
                }
                SEL origSel = sel_registerName(sp->origSelectorName);
                SEL hookSel = sel_registerName(sp->hookSelectorName);
                if (sp->flags & PS_HOOK_CLASS) {
                    if (class_getClassMethod(cls, origSel) != NULL) {
                        ps_swizzle_class_method(cls, origSel, hookSel);
                    }
                } else {
                    if ((sp->flags & PS_HOOK_ONLY_IF_OWN_METHOD) &&
                        !ps_class_defines_instance_method(cls, origSel)) {
                        continue;
                    }
                    if (class_getInstanceMethod(cls, origSel) != NULL) {
                        ps_swizzle_instance_method(cls, origSel, hookSel);
                    }
                }
            }
            atomic_store_explicit(&g->installed, true, memory_order_release);
        });
    }
}

@implementation PSSwizzleHooks
@end



typedef struct {
    ps_swizzle_active_frame_t frames[PS_SWIZZLE_MAX_ACTIVE_FRAMES];
    int depth;
} ps_swizzle_active_stack_t;

static _Thread_local ps_swizzle_active_stack_t tls_ps_swizzle_stack = { .depth = 0 };

__attribute__((visibility("hidden"))) BOOL ps_class_defines_instance_method(Class cls, SEL sel);

static inline void ps_push_active_frame(id self,
                                         CFMutableDictionaryRef dict,
                                         Class matchedCls,
                                         BOOL *outPushed) {
    if (matchedCls != Nil && tls_ps_swizzle_stack.depth < PS_SWIZZLE_MAX_ACTIVE_FRAMES) {
        tls_ps_swizzle_stack.frames[tls_ps_swizzle_stack.depth++] = (ps_swizzle_active_frame_t){
            .self_ptr = (__bridge const void *)self,
            .dict = dict,
            .dispatched_cls = matchedCls
        };
        if (outPushed != NULL) {
            *outPushed = YES;
        }
    }
}

static inline void ps_invalidate_imp_inline_cache(ps_imp_inline_cache_t *cache) {
    if (cache == NULL) {
        return;
    }
    uint32_t curSeq = atomic_load_explicit(&cache->seq, memory_order_relaxed);
    uint32_t oddSeq = (curSeq + 1U) | 1U;
    atomic_store_explicit(&cache->seq, oddSeq, memory_order_release);
    atomic_thread_fence(memory_order_seq_cst);
    atomic_store_explicit(&cache->count, 0U, memory_order_relaxed);
    atomic_thread_fence(memory_order_release);
    atomic_store_explicit(&cache->seq, oddSeq + 1U, memory_order_release);
}

__attribute__((visibility("hidden"))) IMP ps_lookup_orig_imp_and_push(os_unfair_lock *lock, CFMutableDictionaryRef dict, id self, BOOL *outPushed) {
    if (outPushed != NULL) {
        *outPushed = NO;
    }
    if (self == nil || dict == NULL) {
        return NULL;
    }
    Class startCls = object_getClass(self);
    if (tls_ps_swizzle_stack.depth > 0) {
        ps_swizzle_active_frame_t *top = &tls_ps_swizzle_stack.frames[tls_ps_swizzle_stack.depth - 1];
        if (top->self_ptr == (__bridge const void *)self && top->dict == dict) {
            startCls = class_getSuperclass(top->dispatched_cls);
        }
    }
    os_unfair_lock_lock(lock);
    IMP origIMP = NULL;
    Class matchedCls = Nil;
    for (Class c = startCls; c != Nil; c = class_getSuperclass(c)) {
        const void *val = CFDictionaryGetValue(dict, (__bridge const void *)c);
        if (val != NULL) {
            origIMP = (IMP)val;
            matchedCls = c;
            break;
        }
    }
    os_unfair_lock_unlock(lock);
    if (origIMP != NULL) {
        ps_push_active_frame(self, dict, matchedCls, outPushed);
    }
    return origIMP;
}

__attribute__((visibility("hidden"))) IMP ps_lookup_orig_imp_cached_and_push(os_unfair_lock *lock,
                                                                         CFMutableDictionaryRef dict,
                                                                         ps_imp_inline_cache_t *cache,
                                                                         id self,
                                                                         BOOL *outPushed) {
    if (outPushed != NULL) {
        *outPushed = NO;
    }
    if (self == nil || dict == NULL) {
        return NULL;
    }
    if (__builtin_expect(tls_ps_swizzle_stack.depth > 0, 0)) {
        ps_swizzle_active_frame_t *top = &tls_ps_swizzle_stack.frames[tls_ps_swizzle_stack.depth - 1];
        if (top->self_ptr == (__bridge const void *)self && top->dict == dict) {
            return ps_lookup_orig_imp_and_push(lock, dict, self, outPushed);
        }
    }
    Class startCls = object_getClass(self);
    if (startCls == Nil) {
        return NULL;
    }
    if (cache != NULL) {
        uint32_t s1 = atomic_load_explicit(&cache->seq, memory_order_acquire);
        if ((s1 & 1U) == 0U && s1 != 0U) {
            uint32_t n = atomic_load_explicit(&cache->count, memory_order_relaxed);
            if (n > PS_IMP_INLINE_CACHE_SLOTS) {
                n = PS_IMP_INLINE_CACHE_SLOTS;
            }
            uintptr_t startClsVal = (uintptr_t)(__bridge const void *)startCls;
            uintptr_t matchedRaw = 0U;
            uintptr_t impRaw = 0U;
            for (uint32_t i = 0; i < n; i++) {
                if (atomic_load_explicit(&cache->slots[i].key_cls, memory_order_relaxed) == startClsVal) {
                    matchedRaw = atomic_load_explicit(&cache->slots[i].matched_cls, memory_order_relaxed);
                    impRaw = atomic_load_explicit(&cache->slots[i].orig_imp, memory_order_relaxed);
                    break;
                }
            }
            atomic_thread_fence(memory_order_acquire);
            uint32_t s2 = atomic_load_explicit(&cache->seq, memory_order_acquire);
            Class cachedMatchedCls = (__bridge Class)(const void *)matchedRaw;
            IMP cachedOrigIMP = (IMP)(const void *)impRaw;
            if (s1 == s2 && cachedOrigIMP != NULL && cachedMatchedCls != Nil) {
                ps_push_active_frame(self, dict, cachedMatchedCls, outPushed);
                return cachedOrigIMP;
            }
        }
    }

    os_unfair_lock_lock(lock);
    IMP origIMP = NULL;
    Class matchedCls = Nil;
    for (Class c = startCls; c != Nil; c = class_getSuperclass(c)) {
        const void *val = CFDictionaryGetValue(dict, (__bridge const void *)c);
        if (val != NULL) {
            origIMP = (IMP)val;
            matchedCls = c;
            break;
        }
    }
    if (origIMP != NULL && matchedCls != Nil && cache != NULL) {
        BOOL alreadyCached = NO;
        uint32_t curCount = atomic_load_explicit(&cache->count, memory_order_relaxed);
        if (curCount > PS_IMP_INLINE_CACHE_SLOTS) {
            curCount = PS_IMP_INLINE_CACHE_SLOTS;
        }
        uintptr_t startClsVal = (uintptr_t)(__bridge const void *)startCls;
        for (uint32_t i = 0; i < curCount; i++) {
            if (atomic_load_explicit(&cache->slots[i].key_cls, memory_order_relaxed) == startClsVal) {
                alreadyCached = YES;
                break;
            }
        }
        if (!alreadyCached && curCount < PS_IMP_INLINE_CACHE_SLOTS) {
            uint32_t curSeq = atomic_load_explicit(&cache->seq, memory_order_relaxed);
            uint32_t oddSeq = (curSeq + 1U) | 1U;
            atomic_store_explicit(&cache->seq, oddSeq, memory_order_release);
            atomic_thread_fence(memory_order_seq_cst);
            atomic_store_explicit(&cache->slots[curCount].key_cls, startClsVal, memory_order_relaxed);
            atomic_store_explicit(&cache->slots[curCount].matched_cls,
                                  (uintptr_t)(__bridge const void *)matchedCls, memory_order_relaxed);
            atomic_store_explicit(&cache->slots[curCount].orig_imp,
                                  (uintptr_t)(const void *)origIMP, memory_order_relaxed);
            atomic_store_explicit(&cache->count, curCount + 1U, memory_order_relaxed);
            atomic_thread_fence(memory_order_release);
            atomic_store_explicit(&cache->seq, oddSeq + 1U, memory_order_release);
        }
    }
    os_unfair_lock_unlock(lock);
    if (origIMP != NULL) {
        ps_push_active_frame(self, dict, matchedCls, outPushed);
    }
    return origIMP;
}

__attribute__((visibility("hidden"))) void ps_pop_orig_imp_frame(BOOL pushed) {
    if (pushed && tls_ps_swizzle_stack.depth > 0) {
        tls_ps_swizzle_stack.depth--;
    }
}

__attribute__((visibility("hidden"))) void ps_replace_class_sel_storing_imp_cached(os_unfair_lock *lock,
                                                                                     CFMutableDictionaryRef *dictPtr,
                                                                                     ps_imp_inline_cache_t *cache,
                                                                                     Class cls,
                                                                                     SEL origSel,
                                                                                     IMP hookIMP) {
    if (cls == Nil || origSel == NULL || hookIMP == NULL) {
        return;
    }
    while (cls != Nil && strncmp(class_getName(cls), "NSKVONotifying_", 15) == 0) {
        cls = class_getSuperclass(cls);
    }
    Class ownerCls = Nil;
    for (Class c = cls; c != Nil; c = class_getSuperclass(c)) {
        if (ps_class_defines_instance_method(c, origSel)) {
            ownerCls = c;
            break;
        }
    }
    if (ownerCls == Nil) {
        return;
    }
    Method origMethod = class_getInstanceMethod(ownerCls, origSel);
    if (origMethod == NULL) {
        return;
    }
    const char *types = method_getTypeEncoding(origMethod);
    IMP registeredOrigIMP = NULL;
    IMP provisionalOrig = NULL;
    os_unfair_lock_lock(lock);
    if (*dictPtr == NULL) {
        *dictPtr = CFDictionaryCreateMutable(kCFAllocatorDefault, 0, NULL, NULL);
    }
    if (*dictPtr != NULL &&
        !CFDictionaryContainsKey(*dictPtr, (__bridge const void *)ownerCls)) {
        IMP currentIMP = method_getImplementation(origMethod);
        if (currentIMP != NULL && currentIMP != hookIMP && !pt_is_msg_forward_imp(currentIMP)) {
            CFDictionarySetValue(*dictPtr, (__bridge const void *)ownerCls, (const void *)currentIMP);
            ps_invalidate_imp_inline_cache(cache);
            provisionalOrig = currentIMP;
        }
    }
    os_unfair_lock_unlock(lock);
    if (provisionalOrig != NULL) {
        IMP prev = class_replaceMethod(ownerCls, origSel, hookIMP, types);
        if (pt_is_msg_forward_imp(prev)) {
            class_replaceMethod(ownerCls, origSel, prev, types);
            os_unfair_lock_lock(lock);
            if (*dictPtr != NULL) {
                CFDictionaryRemoveValue(*dictPtr, (__bridge const void *)ownerCls);
            }
            ps_invalidate_imp_inline_cache(cache);
            os_unfair_lock_unlock(lock);
            return;
        }
        registeredOrigIMP = (prev != NULL && prev != hookIMP) ? prev : provisionalOrig;
        os_unfair_lock_lock(lock);
        if (*dictPtr != NULL && registeredOrigIMP != provisionalOrig) {
            CFDictionarySetValue(*dictPtr, (__bridge const void *)ownerCls, (const void *)registeredOrigIMP);
        }
        ps_invalidate_imp_inline_cache(cache);
        os_unfair_lock_unlock(lock);
    }
    if (registeredOrigIMP != NULL) {
        pt_register_swizzled_imp((const void *)hookIMP, (const void *)registeredOrigIMP);
    }
}

__attribute__((visibility("hidden"))) void ps_swizzle_class_sel_storing_imp_cached(os_unfair_lock *lock,
                                                                                  CFMutableDictionaryRef *dictPtr,
                                                                                  ps_imp_inline_cache_t *cache,
                                                                                  Class cls,
                                                                                  SEL origSel,
                                                                                  SEL hookSel) {
    if (hookSel == NULL) {
        return;
    }
    Method hookMethod = class_getInstanceMethod([PSSwizzleHooks class], hookSel);
    if (hookMethod == NULL) {
        return;
    }
    ps_replace_class_sel_storing_imp_cached(
        lock, dictPtr, cache, cls, origSel, method_getImplementation(hookMethod));
}

__attribute__((visibility("hidden"))) void ps_swizzle_class_sel_storing_imp(os_unfair_lock *lock,
                                             CFMutableDictionaryRef *dictPtr,
                                             Class cls,
                                             SEL origSel,
                                             SEL hookSel) {
    ps_swizzle_class_sel_storing_imp_cached(lock, dictPtr, NULL, cls, origSel, hookSel);
}


__attribute__((visibility("hidden"))) BOOL ps_class_defines_instance_method(Class cls, SEL sel) {
    if (cls == nil || sel == NULL) {
        return NO;
    }
    unsigned int count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    if (methods == NULL) {
        return NO;
    }
    BOOL found = NO;
    for (unsigned int i = 0; i < count; i++) {
        if (method_getName(methods[i]) == sel) {
            found = YES;
            break;
        }
    }
    free(methods);
    return found;
}

@implementation PlayShadowLoader

+ (void) load {
    pt_ensure_playloader_early_init();
    (void)pt_get_main_executable_header();
    (void)pt_get_main_executable_path();
    (void)[PTSafeMode.shared ensureEvaluatedForCurrentProcess];
    if ([PTSafeMode isActive]) {
        pt_disable_reported_ios_override_for_safe_mode();
        pt_disable_app_backups_for_safe_mode();
    } else if (pt_is_bypass_enabled()) {
        (void)pt_get_cached_backup_main_mach_header(NULL);
    }
    [self debugLogger:@"PlayShadow is now loading"];
    ps_install_network_blocker_hooks();
    pt_install_frame_rate_hooks_if_loaded();
    ps_install_custom_input_view_host();
    BOOL safeMode = [PTSafeMode isActive];
    if (!safeMode) {
        ps_install_game_controller_hooks_if_loaded();
        ps_install_bridged_scene_hooks();
        ps_install_framework_compat_hooks_if_loaded();
        pt_compat_mark_hooks_ready();
    }
    BOOL bypassLoaded = (pt_is_bypass_enabled() &&
        ![[NSProcessInfo processInfo].environment[@"DISABLE_PLAYSHADOW_BYPASS"] isEqualToString:@"1"]);
    if (bypassLoaded) {
        [self loadJailbreakBypass];
        [self loadEnvironmentBypass];
    } else if (!safeMode) {
        ps_enable_dynamic_feature_hooks();
        if ([[PlaySettings shared] disableBuiltinMouse]) {
            ps_install_notification_center_hooks();
        }
    }
}

+ (void) loadJailbreakBypass {
    [self debugLogger:@"Jailbreak bypass loading"];

    ps_install_system_jailbreak_bypass_hooks();
}

+ (void) loadEnvironmentBypass {
    ps_load_environment_bypass_hooks();
}

+ (void) debugLogger: (NSString *) message {
    (void)message;
}

@end
