//
//  MediaVolume.m
//  PlayTools
//
//  Created by Undefined on 2025/12/20.
//

#import <AVFoundation/AVFoundation.h>
#import <MediaPlayer/MediaPlayer.h>
#import <PlayTools/PlayTools-Swift.h>
#import <dlfcn.h>
#import <objc/runtime.h>
#import <math.h>
#import <os/lock.h>
#import <stdatomic.h>
#import "../PlayLoader.h"

extern __attribute__((visibility("hidden"))) void pt_register_swizzled_imp(const void *hook_imp, const void *orig_imp);
extern __attribute__((visibility("hidden"))) BOOL pt_is_effective_system_or_playtools_caller(const void *caller);

__attribute__((visibility("hidden")))
@interface MediaVolumeLoader : NSObject
@end

// CoreAudio HAL C ABI definitions (CoreAudio/AudioHardware.h is unavailable under SDKROOT=iphoneos)
typedef uint32_t pt_audio_object_id_t;
typedef struct {
    uint32_t mSelector;
    uint32_t mScope;
    uint32_t mElement;
} pt_audio_object_property_address_t;
typedef void (^pt_audio_property_listener_block_t)(uint32_t inNumberAddresses,
                                                   const pt_audio_object_property_address_t *inAddresses);

typedef Boolean (*pt_ca_has_prop_fn)(pt_audio_object_id_t, const pt_audio_object_property_address_t *);
typedef OSStatus (*pt_ca_get_prop_fn)(pt_audio_object_id_t, const pt_audio_object_property_address_t *,
                                      uint32_t, const void *, uint32_t *, void *);
typedef OSStatus (*pt_ca_add_listener_fn)(pt_audio_object_id_t, const pt_audio_object_property_address_t *,
                                          dispatch_queue_t, pt_audio_property_listener_block_t);
typedef OSStatus (*pt_ca_rem_listener_fn)(pt_audio_object_id_t, const pt_audio_object_property_address_t *,
                                          dispatch_queue_t, pt_audio_property_listener_block_t);

#define PT_CA_SYSTEM_OBJECT         ((pt_audio_object_id_t)1U)
#define PT_CA_SCOPE_GLOBAL          ((uint32_t)'glob')
#define PT_CA_SCOPE_OUTPUT          ((uint32_t)'outp')
#define PT_CA_ELEMENT_MAIN          ((uint32_t)0U)
#define PT_CA_PROP_DEFAULT_OUTPUT   ((uint32_t)'dOut')
#define PT_CA_PROP_VIRTUAL_MAIN_VOL ((uint32_t)'vmvc')
#define PT_CA_PROP_VOLUME_SCALAR    ((uint32_t)'volm')
#define PT_CA_PROP_MUTE             ((uint32_t)'mute')

static _Atomic float s_virtual_volume = 0.5f;
static os_unfair_lock s_media_volume_lock = OS_UNFAIR_LOCK_INIT;
static float s_pending_kvo_volume = 0.5f;
static BOOL s_kvo_pending = NO;
static BOOL s_in_kvo = NO;
static _Thread_local BOOL s_tls_in_volume_kvo = NO;
static _Atomic BOOL s_avAudioHooked = NO;
static _Atomic BOOL s_mpSliderHooked = NO;
static _Atomic BOOL s_mpPlayerHooked = NO;
static _Atomic BOOL s_mpAppPlayerHooked = NO;

static float (*s_orig_av_outputVolume)(id, SEL) = NULL;
static float (*s_orig_slider_value)(id, SEL) = NULL;
static void (*s_orig_slider_setValue)(id, SEL, float) = NULL;
static void (*s_orig_slider_setValueAnimated)(id, SEL, float, BOOL) = NULL;
static float (*s_orig_mp_player_volume)(id, SEL) = NULL;
static void (*s_orig_mp_player_setVolume)(id, SEL, float) = NULL;
static float (*s_orig_mp_app_player_volume)(id, SEL) = NULL;
static void (*s_orig_mp_app_player_setVolume)(id, SEL, float) = NULL;

static pt_ca_has_prop_fn s_ca_has_prop = NULL;
static pt_ca_get_prop_fn s_ca_get_prop = NULL;
static pt_ca_add_listener_fn s_ca_add_listener = NULL;
static pt_ca_rem_listener_fn s_ca_rem_listener = NULL;
static dispatch_queue_t s_ca_vol_queue = nil;
static pt_audio_object_id_t s_ca_bound_device = 0;
static pt_audio_property_listener_block_t s_ca_device_listener_block = nil;

static inline float pt_clamp_virtual_volume(float value) {
    if (!isfinite(value) || value < 0.0f) {
        return 0.0f;
    }
    if (value > 1.0f) {
        return 1.0f;
    }
    return value;
}

static inline BOOL pt_media_should_passthrough(const void *caller) {
    return [PTSafeMode isActive] ||
           !pt_is_bypass_enabled() ||
           pt_is_effective_system_or_playtools_caller(caller);
}

static void pt_drain_kvo_on_main(void) {
    for (;;) {
        os_unfair_lock_lock(&s_media_volume_lock);
        if (!s_kvo_pending || s_in_kvo) {
            os_unfair_lock_unlock(&s_media_volume_lock);
            return;
        }
        float target = s_pending_kvo_volume;
        s_kvo_pending = NO;
        float cur = atomic_load_explicit(&s_virtual_volume, memory_order_relaxed);
        if (fabsf(cur - target) < 1e-6f) {
            os_unfair_lock_unlock(&s_media_volume_lock);
            continue;
        }
        s_in_kvo = YES;
        os_unfair_lock_unlock(&s_media_volume_lock);

        Class avCls = objc_getClass("AVAudioSession");
        AVAudioSession *session = (avCls != Nil) ? [avCls sharedInstance] : nil;
        if (session != nil) {
            s_tls_in_volume_kvo = YES;
            @try {
                [session willChangeValueForKey:@"outputVolume"];
                atomic_store_explicit(&s_virtual_volume, target, memory_order_release);
                [session didChangeValueForKey:@"outputVolume"];
            } @finally {
                s_tls_in_volume_kvo = NO;
            }
        } else {
            atomic_store_explicit(&s_virtual_volume, target, memory_order_release);
        }

        os_unfair_lock_lock(&s_media_volume_lock);
        s_in_kvo = NO;
        BOOL more = s_kvo_pending;
        os_unfair_lock_unlock(&s_media_volume_lock);
        if (!more) {
            return;
        }
    }
}

static void pt_update_virtual_volume(float clamped) {
    os_unfair_lock_lock(&s_media_volume_lock);
    float prev = s_kvo_pending ? s_pending_kvo_volume
                               : atomic_load_explicit(&s_virtual_volume, memory_order_relaxed);
    if (fabsf(prev - clamped) < 1e-6f) {
        os_unfair_lock_unlock(&s_media_volume_lock);
        return;
    }
    s_pending_kvo_volume = clamped;
    s_kvo_pending = YES;
    BOOL canRunDirect = ([NSThread isMainThread] && !s_in_kvo);
    os_unfair_lock_unlock(&s_media_volume_lock);

    if (canRunDirect) {
        pt_drain_kvo_on_main();
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            pt_drain_kvo_on_main();
        });
    }
}

static BOOL pt_ca_read_u32(pt_audio_object_id_t obj, uint32_t sel, uint32_t scope, uint32_t elem, uint32_t *outVal) {
    if (s_ca_has_prop == NULL || s_ca_get_prop == NULL || obj == 0 || outVal == NULL) {
        return NO;
    }
    pt_audio_object_property_address_t addr = { sel, scope, elem };
    if (!s_ca_has_prop(obj, &addr)) {
        return NO;
    }
    uint32_t sz = sizeof(uint32_t);
    return (s_ca_get_prop(obj, &addr, 0, NULL, &sz, outVal) == 0 && sz >= sizeof(uint32_t));
}

static BOOL pt_ca_read_f32(pt_audio_object_id_t obj, uint32_t sel, uint32_t scope, uint32_t elem, float *outVal) {
    if (s_ca_has_prop == NULL || s_ca_get_prop == NULL || obj == 0 || outVal == NULL) {
        return NO;
    }
    pt_audio_object_property_address_t addr = { sel, scope, elem };
    if (!s_ca_has_prop(obj, &addr)) {
        return NO;
    }
    uint32_t sz = sizeof(float);
    return (s_ca_get_prop(obj, &addr, 0, NULL, &sz, outVal) == 0 && sz >= sizeof(float));
}

static BOOL pt_ca_read_default_output_volume(pt_audio_object_id_t *outDev, float *outVol) {
    if (s_ca_get_prop == NULL) {
        return NO;
    }
    pt_audio_object_id_t dev = 0;
    pt_audio_object_property_address_t devAddr = {
        PT_CA_PROP_DEFAULT_OUTPUT, PT_CA_SCOPE_GLOBAL, PT_CA_ELEMENT_MAIN
    };
    uint32_t sz = sizeof(dev);
    if (s_ca_get_prop(PT_CA_SYSTEM_OBJECT, &devAddr, 0, NULL, &sz, &dev) != 0 || dev == 0) {
        return NO;
    }
    if (outDev != NULL) {
        *outDev = dev;
    }
    uint32_t muted = 0;
    if (pt_ca_read_u32(dev, PT_CA_PROP_MUTE, PT_CA_SCOPE_OUTPUT, PT_CA_ELEMENT_MAIN, &muted) && muted != 0) {
        if (outVol != NULL) *outVol = 0.0f;
        return YES;
    }
    float vol = 0.0f;
    if (pt_ca_read_f32(dev, PT_CA_PROP_VIRTUAL_MAIN_VOL, PT_CA_SCOPE_OUTPUT, PT_CA_ELEMENT_MAIN, &vol)) {
        if (outVol != NULL) *outVol = pt_clamp_virtual_volume(vol);
        return YES;
    }
    if (pt_ca_read_f32(dev, PT_CA_PROP_VOLUME_SCALAR, PT_CA_SCOPE_OUTPUT, PT_CA_ELEMENT_MAIN, &vol)) {
        if (outVol != NULL) *outVol = pt_clamp_virtual_volume(vol);
        return YES;
    }
    float ch1 = 0.0f, ch2 = 0.0f;
    BOOL has1 = pt_ca_read_f32(dev, PT_CA_PROP_VOLUME_SCALAR, PT_CA_SCOPE_OUTPUT, 1U, &ch1);
    BOOL has2 = pt_ca_read_f32(dev, PT_CA_PROP_VOLUME_SCALAR, PT_CA_SCOPE_OUTPUT, 2U, &ch2);
    if (has1 && has2) {
        if (outVol != NULL) *outVol = pt_clamp_virtual_volume(0.5f * (ch1 + ch2));
        return YES;
    }
    if (has1 || has2) {
        if (outVol != NULL) *outVol = pt_clamp_virtual_volume(has1 ? ch1 : ch2);
        return YES;
    }
    return NO;
}

static void pt_ca_rebind_device_listeners_locked_queue(void) {
    if (s_ca_add_listener == NULL || s_ca_vol_queue == nil) {
        return;
    }
    pt_audio_object_id_t dev = 0;
    float vol = 0.5f;
    BOOL ok = pt_ca_read_default_output_volume(&dev, &vol);
    if (s_ca_bound_device != 0 && s_ca_bound_device != dev &&
        s_ca_rem_listener != NULL && s_ca_device_listener_block != nil) {
        const pt_audio_object_property_address_t kAddrs[] = {
            { PT_CA_PROP_VIRTUAL_MAIN_VOL, PT_CA_SCOPE_OUTPUT, PT_CA_ELEMENT_MAIN },
            { PT_CA_PROP_VOLUME_SCALAR, PT_CA_SCOPE_OUTPUT, PT_CA_ELEMENT_MAIN },
            { PT_CA_PROP_MUTE, PT_CA_SCOPE_OUTPUT, PT_CA_ELEMENT_MAIN },
        };
        for (size_t i = 0; i < sizeof(kAddrs) / sizeof(kAddrs[0]); i++) {
            s_ca_rem_listener(s_ca_bound_device, &kAddrs[i], s_ca_vol_queue, s_ca_device_listener_block);
        }
        s_ca_bound_device = 0;
    }
    if (dev != 0 && s_ca_bound_device != dev) {
        if (s_ca_device_listener_block == nil) {
            s_ca_device_listener_block = [^(uint32_t n, const pt_audio_object_property_address_t *addrs) {
                (void)n; (void)addrs;
                float newVol = 0.5f;
                if (pt_ca_read_default_output_volume(NULL, &newVol)) {
                    pt_update_virtual_volume(newVol);
                }
            } copy];
        }
        const pt_audio_object_property_address_t kAddrs[] = {
            { PT_CA_PROP_VIRTUAL_MAIN_VOL, PT_CA_SCOPE_OUTPUT, PT_CA_ELEMENT_MAIN },
            { PT_CA_PROP_VOLUME_SCALAR, PT_CA_SCOPE_OUTPUT, PT_CA_ELEMENT_MAIN },
            { PT_CA_PROP_MUTE, PT_CA_SCOPE_OUTPUT, PT_CA_ELEMENT_MAIN },
        };
        for (size_t i = 0; i < sizeof(kAddrs) / sizeof(kAddrs[0]); i++) {
            s_ca_add_listener(dev, &kAddrs[i], s_ca_vol_queue, s_ca_device_listener_block);
        }
        s_ca_bound_device = dev;
    }
    if (ok) {
        pt_update_virtual_volume(vol);
    }
}

static void pt_init_coreaudio_volume_sync_once(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        void *ca = dlopen("/System/Library/Frameworks/CoreAudio.framework/CoreAudio", RTLD_LAZY);
        if (ca == NULL) {
            return;
        }
        s_ca_has_prop = (pt_ca_has_prop_fn)dlsym(ca, "AudioObjectHasProperty");
        s_ca_get_prop = (pt_ca_get_prop_fn)dlsym(ca, "AudioObjectGetPropertyData");
        s_ca_add_listener = (pt_ca_add_listener_fn)dlsym(ca, "AudioObjectAddPropertyListenerBlock");
        s_ca_rem_listener = (pt_ca_rem_listener_fn)dlsym(ca, "AudioObjectRemovePropertyListenerBlock");
        if (s_ca_get_prop == NULL) {
            return;
        }
        float initVol = 0.5f;
        if (pt_ca_read_default_output_volume(NULL, &initVol)) {
            atomic_store_explicit(&s_virtual_volume, initVol, memory_order_release);
            s_pending_kvo_volume = initVol;
        }
        s_ca_vol_queue = dispatch_queue_create("com.playtools.coreaudio.volume", DISPATCH_QUEUE_SERIAL);
        if (s_ca_add_listener != NULL && s_ca_vol_queue != nil) {
            pt_audio_object_property_address_t defaultOutAddr = {
                PT_CA_PROP_DEFAULT_OUTPUT, PT_CA_SCOPE_GLOBAL, PT_CA_ELEMENT_MAIN
            };
            s_ca_add_listener(PT_CA_SYSTEM_OBJECT, &defaultOutAddr, s_ca_vol_queue,
                              ^(uint32_t n, const pt_audio_object_property_address_t *addrs) {
                (void)n; (void)addrs;
                pt_ca_rebind_device_listeners_locked_queue();
            });
            dispatch_async(s_ca_vol_queue, ^{
                pt_ca_rebind_device_listeners_locked_queue();
            });
        }
    });
}

static float pt_media_get_output_volume(id self, SEL _cmd) {
    if (!s_tls_in_volume_kvo &&
        pt_media_should_passthrough(__builtin_return_address(0)) &&
        s_orig_av_outputVolume != NULL) {
        return s_orig_av_outputVolume(self, _cmd);
    }
    return atomic_load_explicit(&s_virtual_volume, memory_order_acquire);
}

static float pt_media_slider_get_value(id self, SEL _cmd) {
    if (pt_media_should_passthrough(__builtin_return_address(0)) && s_orig_slider_value != NULL) {
        return s_orig_slider_value(self, _cmd);
    }
    return atomic_load_explicit(&s_virtual_volume, memory_order_acquire);
}

static void pt_media_slider_set_value(id self, SEL _cmd, float value) {
    if (pt_media_should_passthrough(__builtin_return_address(0))) {
        if (s_orig_slider_setValue != NULL) {
            s_orig_slider_setValue(self, _cmd, value);
        }
        return;
    }
    float clamped = pt_clamp_virtual_volume(value);
    pt_update_virtual_volume(clamped);
    if (s_orig_slider_setValue != NULL) {
        s_orig_slider_setValue(self, _cmd, clamped);
    }
}

static void pt_media_slider_set_value_animated(id self, SEL _cmd, float value, BOOL animated) {
    if (pt_media_should_passthrough(__builtin_return_address(0))) {
        if (s_orig_slider_setValueAnimated != NULL) {
            s_orig_slider_setValueAnimated(self, _cmd, value, animated);
        }
        return;
    }
    float clamped = pt_clamp_virtual_volume(value);
    pt_update_virtual_volume(clamped);
    if (s_orig_slider_setValueAnimated != NULL) {
        s_orig_slider_setValueAnimated(self, _cmd, clamped, animated);
    }
}

static float pt_media_player_get_volume(id self, SEL _cmd) {
    if (pt_media_should_passthrough(__builtin_return_address(0)) && s_orig_mp_player_volume != NULL) {
        return s_orig_mp_player_volume(self, _cmd);
    }
    return atomic_load_explicit(&s_virtual_volume, memory_order_acquire);
}

static void pt_media_player_set_volume(id self, SEL _cmd, float value) {
    if (pt_media_should_passthrough(__builtin_return_address(0))) {
        if (s_orig_mp_player_setVolume != NULL) {
            s_orig_mp_player_setVolume(self, _cmd, value);
        }
        return;
    }
    pt_update_virtual_volume(pt_clamp_virtual_volume(value));
}

static float pt_media_app_player_get_volume(id self, SEL _cmd) {
    if (pt_media_should_passthrough(__builtin_return_address(0)) && s_orig_mp_app_player_volume != NULL) {
        return s_orig_mp_app_player_volume(self, _cmd);
    }
    return atomic_load_explicit(&s_virtual_volume, memory_order_acquire);
}

static void pt_media_app_player_set_volume(id self, SEL _cmd, float value) {
    if (pt_media_should_passthrough(__builtin_return_address(0))) {
        if (s_orig_mp_app_player_setVolume != NULL) {
            s_orig_mp_app_player_setVolume(self, _cmd, value);
        }
        return;
    }
    pt_update_virtual_volume(pt_clamp_virtual_volume(value));
}

static BOOL pt_is_media_volume_hook_imp(IMP imp) {
    return (imp == (IMP)pt_media_get_output_volume ||
            imp == (IMP)pt_media_slider_get_value ||
            imp == (IMP)pt_media_slider_set_value ||
            imp == (IMP)pt_media_slider_set_value_animated ||
            imp == (IMP)pt_media_player_get_volume ||
            imp == (IMP)pt_media_player_set_volume ||
            imp == (IMP)pt_media_app_player_get_volume ||
            imp == (IMP)pt_media_app_player_set_volume);
}

static IMP pt_volume_replace_instance_method(Class cls, SEL origSelector, IMP hookIMP, IMP *outOrigSlot) {
    if (cls == Nil || origSelector == NULL || hookIMP == NULL) {
        return NULL;
    }
    Method originalMethod = class_getInstanceMethod(cls, origSelector);
    if (!originalMethod) {
        return NULL;
    }
    IMP origBefore = method_getImplementation(originalMethod);
    if (origBefore == hookIMP || pt_is_media_volume_hook_imp(origBefore)) {
        return NULL;
    }
    if (outOrigSlot != NULL && *outOrigSlot == NULL) {
        *outOrigSlot = origBefore;
    }
    IMP replaced = class_replaceMethod(cls, origSelector, hookIMP, method_getTypeEncoding(originalMethod));
    IMP actualOrig = replaced ?: origBefore;
    if (actualOrig != NULL) {
        pt_register_swizzled_imp((const void *)hookIMP, (const void *)actualOrig);
        if (outOrigSlot != NULL) {
            *outOrigSlot = actualOrig;
        }
    }
    return actualOrig;
}

static void pt_install_media_volume_hooks_if_loaded(void) {
    pt_init_coreaudio_volume_sync_once();
    os_unfair_lock_lock(&s_media_volume_lock);
    if (!atomic_load_explicit(&s_avAudioHooked, memory_order_relaxed)) {
        Class avCls = objc_getClass("AVAudioSession");
        if (avCls != Nil) {
            (void)pt_volume_replace_instance_method(avCls, @selector(outputVolume), (IMP)pt_media_get_output_volume, (IMP *)&s_orig_av_outputVolume);
            atomic_store_explicit(&s_avAudioHooked, YES, memory_order_release);
        }
    }
    if (!atomic_load_explicit(&s_mpSliderHooked, memory_order_relaxed)) {
        Class sliderCls = objc_getClass("MPVolumeSlider");
        if (sliderCls != Nil) {
            (void)pt_volume_replace_instance_method(sliderCls, @selector(value), (IMP)pt_media_slider_get_value, (IMP *)&s_orig_slider_value);
            (void)pt_volume_replace_instance_method(sliderCls, @selector(setValue:), (IMP)pt_media_slider_set_value, (IMP *)&s_orig_slider_setValue);
            (void)pt_volume_replace_instance_method(sliderCls, @selector(setValue:animated:), (IMP)pt_media_slider_set_value_animated, (IMP *)&s_orig_slider_setValueAnimated);
            atomic_store_explicit(&s_mpSliderHooked, YES, memory_order_release);
        }
    }
    if (!atomic_load_explicit(&s_mpPlayerHooked, memory_order_relaxed)) {
        Class playerCls = objc_getClass("MPMusicPlayerController");
        if (playerCls != Nil) {
            (void)pt_volume_replace_instance_method(playerCls, @selector(volume), (IMP)pt_media_player_get_volume, (IMP *)&s_orig_mp_player_volume);
            (void)pt_volume_replace_instance_method(playerCls, @selector(setVolume:), (IMP)pt_media_player_set_volume, (IMP *)&s_orig_mp_player_setVolume);
            atomic_store_explicit(&s_mpPlayerHooked, YES, memory_order_release);
        }
    }
    if (!atomic_load_explicit(&s_mpAppPlayerHooked, memory_order_relaxed)) {
        Class appPlayerCls = objc_getClass("MPMusicPlayerApplicationController");
        if (appPlayerCls != Nil) {
            (void)pt_volume_replace_instance_method(appPlayerCls, @selector(volume), (IMP)pt_media_app_player_get_volume, (IMP *)&s_orig_mp_app_player_volume);
            (void)pt_volume_replace_instance_method(appPlayerCls, @selector(setVolume:), (IMP)pt_media_app_player_set_volume, (IMP *)&s_orig_mp_app_player_setVolume);
            atomic_store_explicit(&s_mpAppPlayerHooked, YES, memory_order_release);
        }
    }
    os_unfair_lock_unlock(&s_media_volume_lock);
}

@implementation MediaVolumeLoader

+ (void)load {
    pt_ensure_playloader_early_init();
    [PTSafeMode.shared ensureEvaluatedForCurrentProcess];
    if ([PTSafeMode isActive] || !pt_is_bypass_enabled()) {
        return;
    }
    pt_install_media_volume_hooks_if_loaded();
    [[NSNotificationCenter defaultCenter] addObserverForName:NSBundleDidLoadNotification
                                                      object:nil
                                                       queue:nil
                                                  usingBlock:^(NSNotification * _Nonnull note) {
        (void)note;
        if (!atomic_load_explicit(&s_avAudioHooked, memory_order_acquire) ||
            !atomic_load_explicit(&s_mpSliderHooked, memory_order_acquire) ||
            !atomic_load_explicit(&s_mpPlayerHooked, memory_order_acquire) ||
            !atomic_load_explicit(&s_mpAppPlayerHooked, memory_order_acquire)) {
            pt_install_media_volume_hooks_if_loaded();
        }
    }];
}

@end
