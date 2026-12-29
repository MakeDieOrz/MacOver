//
//  PTSystemSpooferObjC.m
//  PlayTools
//

#import "PSInternal.h"
#import <IOKit/IOKitLib.h>
#import <QuartzCore/QuartzCore.h>
#include <math.h>

@protocol PSExternalSwizzleSelectors <NSObject>
@optional
- (NSString *)platform;
- (NSString *)hwModel;
- (NSInteger)getDeviceType;
+ (BOOL)isJailbroken;
- (BOOL)isJailBreak;
- (BOOL)isJailBroken;
@end

static BOOL ps_should_suppress_notification_for_app(NSNotification *note);
static BOOL ps_is_non_application_bridged_window(UIWindow *win);
static os_unfair_lock s_ps_notif_proxy_lock = OS_UNFAIR_LOCK_INIT;
static const char kPSNotifProxyAssocKey = 0;

__attribute__((visibility("hidden")))
@interface PSNotifFilterProxy : NSObject
@property (nonatomic, weak) id target;
@property (nonatomic, assign) SEL action;
@property (nonatomic, weak) NSNotificationCenter *center;
@property (nonatomic, copy) NSNotificationName filterName;
@property (nonatomic, assign) uintptr_t filterObjectPtr;
@property (nonatomic, assign) BOOL hasFilterObject;
- (void)handleNotification:(NSNotification *)note;
@end

@implementation PSNotifFilterProxy

- (void)handleNotification:(NSNotification *)note {
    if (ps_should_suppress_notification_for_app(note)) {
        return;
    }
    id strongTarget = self.target;
    SEL sel = self.action;
    if (strongTarget != nil && sel != NULL) {
        ((void (*)(id, SEL, NSNotification *))objc_msgSend)(strongTarget, sel, note);
    }
}

- (void)dealloc {
    NSNotificationCenter *c = _center;
    if (c != nil) {
        [c removeObserver:self];
    }
}

@end

@implementation PSSwizzleHooks (PlayShadowSystem)

static inline BOOL ps_is_app_bypass_caller(const void *caller) {
    return pt_is_bypass_enabled() && !ps_is_effective_system_or_playtools_caller(caller);
}

static NSString *ps_cstr_or_default_nsstring(const char *s, NSString *fallback) {
    if (s != NULL && s[0] != '\0') {
        NSString *str = [NSString stringWithUTF8String:s];
        if (str.length > 0) {
            return str;
        }
    }
    return fallback;
}

#define PS_CALL_IN_INTERNAL_SCOPE(needs, expr) \
    ({ \
        BOOL _ps_need_scope = (needs); \
        __typeof__(expr) _ps_scope_res; \
        if (_ps_need_scope) { \
            pt_enter_internal_scope(); \
        } \
        @try { \
            _ps_scope_res = (expr); \
        } @finally { \
            if (_ps_need_scope) { \
                pt_leave_internal_scope(); \
            } \
        } \
        _ps_scope_res; \
    })

#define PS_DEF_BYPASS_GETTER(retType, selName, extraCond, spoofExpr) \
- (retType) selName { \
    if (ps_is_app_bypass_caller(__builtin_return_address(0)) && (extraCond)) { \
        return (spoofExpr); \
    } \
    return [self selName]; \
}

typedef BOOL (*ps_obj_hide_pred_t)(id obj, const void *ctx);

static NSArray *ps_filter_nsarray_lazy(NSArray *orig,
                                       const void *caller,
                                       ps_obj_hide_pred_t shouldHide,
                                       const void *ctx) {
    if (orig == nil || orig.count == 0 || !ps_is_app_bypass_caller(caller)) {
        return orig;
    }
    NSMutableArray *filtered = nil;
    NSUInteger count = orig.count;
    for (NSUInteger i = 0; i < count; i++) {
        id item = orig[i];
        if (shouldHide(item, ctx)) {
            if (filtered == nil) {
                filtered = [NSMutableArray arrayWithCapacity:count - 1];
                for (NSUInteger j = 0; j < i; j++) {
                    [filtered addObject:orig[j]];
                }
            }
        } else if (filtered != nil) {
            [filtered addObject:item];
        }
    }
    return (filtered != nil) ? [filtered copy] : orig;
}

- (NSInteger) pm_hook_deviceType {
    return 1;
}

PS_DEF_BYPASS_GETTER(NSString *, pm_hook_platform, YES,
                     ps_cstr_or_default_nsstring(pt_get_device_model_cstr(), @"iPad13,8"))
PS_DEF_BYPASS_GETTER(NSString *, pm_hook_hwModel, YES,
                     ps_cstr_or_default_nsstring(pt_get_oem_id_cstr(), @"J522AP"))
PS_DEF_BYPASS_GETTER(NSString *, pm_hook_deviceName, YES,
                     ps_is_iphone_device_model() ? @"iPhone" : @"iPad")
PS_DEF_BYPASS_GETTER(NSString *, pm_hook_deviceModel, YES,
                     ps_is_iphone_device_model() ? @"iPhone" : @"iPad")
PS_DEF_BYPASS_GETTER(NSString *, pm_hook_deviceLocalizedModel, YES,
                     ps_is_iphone_device_model() ? @"iPhone" : @"iPad")

__attribute__((visibility("hidden"))) NSUUID * (*s_orig_device_identifierForVendor)(id, SEL) = NULL;

static NSUUID *ps_cached_host_hardware_uuid(void) {
    static NSUUID *s_hostUUID = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"));
        if (service != IO_OBJECT_NULL) {
            CFTypeRef uuidRef = IORegistryEntryCreateCFProperty(service, CFSTR("IOPlatformUUID"), kCFAllocatorDefault, 0);
            if (uuidRef != NULL) {
                if (CFGetTypeID(uuidRef) == CFStringGetTypeID()) {
                    NSString *s = (__bridge NSString *)uuidRef;
                    if (s.length > 0) {
                        s_hostUUID = [[NSUUID alloc] initWithUUIDString:s];
                    }
                }
                CFRelease(uuidRef);
            }
            IOObjectRelease(service);
        }
        if (s_hostUUID == nil) {
            extern int pt_raw_gethostuuid(uuid_t, const struct timespec *) __asm__("_gethostuuid") __attribute__((weak_import));
            uuid_t raw = {0};
            struct timespec ts = {0, 0};
            if (&pt_raw_gethostuuid != NULL && pt_raw_gethostuuid(raw, &ts) == 0) {
                s_hostUUID = [[NSUUID alloc] initWithUUIDBytes:raw];
            }
        }
    });
    return s_hostUUID;
}

static NSUUID *ps_fallback_vendor_uuid(void) {
    static NSUUID *s_fallbackUUID = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier] ?: @"app.makedie.app";
        NSArray<NSString *> *parts = [bundleID componentsSeparatedByString:@"."];
        NSString *vendorKey = (parts.count >= 3)
            ? [[parts subarrayWithRange:NSMakeRange(0, parts.count - 1)] componentsJoinedByString:@"."]
            : bundleID;
        NSUUID *hostUUID = ps_cached_host_hardware_uuid();
        NSString *hostStr = hostUUID ? hostUUID.UUIDString : @"";
        NSString *seed = [NSString stringWithFormat:@"ps-idfv-v2:%@:%@", vendorKey, hostStr];
        NSData *seedData = [seed dataUsingEncoding:NSUTF8StringEncoding];
        uint8_t digest[CC_SHA256_DIGEST_LENGTH];
        CC_SHA256(seedData.bytes, (CC_LONG)seedData.length, digest);
        uuid_t bytes;
        memcpy(bytes, digest, sizeof(uuid_t));
        bytes[6] = (uint8_t)((bytes[6] & 0x0F) | 0x40);
        bytes[8] = (uint8_t)((bytes[8] & 0x3F) | 0x80);
        s_fallbackUUID = [[NSUUID alloc] initWithUUIDBytes:bytes];
    });
    return s_fallbackUUID;
}

__attribute__((visibility("hidden"))) NSUUID *ps_hook_device_identifierForVendor(id self, SEL _cmd) {
    NSUUID * (*origFn)(id, SEL) = __atomic_load_n(&s_orig_device_identifierForVendor, __ATOMIC_ACQUIRE);
    NSUUID *orig = (origFn != NULL) ? origFn(self, _cmd) : nil;
    if (!pt_is_bypass_enabled() ||
        ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return orig;
    }
    if (orig == nil) {
        return ps_fallback_vendor_uuid();
    }
    uuid_t rawBytes;
    [orig getUUIDBytes:rawBytes];
    static const uuid_t kZeroUUID = {0};
    if (memcmp(rawBytes, kZeroUUID, sizeof(uuid_t)) == 0) {
        return ps_fallback_vendor_uuid();
    }
    NSUUID *hostUUID = ps_cached_host_hardware_uuid();
    if (hostUUID != nil && [orig isEqual:hostUUID]) {
        return ps_fallback_vendor_uuid();
    }
    return orig;
}

PS_DEF_BYPASS_GETTER(NSString *, pm_hook_systemName, YES,
                     ps_is_iphone_device_model() ? @"iOS" : @"iPadOS")

- (NSString *) pm_hook_systemVersion {
    if (ps_is_app_bypass_caller(__builtin_return_address(0))) {
        NSString *verStr = ps_cstr_or_default_nsstring(pt_get_spoofed_ios_version_cstr(), nil);
        if (verStr != nil) {
            return verStr;
        }
    }
    return [self pm_hook_systemVersion];
}

PS_DEF_BYPASS_GETTER(UIUserInterfaceIdiom, pm_hook_userInterfaceIdiom, YES,
                     ps_is_iphone_device_model() ? UIUserInterfaceIdiomPhone : UIUserInterfaceIdiomPad)

- (UIUserInterfaceIdiom) pm_hook_traitUserInterfaceIdiom {
    UIUserInterfaceIdiom orig = [self pm_hook_traitUserInterfaceIdiom];
    if (orig == UIUserInterfaceIdiomMac && ps_is_app_bypass_caller(__builtin_return_address(0))) {
        return ps_is_iphone_device_model() ? UIUserInterfaceIdiomPhone : UIUserInterfaceIdiomPad;
    }
    return orig;
}

- (NSString *) pm_hook_traitDescription {
    NSString *desc = [self pm_hook_traitDescription];
    if (desc.length > 0 && ps_is_app_bypass_caller(__builtin_return_address(0))) {
        BOOL isIPhone = ps_is_iphone_device_model();
        static NSRegularExpression *s_macRegex = nil;
        static dispatch_once_t onceToken;
        dispatch_once(&onceToken, ^{
            s_macRegex = [NSRegularExpression
                regularExpressionWithPattern:@"((?:_UITraitName)?UserInterfaceIdiom|\\bidiom)(\\s*[:=]\\s*)Mac\\b"
                                     options:NSRegularExpressionCaseInsensitive
                                       error:nil];
        });
        NSString *target = isIPhone ? @"$1$2Phone" : @"$1$2Pad";
        if (s_macRegex != nil) {
            desc = [s_macRegex stringByReplacingMatchesInString:desc
                                                        options:0
                                                          range:NSMakeRange(0, desc.length)
                                                   withTemplate:target];
        }
    }
    return desc;
}

PS_DEF_BYPASS_GETTER(NSInteger, pm_hook_traitSceneCaptureState, YES, 0)

typedef struct {
    UIUserInterfaceIdiom targetIdiom;
    CGFloat targetScale;
    UIDisplayGamut targetGamut;
    UIUserInterfaceSizeClass targetH;
    UIUserInterfaceSizeClass targetV;
} ps_tc_cache_key_t;

static os_unfair_lock s_ps_tc_cache_lock = OS_UNFAIR_LOCK_INIT;
static UITraitCollection *s_ps_tc_cache_orig[4];
static UITraitCollection *s_ps_tc_cache_result[4];
static ps_tc_cache_key_t s_ps_tc_cache_keys[4];
static NSUInteger s_ps_tc_cache_next = 0;
static _Thread_local int s_ps_tc_perform_depth = 0;

static UITraitCollection *ps_sanitized_environment_trait_collection(UITraitCollection *orig,
                                                                    UIView *optView,
                                                                    UIScreen *optScreen,
                                                                    BOOL preserveOverrides) {
    if (orig == nil) {
        return nil;
    }
    const pt_device_profile_t *p = pt_get_active_device_profile();
    BOOL isIPhone = (p != NULL) ? !p->is_ipad : ps_is_iphone_device_model();
    UIUserInterfaceIdiom origIdiom = orig.userInterfaceIdiom;
    UIUserInterfaceIdiom envIdiom = isIPhone ? UIUserInterfaceIdiomPhone : UIUserInterfaceIdiomPad;
    double ns = pt_get_device_native_scale();
    if (ns <= 0.0) {
        ns = (p != NULL && p->native_scale > 0.0) ? p->native_scale : (isIPhone ? 3.0 : 2.0);
    }
    CGFloat envScale = (CGFloat)ns;
    const char *m = (p != NULL) ? p->model : pt_get_device_model_cstr();
    UIDisplayGamut envGamut = (m != NULL && strcmp(m, "iPad6,7") == 0) ? UIDisplayGamutSRGB : UIDisplayGamutP3;

    UIScreen *scr = optScreen;
    if (scr == nil && optView != nil) {
        scr = optView.window.windowScene.screen;
    }
    CGRect b = CGRectZero;
    if ([optView isKindOfClass:[UIWindow class]] && optView.bounds.size.width > 1.0 && optView.bounds.size.height > 1.0) {
        b = optView.bounds;
    } else if (optView.window != nil && optView.window.bounds.size.width > 1.0 && optView.window.bounds.size.height > 1.0) {
        b = optView.window.bounds;
    } else {
        b = pt_get_effective_screen_bounds_for_spoofer(scr);
    }

    UIUserInterfaceSizeClass envH = UIUserInterfaceSizeClassRegular;
    UIUserInterfaceSizeClass envV = UIUserInterfaceSizeClassRegular;
    if (isIPhone) {
        BOOL isLandscape = (b.size.width > b.size.height && b.size.height > 1.0);
        if (!isLandscape) {
            envH = UIUserInterfaceSizeClassCompact;
            envV = UIUserInterfaceSizeClassRegular;
        } else {
            double nw = (p != NULL && p->native_width > 0) ? (double)p->native_width : (double)pt_get_device_native_width();
            BOOL isPlusMax = (ns > 0.0 && nw > 0.0 && (nw / ns) >= 414.0);
            envH = isPlusMax ? UIUserInterfaceSizeClassRegular : UIUserInterfaceSizeClassCompact;
            envV = UIUserInterfaceSizeClassCompact;
        }
    } else {
        if (orig.horizontalSizeClass != UIUserInterfaceSizeClassUnspecified) {
            envH = orig.horizontalSizeClass;
        }
        if (orig.verticalSizeClass != UIUserInterfaceSizeClassUnspecified) {
            envV = orig.verticalSizeClass;
        }
    }

    UIUserInterfaceIdiom targetIdiom = envIdiom;
    CGFloat targetScale = envScale;
    UIDisplayGamut targetGamut = envGamut;
    UIUserInterfaceSizeClass targetH = envH;
    UIUserInterfaceSizeClass targetV = envV;

    if (preserveOverrides && optView != nil) {
        UIWindow *win = [optView isKindOfClass:[UIWindow class]] ? (UIWindow *)optView : optView.window;
        if (win != nil) {
            __block UITraitCollection *rawWinTrait = nil;
            pt_enter_internal_scope();
            @try {
                rawWinTrait = win.traitCollection;
            } @finally {
                pt_leave_internal_scope();
            }
            if (rawWinTrait != nil) {
                UIUserInterfaceIdiom rawWinIdiom = rawWinTrait.userInterfaceIdiom;
                if (origIdiom != UIUserInterfaceIdiomUnspecified &&
                    origIdiom != UIUserInterfaceIdiomMac &&
                    origIdiom != rawWinIdiom &&
                    !(envIdiom == UIUserInterfaceIdiomPhone &&
                      origIdiom == UIUserInterfaceIdiomPad &&
                      rawWinIdiom == UIUserInterfaceIdiomMac)) {
                    targetIdiom = origIdiom;
                }
                if (orig.displayScale > 0.0 && fabs(orig.displayScale - rawWinTrait.displayScale) >= 0.01) {
                    targetScale = orig.displayScale;
                }
                if (orig.displayGamut != UIDisplayGamutUnspecified && orig.displayGamut != rawWinTrait.displayGamut) {
                    targetGamut = orig.displayGamut;
                }
                if (orig.horizontalSizeClass != UIUserInterfaceSizeClassUnspecified &&
                    orig.horizontalSizeClass != rawWinTrait.horizontalSizeClass) {
                    targetH = orig.horizontalSizeClass;
                }
                if (orig.verticalSizeClass != UIUserInterfaceSizeClassUnspecified &&
                    orig.verticalSizeClass != rawWinTrait.verticalSizeClass) {
                    targetV = orig.verticalSizeClass;
                }
            }
        }
    }

    if (origIdiom == targetIdiom &&
        fabs(orig.displayScale - targetScale) < 0.01 &&
        orig.displayGamut == targetGamut &&
        orig.horizontalSizeClass == targetH &&
        orig.verticalSizeClass == targetV) {
        return orig;
    }

    os_unfair_lock_lock(&s_ps_tc_cache_lock);
    for (NSUInteger i = 0; i < PS_ARRAY_COUNT(s_ps_tc_cache_orig); i++) {
        if (s_ps_tc_cache_orig[i] == orig &&
            s_ps_tc_cache_keys[i].targetIdiom == targetIdiom &&
            fabs(s_ps_tc_cache_keys[i].targetScale - targetScale) < 0.01 &&
            s_ps_tc_cache_keys[i].targetGamut == targetGamut &&
            s_ps_tc_cache_keys[i].targetH == targetH &&
            s_ps_tc_cache_keys[i].targetV == targetV &&
            s_ps_tc_cache_result[i] != nil) {
            UITraitCollection *cached = s_ps_tc_cache_result[i];
            os_unfair_lock_unlock(&s_ps_tc_cache_lock);
            return cached;
        }
    }
    os_unfair_lock_unlock(&s_ps_tc_cache_lock);

    UITraitCollection *res = orig;
    pt_enter_internal_scope();
    @try {
        NSMutableArray<UITraitCollection *> *parts = [NSMutableArray arrayWithObject:orig];
        if (origIdiom != targetIdiom && targetIdiom != UIUserInterfaceIdiomUnspecified) {
            UITraitCollection *t = [UITraitCollection traitCollectionWithUserInterfaceIdiom:targetIdiom];
            if (t != nil) [parts addObject:t];
        }
        if (targetScale > 0.0 && fabs(orig.displayScale - targetScale) >= 0.01) {
            UITraitCollection *t = [UITraitCollection traitCollectionWithDisplayScale:targetScale];
            if (t != nil) [parts addObject:t];
        }
        if (orig.displayGamut != targetGamut && targetGamut != UIDisplayGamutUnspecified) {
            UITraitCollection *t = [UITraitCollection traitCollectionWithDisplayGamut:targetGamut];
            if (t != nil) [parts addObject:t];
        }
        if (orig.horizontalSizeClass != targetH && targetH != UIUserInterfaceSizeClassUnspecified) {
            UITraitCollection *t = [UITraitCollection traitCollectionWithHorizontalSizeClass:targetH];
            if (t != nil) [parts addObject:t];
        }
        if (orig.verticalSizeClass != targetV && targetV != UIUserInterfaceSizeClassUnspecified) {
            UITraitCollection *t = [UITraitCollection traitCollectionWithVerticalSizeClass:targetV];
            if (t != nil) [parts addObject:t];
        }
        if (parts.count > 1) {
            UITraitCollection *merged = [UITraitCollection traitCollectionWithTraitsFromCollections:parts];
            if (merged != nil) {
                res = merged;
            }
        }
    } @finally {
        pt_leave_internal_scope();
    }

    os_unfair_lock_lock(&s_ps_tc_cache_lock);
    NSUInteger slot = s_ps_tc_cache_next % PS_ARRAY_COUNT(s_ps_tc_cache_orig);
    s_ps_tc_cache_next++;
    UITraitCollection *evictedOrig = s_ps_tc_cache_orig[slot];
    UITraitCollection *evictedRes = s_ps_tc_cache_result[slot];
    s_ps_tc_cache_orig[slot] = orig;
    s_ps_tc_cache_result[slot] = res;
    s_ps_tc_cache_keys[slot] = (ps_tc_cache_key_t){
        .targetIdiom = targetIdiom,
        .targetScale = targetScale,
        .targetGamut = targetGamut,
        .targetH = targetH,
        .targetV = targetV,
    };
    os_unfair_lock_unlock(&s_ps_tc_cache_lock);
    (void)evictedOrig;
    (void)evictedRes;
    return res;
}

- (UITraitCollection *) pm_ps_screen_traitCollection {
    UITraitCollection *orig = [self pm_ps_screen_traitCollection];
    if (ps_is_app_bypass_caller(__builtin_return_address(0))) {
        return ps_sanitized_environment_trait_collection(orig, nil, (UIScreen *)self, NO);
    }
    return orig;
}

- (UITraitCollection *) pm_ps_window_traitCollection {
    UITraitCollection *orig = [self pm_ps_window_traitCollection];
    if (ps_is_app_bypass_caller(__builtin_return_address(0)) &&
        !ps_is_internal_playtools_window((UIWindow *)self)) {
        UIWindow *win = (UIWindow *)self;
        return ps_sanitized_environment_trait_collection(orig, win, win.windowScene.screen, NO);
    }
    return orig;
}

- (UITraitCollection *) pm_ps_scene_traitCollection {
    UITraitCollection *orig = [self pm_ps_scene_traitCollection];
    if (ps_is_app_bypass_caller(__builtin_return_address(0))) {
        UIScreen *scr = [self isKindOfClass:[UIWindowScene class]] ? ((UIWindowScene *)self).screen : nil;
        return ps_sanitized_environment_trait_collection(orig, nil, scr, NO);
    }
    return orig;
}

- (UITraitCollection *) pm_ps_view_traitCollection {
    UITraitCollection *orig = [self pm_ps_view_traitCollection];
    if (ps_is_app_bypass_caller(__builtin_return_address(0)) &&
        !ps_is_internal_playtools_view((UIView *)self)) {
        return ps_sanitized_environment_trait_collection(orig, (UIView *)self, nil, YES);
    }
    return orig;
}

- (UITraitCollection *) pm_ps_vc_traitCollection {
    UITraitCollection *orig = [self pm_ps_vc_traitCollection];
    if (ps_is_app_bypass_caller(__builtin_return_address(0))) {
        UIView *viewIfLoaded = ((UIViewController *)self).viewIfLoaded;
        if (viewIfLoaded == nil || !ps_is_internal_playtools_view(viewIfLoaded)) {
            return ps_sanitized_environment_trait_collection(orig, viewIfLoaded, nil, YES);
        }
    }
    return orig;
}

- (UITraitCollection *) pm_ps_pc_traitCollection {
    UITraitCollection *orig = [self pm_ps_pc_traitCollection];
    if (ps_is_app_bypass_caller(__builtin_return_address(0))) {
        UIViewController *pvc = ((UIPresentationController *)self).presentedViewController;
        UIView *v = (pvc != nil) ? pvc.viewIfLoaded : nil;
        UIWindow *w = (v != nil) ? v.window : nil;
        return ps_sanitized_environment_trait_collection(orig, v ?: w, w.windowScene.screen, YES);
    }
    return orig;
}

+ (UITraitCollection *) pm_ps_tc_currentTraitCollection {
    UITraitCollection *orig = [self pm_ps_tc_currentTraitCollection];
    if (s_ps_tc_perform_depth == 0 && ps_is_app_bypass_caller(__builtin_return_address(0))) {
        return ps_sanitized_environment_trait_collection(orig, nil, nil, NO);
    }
    return orig;
}

- (void) pm_ps_tc_performAsCurrentTraitCollection:(void (^)(void))actions {
    if (ps_is_app_bypass_caller(__builtin_return_address(0))) {
        s_ps_tc_perform_depth++;
        @try {
            [self pm_ps_tc_performAsCurrentTraitCollection:actions];
        } @finally {
            s_ps_tc_perform_depth--;
        }
        return;
    }
    [self pm_ps_tc_performAsCurrentTraitCollection:actions];
}

static const char kPSExplicitContentScaleKey = 0;
static const char kPSExplicitLayerScaleKey = 0;

- (void) pm_ps_view_setContentScaleFactor:(CGFloat)scale {
    if (ps_is_app_bypass_caller(__builtin_return_address(0)) &&
        !ps_is_internal_playtools_view((UIView *)self)) {
        objc_setAssociatedObject(self, &kPSExplicitContentScaleKey, @YES, OBJC_ASSOCIATION_RETAIN);
    }
    [self pm_ps_view_setContentScaleFactor:scale];
}

- (CGFloat) pm_ps_view_contentScaleFactor {
    CGFloat orig = [self pm_ps_view_contentScaleFactor];
    if (ps_is_app_bypass_caller(__builtin_return_address(0)) &&
        !ps_is_internal_playtools_view((UIView *)self) &&
        objc_getAssociatedObject(self, &kPSExplicitContentScaleKey) == nil &&
        objc_getAssociatedObject(((UIView *)self).layer, &kPSExplicitLayerScaleKey) == nil &&
        orig > 0.0) {
        double ns = pt_get_device_native_scale();
        if (ns > 0.0) {
            return (CGFloat)ns;
        }
    }
    return orig;
}

- (void) pm_ps_layer_setContentsScale:(CGFloat)scale {
    if (ps_is_app_bypass_caller(__builtin_return_address(0)) &&
        !ps_is_internal_playtools_layer((CALayer *)self)) {
        objc_setAssociatedObject(self, &kPSExplicitLayerScaleKey, @YES, OBJC_ASSOCIATION_RETAIN);
    }
    [self pm_ps_layer_setContentsScale:scale];
}

- (CGFloat) pm_ps_layer_contentsScale {
    CGFloat orig = [self pm_ps_layer_contentsScale];
    if (ps_is_app_bypass_caller(__builtin_return_address(0)) &&
        !ps_is_internal_playtools_layer((CALayer *)self) &&
        objc_getAssociatedObject(self, &kPSExplicitLayerScaleKey) == nil &&
        orig > 0.0) {
        id del = ((CALayer *)self).delegate;
        if ([del isKindOfClass:[UIView class]] &&
            !ps_is_internal_playtools_view((UIView *)del) &&
            objc_getAssociatedObject(del, &kPSExplicitContentScaleKey) == nil) {
            double ns = pt_get_device_native_scale();
            if (ns > 0.0) {
                return (CGFloat)ns;
            }
        }
    }
    return orig;
}

static BOOL ps_is_status_bar_hidden_for_window(UIWindow *optWindow) {
    BOOL hidden = NO;
    pt_enter_internal_scope();
    @try {
        id vcBased = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"UIViewControllerBasedStatusBarAppearance"];
        BOOL useVCBased = (vcBased == nil || ([vcBased respondsToSelector:@selector(boolValue)] && [vcBased boolValue]));
        if (useVCBased) {
            UIViewController *vc = optWindow.rootViewController;
            for (int depth = 0; depth < 8 && vc != nil; depth++) {
                UIViewController *child = [vc childViewControllerForStatusBarHidden];
                if (child != nil && child != vc) {
                    vc = child;
                    continue;
                }
                if (vc.presentedViewController != nil && !vc.presentedViewController.isBeingDismissed) {
                    vc = vc.presentedViewController;
                    continue;
                }
                break;
            }
            if (vc != nil) {
                hidden = [vc prefersStatusBarHidden];
            } else {
                id val = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"UIStatusBarHidden"];
                if ([val respondsToSelector:@selector(boolValue)]) {
                    hidden = [val boolValue];
                }
            }
        } else {
            id val = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"UIStatusBarHidden"];
            if ([val respondsToSelector:@selector(boolValue)]) {
                hidden = [val boolValue];
            }
        }
    } @finally {
        pt_leave_internal_scope();
    }
    return hidden;
}

static void ps_compute_spoofed_safe_area_and_status_bar(UIWindow *optWindow,
                                                        UIEdgeInsets *outInsets,
                                                        CGRect *outSBFrame,
                                                        BOOL *outSBHidden) {
    UIScreen *scr = (optWindow != nil) ? optWindow.windowScene.screen : nil;
    CGRect scrBounds = pt_get_effective_screen_bounds_for_spoofer(scr);
    CGRect winBounds = (optWindow != nil && optWindow.bounds.size.width > 1.0 && optWindow.bounds.size.height > 1.0)
        ? optWindow.bounds
        : scrBounds;
    CGFloat w = winBounds.size.width;
    CGFloat h = winBounds.size.height;
    BOOL sbHidden = ps_is_status_bar_hidden_for_window(optWindow);
    if (w <= 1.0 || h <= 1.0) {
        if (outInsets != NULL) *outInsets = UIEdgeInsetsZero;
        if (outSBFrame != NULL) *outSBFrame = CGRectZero;
        if (outSBHidden != NULL) *outSBHidden = sbHidden;
        return;
    }

    BOOL isLandscape = (w > h);
    CGFloat scrMin = (scrBounds.size.width > 1.0 && scrBounds.size.height > 1.0)
        ? MIN(scrBounds.size.width, scrBounds.size.height)
        : MIN(w, h);
    CGFloat scrMax = (scrBounds.size.width > 1.0 && scrBounds.size.height > 1.0)
        ? MAX(scrBounds.size.width, scrBounds.size.height)
        : MAX(w, h);

    const pt_device_profile_t *p = pt_get_active_device_profile();
    BOOL isIPad = (p != NULL) ? p->is_ipad : NO;
    const char *m = (p != NULL) ? p->model : pt_get_device_model_cstr();

    UIEdgeInsets insets = UIEdgeInsetsZero;
    CGFloat sbHeight = 0.0;
    if (isIPad) {
        BOOL hasFaceID = (p != NULL) ? p->has_face_id : (m != NULL && strcmp(m, "iPad6,7") != 0);
        sbHeight = hasFaceID ? 24.0 : 20.0;
        CGFloat topInset = sbHidden ? 0.0 : sbHeight;
        CGFloat bottomInset = hasFaceID ? 20.0 : 0.0;
        insets = UIEdgeInsetsMake(topInset, 0.0, bottomInset, 0.0);
    } else {
        BOOL hasFaceID = (p != NULL) ? p->has_face_id : (scrMax >= 780.0);
        if (!hasFaceID) {
            sbHeight = 20.0;
            insets = UIEdgeInsetsMake((sbHidden || isLandscape) ? 0.0 : 20.0, 0.0, 0.0, 0.0);
            if (isLandscape) {
                sbHidden = YES;
            }
        } else {
            CGFloat safeTop = 44.0;
            CGFloat portSB = 44.0;
            if (scrMin >= 439.0 && scrMax >= 955.0) {
                safeTop = 62.0;
                portSB = 54.0;
            } else if ((scrMin >= 429.0 && scrMax >= 931.0) ||
                       (scrMin >= 392.0 && scrMax >= 851.0 &&
                        m != NULL && (strcmp(m, "iPhone15,2") == 0 || strcmp(m, "iPhone15,3") == 0 ||
                                      strncmp(m, "iPhone16,", 9) == 0 || strncmp(m, "iPhone17,", 9) == 0 ||
                                      strncmp(m, "iPhone18,", 9) == 0))) {
                safeTop = 59.0;
                portSB = 54.0;
            } else if ((scrMin >= 427.0 && scrMax >= 925.0) ||
                       (scrMin >= 389.0 && scrMax >= 843.0)) {
                safeTop = 47.0;
                portSB = 47.0;
            }
            if (isLandscape) {
                insets = UIEdgeInsetsMake(0.0, safeTop, 21.0, safeTop);
                sbHeight = 0.0;
                sbHidden = YES;
            } else {
                insets = UIEdgeInsetsMake(safeTop, 0.0, 34.0, 0.0);
                sbHeight = portSB;
            }
        }
    }
    if (insets.top + insets.bottom >= h * 0.4 || insets.left + insets.right >= w * 0.4) {
        insets = UIEdgeInsetsZero;
    }
    if (outInsets != NULL) *outInsets = insets;
    if (outSBHidden != NULL) *outSBHidden = sbHidden;
    if (outSBFrame != NULL) {
        *outSBFrame = sbHidden ? CGRectZero : CGRectMake(0.0, 0.0, w, sbHeight);
    }
}

- (UIEdgeInsets) pm_ps_window_safeAreaInsets {
    UIWindow *win = (UIWindow *)self;
    if (ps_is_app_bypass_caller(__builtin_return_address(0)) &&
        !ps_is_internal_playtools_window(win) &&
        !ps_is_non_application_bridged_window(win) &&
        win.bounds.size.width >= 200.0 && win.bounds.size.height >= 200.0) {
        UIEdgeInsets insets = UIEdgeInsetsZero;
        ps_compute_spoofed_safe_area_and_status_bar(win, &insets, NULL, NULL);
        return insets;
    }
    return [self pm_ps_window_safeAreaInsets];
}

static UIEdgeInsets ps_spoofed_view_safe_area_insets(UIView *view, UIEdgeInsets orig) {
    UIWindow *win = view.window;
    if (win == nil || ps_is_internal_playtools_window(win) ||
        ps_is_non_application_bridged_window(win) ||
        win.bounds.size.width < 200.0 || win.bounds.size.height < 200.0) {
        return orig;
    }
    UIEdgeInsets winInsets = UIEdgeInsetsZero;
    ps_compute_spoofed_safe_area_and_status_bar(win, &winInsets, NULL, NULL);
    __block CGRect rectInWin = CGRectZero;
    pt_enter_internal_scope();
    @try {
        rectInWin = [view convertRect:view.bounds toView:win];
    } @finally {
        pt_leave_internal_scope();
    }
    CGRect wb = win.bounds;
    if (CGRectIsNull(rectInWin) || CGRectIsEmpty(rectInWin) || !CGRectIntersectsRect(rectInWin, wb)) {
        return orig;
    }
    CGFloat top = MAX(0.0, winInsets.top - MAX(0.0, rectInWin.origin.y));
    CGFloat left = MAX(0.0, winInsets.left - MAX(0.0, rectInWin.origin.x));
    CGFloat bottom = MAX(0.0, winInsets.bottom - MAX(0.0, wb.size.height - CGRectGetMaxY(rectInWin)));
    CGFloat right = MAX(0.0, winInsets.right - MAX(0.0, wb.size.width - CGRectGetMaxX(rectInWin)));
    return UIEdgeInsetsMake(MAX(orig.top, top), MAX(orig.left, left),
                            MAX(orig.bottom, bottom), MAX(orig.right, right));
}

- (UIEdgeInsets) pm_ps_view_safeAreaInsets {
    UIEdgeInsets orig = [self pm_ps_view_safeAreaInsets];
    if ([self isKindOfClass:[UIWindow class]] ||
        !ps_is_app_bypass_caller(__builtin_return_address(0)) ||
        ps_is_internal_playtools_view((UIView *)self)) {
        return orig;
    }
    return ps_spoofed_view_safe_area_insets((UIView *)self, orig);
}

- (CGRect) pm_ps_layoutGuide_layoutFrame {
    CGRect orig = [self pm_ps_layoutGuide_layoutFrame];
    if (!ps_is_app_bypass_caller(__builtin_return_address(0))) {
        return orig;
    }
    UILayoutGuide *guide = (UILayoutGuide *)self;
    UIView *owning = guide.owningView;
    if (owning == nil || owning.window == nil ||
        CGRectIsEmpty(owning.bounds) ||
        ps_is_internal_playtools_view(owning)) {
        return orig;
    }
    UILayoutGuide *safeGuide = nil;
    pt_enter_internal_scope();
    @try {
        safeGuide = owning.safeAreaLayoutGuide;
    } @finally {
        pt_leave_internal_scope();
    }
    if (safeGuide == guide) {
        CGRect ob = owning.bounds;
        UIEdgeInsets origInsets = UIEdgeInsetsMake(
            MAX(0.0, orig.origin.y - ob.origin.y),
            MAX(0.0, orig.origin.x - ob.origin.x),
            MAX(0.0, CGRectGetMaxY(ob) - CGRectGetMaxY(orig)),
            MAX(0.0, CGRectGetMaxX(ob) - CGRectGetMaxX(orig)));
        UIEdgeInsets finalInsets = origInsets;
        if ([owning isKindOfClass:[UIWindow class]]) {
            UIWindow *win = (UIWindow *)owning;
            if (!ps_is_internal_playtools_window(win) &&
                !ps_is_non_application_bridged_window(win) &&
                win.bounds.size.width >= 200.0 && win.bounds.size.height >= 200.0) {
                ps_compute_spoofed_safe_area_and_status_bar(win, &finalInsets, NULL, NULL);
            }
        } else {
            finalInsets = ps_spoofed_view_safe_area_insets(owning, origInsets);
        }
        return UIEdgeInsetsInsetRect(ob, finalInsets);
    }
    return orig;
}

static UIWindow *ps_status_bar_manager_window(id sbm) {
    UIWindow *win = nil;
    UIWindowScene *ws = nil;
    SEL wsSel = @selector(windowScene);
    if ([sbm respondsToSelector:wsSel]) {
        ws = ((UIWindowScene *(*)(id, SEL))objc_msgSend)(sbm, wsSel);
    }
    if (ws == nil) {
        @try {
            id candidate = [sbm valueForKey:@"windowScene"];
            if ([candidate isKindOfClass:[UIWindowScene class]]) {
                ws = (UIWindowScene *)candidate;
            }
        } @catch (NSException *ignored) {
            (void)ignored;
        }
    }
    if (ws != nil) {
        if ([ws respondsToSelector:@selector(keyWindow)]) {
            win = ws.keyWindow;
        }
        if (win == nil || ps_is_internal_playtools_window(win)) {
            win = ps_first_non_internal_window(ws.windows);
        }
    }
    if (win == nil || ps_is_internal_playtools_window(win)) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        win = ps_first_non_internal_window([UIApplication sharedApplication].windows);
#pragma clang diagnostic pop
    }
    return win;
}

- (CGRect) pm_ps_sbm_statusBarFrame {
    if (ps_is_app_bypass_caller(__builtin_return_address(0))) {
        CGRect sbFrame = CGRectZero;
        ps_compute_spoofed_safe_area_and_status_bar(ps_status_bar_manager_window(self), NULL, &sbFrame, NULL);
        return sbFrame;
    }
    return [self pm_ps_sbm_statusBarFrame];
}

- (BOOL) pm_ps_sbm_isStatusBarHidden {
    if (ps_is_app_bypass_caller(__builtin_return_address(0))) {
        BOOL hidden = NO;
        ps_compute_spoofed_safe_area_and_status_bar(ps_status_bar_manager_window(self), NULL, NULL, &hidden);
        return hidden;
    }
    return [self pm_ps_sbm_isStatusBarHidden];
}

- (CGRect) pm_ps_app_statusBarFrame {
    if (ps_is_app_bypass_caller(__builtin_return_address(0))) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        UIWindow *win = ps_first_non_internal_window(((UIApplication *)self).windows);
#pragma clang diagnostic pop
        CGRect sbFrame = CGRectZero;
        ps_compute_spoofed_safe_area_and_status_bar(win, NULL, &sbFrame, NULL);
        return sbFrame;
    }
    return [self pm_ps_app_statusBarFrame];
}

- (BOOL) pm_ps_app_isStatusBarHidden {
    if (ps_is_app_bypass_caller(__builtin_return_address(0))) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        UIWindow *win = ps_first_non_internal_window(((UIApplication *)self).windows);
#pragma clang diagnostic pop
        BOOL hidden = NO;
        ps_compute_spoofed_safe_area_and_status_bar(win, NULL, NULL, &hidden);
        return hidden;
    }
    return [self pm_ps_app_isStatusBarHidden];
}

static const char kPSProximityMonitoringEnabledKey = 0;

- (void) pm_ps_setProximityMonitoringEnabled:(BOOL)enabled {
    if (ps_is_app_bypass_caller(__builtin_return_address(0)) && ps_is_iphone_device_model()) {
        objc_setAssociatedObject(self, &kPSProximityMonitoringEnabledKey, @(enabled), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }
    [self pm_ps_setProximityMonitoringEnabled:enabled];
}

- (BOOL) pm_ps_isProximityMonitoringEnabled {
    if (ps_is_app_bypass_caller(__builtin_return_address(0)) && ps_is_iphone_device_model()) {
        NSNumber *val = objc_getAssociatedObject(self, &kPSProximityMonitoringEnabledKey);
        return [val boolValue];
    }
    return [self pm_ps_isProximityMonitoringEnabled];
}

PS_DEF_BYPASS_GETTER(BOOL, pm_ps_proximityState, ps_is_iphone_device_model(), NO)
PS_DEF_BYPASS_GETTER(NSInteger, pm_ps_feedbackSupportLevel, ps_is_iphone_device_model(), 2)

static BOOL ps_is_blocked_url_scheme_for_app(NSURL *url, const void *caller) {
    if (url != nil && url.scheme != nil &&
        pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(caller)) {
        static NSSet<NSString *> *s_blockedSchemes = nil;
        static dispatch_once_t onceToken;
        dispatch_once(&onceToken, ^{
            s_blockedSchemes = [NSSet setWithArray:@[
                @"apple-magnifier",
                @"trollstore",
                @"dopamine",
                @"palera1n",
                @"santander",
                @"cydia",
                @"sileo",
                @"zbra",
                @"filza",
                @"undecimus",
                @"activator",
                @"ssh",
                @"apt",
                @"playcover",
                @"macover",
                @"x-apple.systempreferences",
                @"x-apple.systemsettings",
                @"macappstore",
                @"macappstores",
                @"finder",
                @"applescript",
                @"x-man-page",
                @"vnc",
                @"telnet",
                @"smb",
                @"afp",
                @"dict"
            ]];
        });
        NSString *scheme = [url.scheme lowercaseString];
        if ([s_blockedSchemes containsObject:scheme]) {
            return YES;
        }
    }
    return NO;
}

- (BOOL) pm_canOpenURL:(NSURL *)url {
    if (ps_is_blocked_url_scheme_for_app(url, __builtin_return_address(0))) {
        return NO;
    }
    return [self pm_canOpenURL:url];
}

- (void) pm_ps_openURL:(NSURL *)url
               options:(NSDictionary<UIApplicationOpenExternalURLOptionsKey, id> *)options
     completionHandler:(void (^)(BOOL success))completion {
    if (ps_is_blocked_url_scheme_for_app(url, __builtin_return_address(0))) {
        if (completion != nil) {
            void (^cb)(BOOL) = [completion copy];
            dispatch_async(dispatch_get_main_queue(), ^{
                cb(NO);
            });
        }
        return;
    }
    [self pm_ps_openURL:url options:options completionHandler:completion];
}

- (BOOL) pm_ps_openURL:(NSURL *)url {
    if (ps_is_blocked_url_scheme_for_app(url, __builtin_return_address(0))) {
        return NO;
    }
    return [self pm_ps_openURL:url];
}


static inline NSString *ps_virtualize_bundle_path_for_caller(NSString *path, const void *caller) {
    if (path.length > 0 && pt_is_bypass_enabled() && !ps_is_effective_system_or_playtools_caller(caller)) {
        return ps_virtualize_nsstring_path_for_app(path, YES);
    }
    return path;
}

__attribute__((visibility("hidden"))) NSURL *ps_virtualize_bundle_url_for_caller(NSURL *url, const void *caller) {
    if (url != nil && [url isFileURL] && pt_is_bypass_enabled() && !ps_is_effective_system_or_playtools_caller(caller)) {
        return ps_virtualize_nsurl_for_app(url, YES);
    }
    return url;
}

static NSArray<NSString *> *ps_filter_and_virtualize_bundle_paths(NSArray<NSString *> *paths, const void *caller) {
    if (paths == nil || !pt_is_bypass_enabled() || ps_is_effective_system_or_playtools_caller(caller)) {
        return paths;
    }
    NSMutableArray<NSString *> *result = [NSMutableArray arrayWithCapacity:paths.count];
    for (NSString *p in paths) {
        if (ps_is_hidden_path(ps_strip_iossupport_nsstring(p), caller)) {
            continue;
        }
        NSString *vp = ps_virtualize_nsstring_path_for_app(p, YES);
        if (vp != nil) {
            [result addObject:vp];
        }
    }
    return [result copy];
}

static NSArray<NSURL *> *ps_filter_and_virtualize_bundle_urls(NSArray<NSURL *> *urls, const void *caller) {
    if (urls == nil || !pt_is_bypass_enabled() || ps_is_effective_system_or_playtools_caller(caller)) {
        return urls;
    }
    NSMutableArray<NSURL *> *result = [NSMutableArray arrayWithCapacity:urls.count];
    for (NSURL *u in urls) {
        if ([u isFileURL] && ps_is_hidden_path(ps_strip_iossupport_nsstring(u.path), caller)) {
            continue;
        }
        NSURL *vu = [u isFileURL] ? ps_virtualize_nsurl_for_app(u, YES) : u;
        if (vu != nil) {
            [result addObject:vu];
        }
    }
    return [result copy];
}

static BOOL ps_is_hidden_bundle_identifier(NSString *bId) {
    if (bId.length == 0) {
        return NO;
    }
    const char *cId = [bId UTF8String];
    if (cId != NULL) {
        if (pt_is_hidden_bundle_id_cstr(cId) || pt_is_registered_hidden_module(cId)) {
            return YES;
        }
    }
    if ([bId hasPrefix:@"com.apple.AGXMetal"]) {
        return YES;
    }
    return NO;
}

static BOOL ps_is_hidden_bundle(NSBundle *bundle, const void *caller) {
    if (bundle == nil || bundle == [NSBundle mainBundle]) {
        return NO;
    }
    NSString *rawPath = bundle.bundlePath ?: @"";
    NSString *bPath = ps_virtualize_nsstring_path_for_app(rawPath, YES) ?: rawPath;
    const char *cPath = [bPath UTF8String];
    if ([bPath containsString:@"PlayTools"] ||
        [bPath containsString:@"AKInterface"] ||
        [bPath containsString:@"UserPlugins"] ||
        (cPath != NULL && (pt_is_registered_hidden_module(cPath) ||
                           pt_is_hidden_dyld_image_name(cPath) ||
                           pt_is_post13_7_hidden_framework_path(cPath))) ||
        ps_is_hidden_path(ps_strip_iossupport_nsstring(bPath), caller)) {
        return YES;
    }
    return ps_is_hidden_bundle_identifier(bundle.bundleIdentifier);
}

static BOOL ps_hide_bundle_pred(id obj, const void *ctx) {
    return ps_is_hidden_bundle((NSBundle *)obj, ctx);
}

static NSArray<NSBundle *> *ps_filter_bundles(NSArray<NSBundle *> *bundles, const void *caller) {
    return ps_filter_nsarray_lazy(bundles, caller, ps_hide_bundle_pred, caller);
}

__attribute__((visibility("hidden"))) NSBundle * (*s_orig_bundleForClass)(id, SEL, Class) = NULL;
__attribute__((visibility("hidden"))) NSBundle *ps_hook_bundle_for_class(id self, SEL _cmd, Class aClass) {
    if (aClass == Nil) {
        return nil;
    }
    NSBundle *orig = nil;
    NSBundle * (*origFn)(id, SEL, Class) = __atomic_load_n(&s_orig_bundleForClass, __ATOMIC_ACQUIRE);
    if (origFn != NULL) {
        pt_enter_internal_scope();
        orig = origFn(self, _cmd, aClass);
        pt_leave_internal_scope();
    }
    const void *caller = __builtin_return_address(0);
    if (pt_is_bypass_enabled() && !ps_is_effective_system_or_playtools_caller(caller)) {
        if (orig != nil) {
            if (ps_is_hidden_bundle(orig, caller)) {
                return [NSBundle mainBundle];
            }
        } else {
            const char *img = class_getImageName(aClass);
            const char *cname = class_getName(aClass);
            if ((img != NULL && (pt_should_hide_dyld_image(img) ||
                                 pt_is_hidden_dyld_image_name(img) ||
                                 pt_is_post13_7_hidden_framework_path(img))) ||
                (cname != NULL && pt_is_registered_hidden_class(cname))) {
                return [NSBundle mainBundle];
            }
        }
    }
    return orig;
}

+ (NSArray<NSBundle *> *) pm_allFrameworks {
    return ps_filter_bundles([self pm_allFrameworks], __builtin_return_address(0));
}

+ (NSArray<NSBundle *> *) pm_allBundles {
    return ps_filter_bundles([self pm_allBundles], __builtin_return_address(0));
}

+ (NSBundle *) pm_bundleWithIdentifier:(NSString *)identifier {
    const void *caller = __builtin_return_address(0);
    BOOL appCaller = (pt_is_bypass_enabled() && !ps_is_effective_system_or_playtools_caller(caller));
    if (identifier != nil && appCaller && ps_is_hidden_bundle_identifier(identifier)) {
        return nil;
    }
    pt_enter_internal_scope();
    NSBundle *b = [self pm_bundleWithIdentifier:identifier];
    pt_leave_internal_scope();
    if (b != nil && appCaller && ps_is_hidden_bundle(b, caller)) {
        return nil;
    }
    return b;
}

static BOOL ps_is_hidden_bundle_path_for_caller(NSString *path, const void *caller) {
    if (path.length == 0) {
        return NO;
    }
    if (ps_is_hidden_path(path, caller)) {
        return YES;
    }
    if (ps_is_app_bypass_caller(caller)) {
        const char *cpath = [path UTF8String];
        if (cpath != NULL &&
            (pt_is_hidden_dyld_image_name(cpath) ||
             pt_is_post13_7_hidden_framework_path(cpath))) {
            return YES;
        }
    }
    return NO;
}

static BOOL ps_prepare_bundle_path(NSString *path,
                                   const void *caller,
                                   BOOL isBundleLoad,
                                   NSString * __autoreleasing *outResolved,
                                   BOOL *outNeedsInternal) {
    if (isBundleLoad ? ps_is_hidden_bundle_path_for_caller(path, caller)
                     : ps_is_hidden_path(path, caller)) {
        return NO;
    }
    NSString *resolved = ps_resolve_virtual_nsstring_path(path);
    if (resolved != path) {
        NSString *stripped = ps_strip_iossupport_nsstring(resolved);
        if (isBundleLoad ? ps_is_hidden_bundle_path_for_caller(stripped, caller)
                         : ps_is_hidden_path(stripped, caller)) {
            return NO;
        }
    }
    if (outResolved != NULL) {
        *outResolved = resolved;
    }
    if (outNeedsInternal != NULL) {
        *outNeedsInternal = isBundleLoad ? (resolved != path) : ps_path_is_iossupport(resolved);
    }
    return YES;
}

static BOOL ps_prepare_bundle_url(NSURL *url,
                                  const void *caller,
                                  BOOL isBundleLoad,
                                  NSURL * __autoreleasing *outResolved,
                                  BOOL *outNeedsInternal) {
    if (url != nil && [url isFileURL] &&
        (isBundleLoad ? ps_is_hidden_bundle_path_for_caller(url.path, caller)
                      : ps_is_hidden_path(url.path, caller))) {
        return NO;
    }
    NSURL *resolved = ps_resolve_virtual_nsurl(url);
    if (resolved != url && resolved != nil && [resolved isFileURL]) {
        NSString *stripped = ps_strip_iossupport_nsstring(resolved.path);
        if (isBundleLoad ? ps_is_hidden_bundle_path_for_caller(stripped, caller)
                         : ps_is_hidden_path(stripped, caller)) {
            return NO;
        }
    }
    if (outResolved != NULL) {
        *outResolved = resolved;
    }
    if (outNeedsInternal != NULL) {
        *outNeedsInternal = isBundleLoad
            ? (resolved != url)
            : (resolved != nil && [resolved isFileURL] && ps_path_is_iossupport(resolved.path));
    }
    return YES;
}

+ (NSBundle *) pm_bundleWithPath:(NSString *)path {
    const void *caller = __builtin_return_address(0);
    NSString *resolved = nil;
    BOOL needsInternal = NO;
    if (!ps_prepare_bundle_path(path, caller, YES, &resolved, &needsInternal)) {
        return nil;
    }
    NSBundle *b = PS_CALL_IN_INTERNAL_SCOPE(needsInternal, [self pm_bundleWithPath:resolved]);
    if (b != nil && ps_is_app_bypass_caller(caller) && ps_is_hidden_bundle(b, caller)) {
        return nil;
    }
    return b;
}

+ (NSBundle *) pm_bundleWithURL:(NSURL *)url {
    const void *caller = __builtin_return_address(0);
    NSURL *resolved = nil;
    BOOL needsInternal = NO;
    if (!ps_prepare_bundle_url(url, caller, YES, &resolved, &needsInternal)) {
        return nil;
    }
    NSBundle *b = PS_CALL_IN_INTERNAL_SCOPE(needsInternal, [self pm_bundleWithURL:resolved]);
    if (b != nil && ps_is_app_bypass_caller(caller) && ps_is_hidden_bundle(b, caller)) {
        return nil;
    }
    return b;
}

__attribute__((visibility("hidden"))) NSString *ps_app_settings_plist_path(void) {
    const char *overridePlist = pt_raw_getenv("PLAYTOOLS_SETTINGS_PLIST");
    if (overridePlist != NULL && overridePlist[0] == '/') {
        return [NSString stringWithUTF8String:overridePlist];
    }
    static NSString *s_plistPath = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier];
        if (bundleID.length == 0) {
            return;
        }
        NSString *root = nil;
        const char *hostUserRoot = pt_get_host_user_root_cstr();
        if (hostUserRoot != NULL && hostUserRoot[0] == '/') {
            root = [NSString stringWithUTF8String:hostUserRoot];
        } else {
            const char *cfHome = pt_raw_getenv("CFFIXED_USER_HOME");
            if (cfHome != NULL && cfHome[0] == '/') {
                NSString *cfStr = [NSString stringWithUTF8String:cfHome];
                NSRange marker = [cfStr rangeOfString:@"/Library/Containers/"];
                if (marker.location != NSNotFound && marker.location > 0) {
                    root = [cfStr substringToIndex:marker.location];
                }
            }
            if (root.length == 0) {
                root = [PlaySettings resolveHostUserRoot];
            }
        }
        if (root.length > 0) {
            s_plistPath = [NSString stringWithFormat:@"%@/Library/Containers/app.makedie.MacOver/App Settings/%@.plist",
                           root, bundleID];
        }
    });
    return s_plistPath;
}

- (instancetype) pm_ps_initWithPath:(NSString *)path __attribute__((objc_method_family(init))) {
    const void *caller = __builtin_return_address(0);
    NSString *resolved = nil;
    BOOL needsInternal = NO;
    if (!ps_prepare_bundle_path(path, caller, YES, &resolved, &needsInternal)) {
        return nil;
    }
    id b = nil;
    if (needsInternal) {
        pt_enter_internal_scope();
        @try {
            b = [self pm_ps_initWithPath:resolved];
        } @finally {
            pt_leave_internal_scope();
        }
    } else {
        b = [self pm_ps_initWithPath:resolved];
    }
    if (b != nil && ps_is_app_bypass_caller(caller) && ps_is_hidden_bundle((NSBundle *)b, caller)) {
        return nil;
    }
    return b;
}

- (instancetype) pm_ps_initWithURL:(NSURL *)url __attribute__((objc_method_family(init))) {
    const void *caller = __builtin_return_address(0);
    NSURL *resolved = nil;
    BOOL needsInternal = NO;
    if (!ps_prepare_bundle_url(url, caller, YES, &resolved, &needsInternal)) {
        return nil;
    }
    id b = nil;
    if (needsInternal) {
        pt_enter_internal_scope();
        @try {
            b = [self pm_ps_initWithURL:resolved];
        } @finally {
            pt_leave_internal_scope();
        }
    } else {
        b = [self pm_ps_initWithURL:resolved];
    }
    if (b != nil && ps_is_app_bypass_caller(caller) && ps_is_hidden_bundle((NSBundle *)b, caller)) {
        return nil;
    }
    return b;
}

static BOOL ps_is_hidden_bundle_resolved_class(Class cls) {
    if (cls == Nil) {
        return NO;
    }
    const char *cname = class_getName(cls);
    const char *img = class_getImageName(cls);
    if (img != NULL &&
        (pt_is_hidden_dyld_image_name(img) || pt_is_post13_7_hidden_framework_path(img))) {
        pt_ensure_bundle_path_map();
        if (s_real_app_bundle_len == 0 ||
            pt_match_prefix_modulo_private(img, s_real_app_bundle_dir, s_real_app_bundle_len) == NULL) {
            return YES;
        }
    }
    if (cname != NULL && pt_is_hidden_objc_class(cname)) {
        if (cname[0] == 'N' && cname[1] == 'S' && img != NULL) {
            pt_ensure_bundle_path_map();
            if (s_real_app_bundle_len > 0 &&
                pt_match_prefix_modulo_private(img, s_real_app_bundle_dir, s_real_app_bundle_len) != NULL) {
                return NO;
            }
        }
        return YES;
    }
    return NO;
}

static inline BOOL ps_nsbundle_needs_internal_scope(id bundle) {
    return (bundle != nil && bundle != [NSBundle mainBundle]);
}

static inline BOOL ps_path_is_iossupport(NSString *path) {
    return ([path isKindOfClass:[NSString class]] && [path hasPrefix:@"/System/iOSSupport/"]);
}

- (NSArray<NSNumber *> *) pm_ps_bundle_executableArchitectures {
    const void *caller = __builtin_return_address(0);
    BOOL appCaller = ps_is_app_bypass_caller(caller);
    if (appCaller && ps_is_hidden_bundle((NSBundle *)self, caller)) {
        return nil;
    }
    NSArray<NSNumber *> *orig = PS_CALL_IN_INTERNAL_SCOPE(
        ps_nsbundle_needs_internal_scope(self), [self pm_ps_bundle_executableArchitectures]);
    if (orig.count == 0 || !appCaller) {
        return orig;
    }
    NSMutableArray<NSNumber *> *filtered = [NSMutableArray arrayWithCapacity:orig.count];
    for (NSNumber *arch in orig) {
        NSInteger v = arch.integerValue;
        // Strip x86_64 (0x01000007) and i386 (0x00000007) universal slices on spoofed iOS
        if (v == 0x01000007 || v == 0x00000007) {
            continue;
        }
        [filtered addObject:arch];
    }
    return (filtered.count > 0) ? [filtered copy] : @[@(0x0100000c)];
}

- (Class) pm_ps_bundle_classNamed:(NSString *)className {
    const void *caller = __builtin_return_address(0);
    BOOL appCaller = ps_is_app_bypass_caller(caller);
    if (appCaller) {
        if (ps_is_hidden_bundle((NSBundle *)self, caller)) {
            return Nil;
        }
        if (className.length > 0) {
            const char *cstr = [className UTF8String];
            if (cstr != NULL && pt_is_hidden_objc_class(cstr) && !(cstr[0] == 'N' && cstr[1] == 'S')) {
                return Nil;
            }
        }
    }
    BOOL needsInternal = ps_nsbundle_needs_internal_scope(self);
    if (needsInternal) {
        pt_enter_internal_scope();
    }
    Class cls = [self pm_ps_bundle_classNamed:className];
    if (needsInternal) {
        pt_leave_internal_scope();
    }
    if (appCaller && ps_is_hidden_bundle_resolved_class(cls)) {
        return Nil;
    }
    return cls;
}

- (Class) pm_ps_bundle_principalClass {
    const void *caller = __builtin_return_address(0);
    BOOL appCaller = ps_is_app_bypass_caller(caller);
    if (appCaller && ps_is_hidden_bundle((NSBundle *)self, caller)) {
        return Nil;
    }
    BOOL needsInternal = ps_nsbundle_needs_internal_scope(self);
    if (needsInternal) {
        pt_enter_internal_scope();
    }
    Class cls = [self pm_ps_bundle_principalClass];
    if (needsInternal) {
        pt_leave_internal_scope();
    }
    if (appCaller && ps_is_hidden_bundle_resolved_class(cls)) {
        return Nil;
    }
    return cls;
}

#define PS_DEF_BUNDLE_PATH_HOOK(selName) \
- (NSString *) selName { \
    return ps_virtualize_bundle_path_for_caller([self selName], __builtin_return_address(0)); \
}

#define PS_DEF_BUNDLE_URL_HOOK(selName) \
- (NSURL *) selName { \
    return ps_virtualize_bundle_url_for_caller([self selName], __builtin_return_address(0)); \
}

PS_DEF_BUNDLE_PATH_HOOK(pm_ps_bundlePath)
PS_DEF_BUNDLE_PATH_HOOK(pm_ps_resourcePath)
PS_DEF_BUNDLE_PATH_HOOK(pm_ps_executablePath)
PS_DEF_BUNDLE_PATH_HOOK(pm_ps_privateFrameworksPath)
PS_DEF_BUNDLE_PATH_HOOK(pm_ps_sharedFrameworksPath)
PS_DEF_BUNDLE_PATH_HOOK(pm_ps_sharedSupportPath)
PS_DEF_BUNDLE_PATH_HOOK(pm_ps_builtInPlugInsPath)

PS_DEF_BUNDLE_URL_HOOK(pm_ps_bundleURL)
PS_DEF_BUNDLE_URL_HOOK(pm_ps_resourceURL)
PS_DEF_BUNDLE_URL_HOOK(pm_ps_executableURL)
PS_DEF_BUNDLE_URL_HOOK(pm_ps_privateFrameworksURL)
PS_DEF_BUNDLE_URL_HOOK(pm_ps_sharedFrameworksURL)
PS_DEF_BUNDLE_URL_HOOK(pm_ps_sharedSupportURL)
PS_DEF_BUNDLE_URL_HOOK(pm_ps_builtInPlugInsURL)
PS_DEF_BUNDLE_URL_HOOK(pm_ps_appStoreReceiptURL)

- (NSString *) pm_ps_pathForAuxiliaryExecutable:(NSString *)executableName {
    return ps_virtualize_bundle_path_for_caller([self pm_ps_pathForAuxiliaryExecutable:executableName], __builtin_return_address(0));
}

- (NSURL *) pm_ps_URLForAuxiliaryExecutable:(NSString *)executableName {
    return ps_virtualize_bundle_url_for_caller([self pm_ps_URLForAuxiliaryExecutable:executableName], __builtin_return_address(0));
}

- (NSString *) pm_ps_bundleIdentifier {
    const void *caller = __builtin_return_address(0);
    NSString *bid = PS_CALL_IN_INTERNAL_SCOPE(
        ps_nsbundle_needs_internal_scope(self), [self pm_ps_bundleIdentifier]);
    if (bid != nil &&
        ps_nsbundle_needs_internal_scope(self) &&
        ps_is_app_bypass_caller(caller) &&
        ps_is_hidden_bundle_identifier(bid)) {
        return nil;
    }
    return bid;
}

static NSDictionary<NSString *, id> *ps_sanitize_bundle_info_dict(NSDictionary<NSString *, id> *orig, const void *caller) {
    if (orig != nil) {
        return pt_sanitize_bundle_info_dict_cached(orig, caller);
    }
    return orig;
}

static BOOL ps_lookup_sanitized_info_dict_key(NSDictionary<NSString *, id> *raw,
                                              NSString *key,
                                              const void *caller,
                                              id __autoreleasing *outVal) {
    if (raw == nil) {
        return NO;
    }
    NSDictionary<NSString *, id> *clean = pt_sanitize_bundle_info_dict_cached(raw, caller);
    if (clean != nil && clean[key] != nil) {
        *outVal = clean[key];
        return YES;
    }
    if (raw[key] != nil) {
        *outVal = nil;
        return YES;
    }
    return NO;
}

- (NSDictionary<NSString *, id> *) pm_ps_localizedInfoDictionary {
    const void *caller = __builtin_return_address(0);
    NSDictionary<NSString *, id> *orig = PS_CALL_IN_INTERNAL_SCOPE(
        ps_nsbundle_needs_internal_scope(self), [self pm_ps_localizedInfoDictionary]);
    return ps_sanitize_bundle_info_dict(orig, caller);
}

- (NSDictionary<NSString *, id> *) pm_ps_infoDictionary {
    const void *caller = __builtin_return_address(0);
    NSDictionary<NSString *, id> *orig = PS_CALL_IN_INTERNAL_SCOPE(
        ps_nsbundle_needs_internal_scope(self), [self pm_ps_infoDictionary]);
    return ps_sanitize_bundle_info_dict(orig, caller);
}

- (id) pm_ps_objectForInfoDictionaryKey:(NSString *)key {
    const void *caller = __builtin_return_address(0);
    BOOL needsInternal = ps_nsbundle_needs_internal_scope(self);
    if (key != nil && ps_is_app_bypass_caller(caller)) {
        id resolved = nil;
        NSDictionary<NSString *, id> *loc = PS_CALL_IN_INTERNAL_SCOPE(needsInternal, [self pm_ps_localizedInfoDictionary]);
        if (ps_lookup_sanitized_info_dict_key(loc, key, caller, &resolved)) {
            return resolved;
        }
        NSDictionary<NSString *, id> *rawInfo = PS_CALL_IN_INTERNAL_SCOPE(needsInternal, [self pm_ps_infoDictionary]);
        if (ps_lookup_sanitized_info_dict_key(rawInfo, key, caller, &resolved)) {
            return resolved;
        }
    }
    return PS_CALL_IN_INTERNAL_SCOPE(needsInternal, [self pm_ps_objectForInfoDictionaryKey:key]);
}

static BOOL ps_is_embedded_mobileprovision_query(NSString *name, NSString *ext, NSString *subpath) {
    if (subpath != nil && subpath.length > 0) {
        return NO;
    }
    if ([name isEqualToString:@"embedded"]) {
        return (ext != nil &&
                ([ext isEqualToString:@"mobileprovision"] ||
                 [ext isEqualToString:@".mobileprovision"]));
    }
    if ([name isEqualToString:@"embedded.mobileprovision"]) {
        return (ext == nil || ext.length == 0);
    }
    return NO;
}

static NSString *ps_virtual_mobileprovision_path_if_applicable(NSBundle *bundle,
                                                               NSString *name,
                                                               NSString *ext,
                                                               NSString *subpath,
                                                               const void *caller) {
    if (bundle != [NSBundle mainBundle] ||
        !ps_is_embedded_mobileprovision_query(name, ext, subpath) ||
        !pt_is_bypass_enabled() ||
        ps_is_effective_system_or_playtools_caller(caller) ||
        !pt_has_backup_mobileprovision()) {
        return nil;
    }
    char vbuf[PATH_MAX];
    const char *vpath = pt_copy_virtual_mobileprovision_path(vbuf, sizeof(vbuf));
    if (vpath == NULL || vpath[0] == '\0') {
        return nil;
    }
    return [NSString stringWithUTF8String:vpath];
}

static NSString *ps_finish_bundle_resource_path(NSBundle *bundle,
                                                  NSString *res,
                                                  NSString *name,
                                                  NSString *ext,
                                                  NSString *subpath,
                                                  const void *caller) {
    if (res == nil) {
        return (bundle != nil) ? ps_virtual_mobileprovision_path_if_applicable(bundle, name, ext, subpath, caller) : nil;
    }
    if (ps_is_hidden_path(ps_strip_iossupport_nsstring(res), caller)) {
        return nil;
    }
    return ps_virtualize_bundle_path_for_caller(res, caller);
}

static NSURL *ps_finish_bundle_resource_url(NSBundle *bundle,
                                            NSURL *res,
                                            NSString *name,
                                            NSString *ext,
                                            NSString *subpath,
                                            const void *caller) {
    if (res == nil) {
        NSString *vpath = (bundle != nil) ? ps_virtual_mobileprovision_path_if_applicable(bundle, name, ext, subpath, caller) : nil;
        return (vpath != nil) ? [NSURL fileURLWithPath:vpath isDirectory:NO] : nil;
    }
    if ([res isFileURL] && ps_is_hidden_path(ps_strip_iossupport_nsstring(res.path), caller)) {
        return nil;
    }
    return ps_virtualize_bundle_url_for_caller(res, caller);
}

- (NSString *) pm_ps_pathForResource:(NSString *)name ofType:(NSString *)ext {
    const void *caller = __builtin_return_address(0);
    NSString *res = PS_CALL_IN_INTERNAL_SCOPE(
        ps_nsbundle_needs_internal_scope(self), [self pm_ps_pathForResource:name ofType:ext]);
    return ps_finish_bundle_resource_path((NSBundle *)self, res, name, ext, nil, caller);
}

- (NSString *) pm_ps_pathForResource:(NSString *)name ofType:(NSString *)ext inDirectory:(NSString *)subpath {
    const void *caller = __builtin_return_address(0);
    NSString *res = PS_CALL_IN_INTERNAL_SCOPE(
        ps_nsbundle_needs_internal_scope(self), [self pm_ps_pathForResource:name ofType:ext inDirectory:subpath]);
    return ps_finish_bundle_resource_path((NSBundle *)self, res, name, ext, subpath, caller);
}

- (NSString *) pm_ps_pathForResource:(NSString *)name ofType:(NSString *)ext inDirectory:(NSString *)subpath forLocalization:(NSString *)localizationName {
    const void *caller = __builtin_return_address(0);
    NSString *res = PS_CALL_IN_INTERNAL_SCOPE(
        ps_nsbundle_needs_internal_scope(self),
        [self pm_ps_pathForResource:name ofType:ext inDirectory:subpath forLocalization:localizationName]);
    return ps_finish_bundle_resource_path((NSBundle *)self, res, name, ext, subpath, caller);
}

+ (NSString *) pm_ps_cls_pathForResource:(NSString *)name ofType:(NSString *)ext inDirectory:(NSString *)bundlePath {
    const void *caller = __builtin_return_address(0);
    NSString *resolved = nil;
    BOOL needsInternal = NO;
    if (!ps_prepare_bundle_path(bundlePath, caller, NO, &resolved, &needsInternal)) {
        return nil;
    }
    NSString *res = PS_CALL_IN_INTERNAL_SCOPE(
        needsInternal, [self pm_ps_cls_pathForResource:name ofType:ext inDirectory:resolved]);
    return ps_finish_bundle_resource_path(nil, res, name, ext, nil, caller);
}

- (NSURL *) pm_ps_URLForResource:(NSString *)name withExtension:(NSString *)ext {
    const void *caller = __builtin_return_address(0);
    NSURL *res = PS_CALL_IN_INTERNAL_SCOPE(
        ps_nsbundle_needs_internal_scope(self), [self pm_ps_URLForResource:name withExtension:ext]);
    return ps_finish_bundle_resource_url((NSBundle *)self, res, name, ext, nil, caller);
}

- (NSURL *) pm_ps_URLForResource:(NSString *)name withExtension:(NSString *)ext subdirectory:(NSString *)subpath {
    const void *caller = __builtin_return_address(0);
    NSURL *res = PS_CALL_IN_INTERNAL_SCOPE(
        ps_nsbundle_needs_internal_scope(self), [self pm_ps_URLForResource:name withExtension:ext subdirectory:subpath]);
    return ps_finish_bundle_resource_url((NSBundle *)self, res, name, ext, subpath, caller);
}

- (NSURL *) pm_ps_URLForResource:(NSString *)name withExtension:(NSString *)ext subdirectory:(NSString *)subpath localization:(NSString *)localizationName {
    const void *caller = __builtin_return_address(0);
    NSURL *res = PS_CALL_IN_INTERNAL_SCOPE(
        ps_nsbundle_needs_internal_scope(self),
        [self pm_ps_URLForResource:name withExtension:ext subdirectory:subpath localization:localizationName]);
    return ps_finish_bundle_resource_url((NSBundle *)self, res, name, ext, subpath, caller);
}

+ (NSURL *) pm_ps_URLForResource:(NSString *)name withExtension:(NSString *)ext subdirectory:(NSString *)subpath inBundleWithURL:(NSURL *)bundleURL {
    const void *caller = __builtin_return_address(0);
    NSURL *resolved = nil;
    BOOL needsInternal = NO;
    if (!ps_prepare_bundle_url(bundleURL, caller, NO, &resolved, &needsInternal)) {
        return nil;
    }
    NSURL *res = PS_CALL_IN_INTERNAL_SCOPE(
        needsInternal, [self pm_ps_URLForResource:name withExtension:ext subdirectory:subpath inBundleWithURL:resolved]);
    return ps_finish_bundle_resource_url(nil, res, name, ext, subpath, caller);
}

- (NSArray<NSString *> *) pm_ps_pathsForResourcesOfType:(NSString *)ext inDirectory:(NSString *)subpath {
    const void *caller = __builtin_return_address(0);
    NSArray<NSString *> *raw = PS_CALL_IN_INTERNAL_SCOPE(
        ps_nsbundle_needs_internal_scope(self), [self pm_ps_pathsForResourcesOfType:ext inDirectory:subpath]);
    return ps_filter_and_virtualize_bundle_paths(raw, caller);
}

+ (NSArray<NSString *> *) pm_ps_cls_pathsForResourcesOfType:(NSString *)ext inDirectory:(NSString *)bundlePath {
    const void *caller = __builtin_return_address(0);
    NSString *resolved = nil;
    BOOL needsInternal = NO;
    if (!ps_prepare_bundle_path(bundlePath, caller, NO, &resolved, &needsInternal)) {
        return @[];
    }
    NSArray<NSString *> *raw = PS_CALL_IN_INTERNAL_SCOPE(
        needsInternal, [self pm_ps_cls_pathsForResourcesOfType:ext inDirectory:resolved]);
    return ps_filter_and_virtualize_bundle_paths(raw, caller);
}

- (NSArray<NSURL *> *) pm_ps_URLsForResourcesWithExtension:(NSString *)ext subdirectory:(NSString *)subpath {
    const void *caller = __builtin_return_address(0);
    NSArray<NSURL *> *raw = PS_CALL_IN_INTERNAL_SCOPE(
        ps_nsbundle_needs_internal_scope(self), [self pm_ps_URLsForResourcesWithExtension:ext subdirectory:subpath]);
    return ps_filter_and_virtualize_bundle_urls(raw, caller);
}

- (NSArray<NSURL *> *) pm_ps_URLsForResourcesWithExtension:(NSString *)ext subdirectory:(NSString *)subpath localization:(NSString *)localizationName {
    const void *caller = __builtin_return_address(0);
    NSArray<NSURL *> *raw = PS_CALL_IN_INTERNAL_SCOPE(
        ps_nsbundle_needs_internal_scope(self),
        [self pm_ps_URLsForResourcesWithExtension:ext subdirectory:subpath localization:localizationName]);
    return ps_filter_and_virtualize_bundle_urls(raw, caller);
}

+ (NSArray<NSURL *> *) pm_ps_URLsForResourcesWithExtension:(NSString *)ext subdirectory:(NSString *)subpath inBundleWithURL:(NSURL *)bundleURL {
    const void *caller = __builtin_return_address(0);
    NSURL *resolved = nil;
    BOOL needsInternal = NO;
    if (!ps_prepare_bundle_url(bundleURL, caller, NO, &resolved, &needsInternal)) {
        return @[];
    }
    NSArray<NSURL *> *raw = PS_CALL_IN_INTERNAL_SCOPE(
        needsInternal, [self pm_ps_URLsForResourcesWithExtension:ext subdirectory:subpath inBundleWithURL:resolved]);
    return ps_filter_and_virtualize_bundle_urls(raw, caller);
}

- (NSString *) pm_ps_bundle_description {
    const void *caller = __builtin_return_address(0);
    NSString *origDesc = [self pm_ps_bundle_description];
    if (origDesc.length > 0 && pt_is_bypass_enabled() && !ps_is_effective_system_or_playtools_caller(caller)) {
        NSString *realBundlePath = [self pm_ps_bundlePath];
        if (realBundlePath.length > 0) {
            NSString *virtBundlePath = ps_virtualize_nsstring_path_for_app(realBundlePath, YES);
            if (virtBundlePath.length > 0 && ![virtBundlePath isEqualToString:realBundlePath]) {
                return [origDesc stringByReplacingOccurrencesOfString:realBundlePath withString:virtBundlePath];
            }
        }
    }
    return origDesc;
}

static NSMutableDictionary *ps_sanitized_system_version_mutable_dict(NSDictionary *dict) {
    if (dict == nil) {
        return nil;
    }
    NSMutableDictionary *modified = [dict mutableCopy];
    pt_sanitize_system_version_dict(modified);
    return modified;
}

static NSDictionary *ps_sanitize_loaded_plist_dictionary(Class cls, NSDictionary *dict, NSString *resolvedPath, const void *caller) {
    if (dict != nil && pt_is_bypass_enabled() && !ps_is_effective_system_or_playtools_caller(caller)) {
        BOOL wantMutable = [cls isSubclassOfClass:[NSMutableDictionary class]];
        if ([resolvedPath hasSuffix:@"/SystemVersion.plist"] || pt_is_system_version_plist_dict(dict)) {
            NSMutableDictionary *modified = ps_sanitized_system_version_mutable_dict(dict);
            return wantMutable ? modified : [modified copy];
        }
        if (pt_is_info_plist_dict(dict) && pt_info_dict_needs_sanitize(dict)) {
            NSMutableDictionary *modified = pt_build_sanitized_mutable_info_dict(dict);
            if (!wantMutable && [modified[@"CFBundleSupportedPlatforms"] isKindOfClass:[NSMutableArray class]]) {
                modified[@"CFBundleSupportedPlatforms"] = [modified[@"CFBundleSupportedPlatforms"] copy];
            }
            return wantMutable ? modified : [modified copy];
        }
    }
    return dict;
}

static BOOL ps_prepare_dict_url_for_load(id url,
                                         const void *caller,
                                         NSURL * __autoreleasing *outResolved,
                                         NSString * __autoreleasing *outResolvedPath,
                                         BOOL *outWasVirtual,
                                         BOOL *outUsePrivatePrefix,
                                         BOOL *outUsedBackup) {
    BOOL wasVirtual = NO;
    BOOL usePrivatePrefix = NO;
    BOOL usedBackup = NO;
    NSURL *resolved = url;
    NSString *resolvedPath = nil;
    if (url != nil && [url isKindOfClass:[NSString class]]) {
        NSString *rawPath = (NSString *)url;
        wasVirtual = ps_is_virtual_container_nsstring(rawPath);
        usePrivatePrefix = [rawPath hasPrefix:@"/private/"];
        if (ps_is_hidden_path(rawPath, caller)) {
            if (outWasVirtual != NULL) *outWasVirtual = wasVirtual;
            if (outUsePrivatePrefix != NULL) *outUsePrivatePrefix = usePrivatePrefix;
            return NO;
        }
        NSString *resolvedStr = ps_resolve_virtual_nsstring_path(rawPath);
        if (resolvedStr != rawPath && ps_is_hidden_path(ps_strip_iossupport_nsstring(resolvedStr), caller)) {
            if (outWasVirtual != NULL) *outWasVirtual = wasVirtual;
            if (outUsePrivatePrefix != NULL) *outUsePrivatePrefix = usePrivatePrefix;
            return NO;
        }
        if (resolvedStr.length > 0) {
            const char *resolvedC = [resolvedStr fileSystemRepresentation];
            if (resolvedC != NULL) {
                char backupBuf[PATH_MAX];
                int isSysCaller = -1;
                const char *backup = pt_lookup_app_backup_redirect_for_caller(
                    resolvedC, caller, backupBuf, sizeof(backupBuf), &isSysCaller);
                if (backup != NULL) {
                    CFStringRef cfBackup = CFStringCreateWithFileSystemRepresentation(kCFAllocatorDefault, backup);
                    if (cfBackup != NULL) {
                        resolvedStr = (__bridge_transfer NSString *)cfBackup;
                        usedBackup = YES;
                    }
                }
            }
        }
        resolved = (NSURL *)resolvedStr;
        resolvedPath = resolvedStr;
    } else if (url != nil && [url isKindOfClass:[NSURL class]] && [(NSURL *)url isFileURL]) {
        NSURL *typedURL = (NSURL *)url;
        NSString *rawPath = typedURL.path;
        wasVirtual = (rawPath != nil && ps_is_virtual_container_nsstring(rawPath));
        usePrivatePrefix = (rawPath != nil && [rawPath hasPrefix:@"/private/"]);
        if (ps_is_hidden_path(rawPath, caller)) {
            if (outWasVirtual != NULL) *outWasVirtual = wasVirtual;
            if (outUsePrivatePrefix != NULL) *outUsePrivatePrefix = usePrivatePrefix;
            return NO;
        }
        resolved = ps_resolve_virtual_nsurl(typedURL);
        if (resolved != typedURL && resolved != nil && [resolved isKindOfClass:[NSURL class]] &&
            [resolved isFileURL] && ps_is_hidden_path(ps_strip_iossupport_nsstring(resolved.path), caller)) {
            if (outWasVirtual != NULL) *outWasVirtual = wasVirtual;
            if (outUsePrivatePrefix != NULL) *outUsePrivatePrefix = usePrivatePrefix;
            return NO;
        }
        if (resolved != nil && [resolved isKindOfClass:[NSURL class]] && [resolved isFileURL]) {
            char resolvedC[PATH_MAX];
            if (CFURLGetFileSystemRepresentation((__bridge CFURLRef)resolved, true, (UInt8 *)resolvedC, sizeof(resolvedC))) {
                char backupBuf[PATH_MAX];
                int isSysCaller = -1;
                const char *backup = pt_lookup_app_backup_redirect_for_caller(
                    resolvedC, caller, backupBuf, sizeof(backupBuf), &isSysCaller);
                if (backup != NULL) {
                    CFURLRef cfBackupURL = CFURLCreateFromFileSystemRepresentation(
                        kCFAllocatorDefault, (const UInt8 *)backup, (CFIndex)strlen(backup), false);
                    if (cfBackupURL != NULL) {
                        resolved = (__bridge_transfer NSURL *)cfBackupURL;
                        usedBackup = YES;
                    }
                }
            }
            resolvedPath = resolved.path;
        }
    }
    if (outResolved != NULL) *outResolved = resolved;
    if (outResolvedPath != NULL) *outResolvedPath = resolvedPath;
    if (outWasVirtual != NULL) *outWasVirtual = wasVirtual;
    if (outUsePrivatePrefix != NULL) *outUsePrivatePrefix = usePrivatePrefix;
    if (outUsedBackup != NULL) *outUsedBackup = usedBackup;
    return YES;
}

+ (NSDictionary *) pm_dictionaryWithContentsOfFile:(NSString *)path {
    const void *caller = __builtin_return_address(0);
    NSString *resolved = nil;
    BOOL usedBackup = NO;
    if (!ps_prepare_dict_url_for_load(path, caller, NULL, &resolved, NULL, NULL, &usedBackup)) {
        return nil;
    }
    NSDictionary *dict = PS_CALL_IN_INTERNAL_SCOPE(usedBackup, [self pm_dictionaryWithContentsOfFile:resolved]);
    return ps_sanitize_loaded_plist_dictionary(self, dict, resolved, caller);
}

+ (NSDictionary *) pm_dictionaryWithContentsOfURL:(NSURL *)url {
    const void *caller = __builtin_return_address(0);
    NSURL *resolved = nil;
    NSString *resolvedPath = nil;
    BOOL usedBackup = NO;
    if (!ps_prepare_dict_url_for_load(url, caller, &resolved, &resolvedPath, NULL, NULL, &usedBackup)) {
        return nil;
    }
    NSDictionary *dict = PS_CALL_IN_INTERNAL_SCOPE(usedBackup, [self pm_dictionaryWithContentsOfURL:resolved]);
    return ps_sanitize_loaded_plist_dictionary(self, dict, resolvedPath, caller);
}

+ (NSDictionary *) pm_dictionaryWithContentsOfURL:(NSURL *)url error:(NSError * __autoreleasing *)error {
    const void *caller = __builtin_return_address(0);
    NSURL *resolved = nil;
    NSString *resolvedPath = nil;
    BOOL wasVirtual = NO;
    BOOL usePrivatePrefix = NO;
    BOOL usedBackup = NO;
    if (!ps_prepare_dict_url_for_load(url, caller, &resolved, &resolvedPath, &wasVirtual, &usePrivatePrefix, &usedBackup)) {
        // Clear *error instead of populating an autoreleased NSError for hidden host paths so
        // manual/non-ARC callers that pass &strongVar directly do not over-release on exit.
        if (error != NULL) {
            *error = nil;
        }
        return nil;
    }
    NSError *localErr = nil;
    NSDictionary *dict = PS_CALL_IN_INTERNAL_SCOPE(
        usedBackup, [self pm_dictionaryWithContentsOfURL:resolved error:(error != NULL ? &localErr : NULL)]);
    if (dict == nil) {
        ps_assign_virtualized_nserror(error, localErr, usePrivatePrefix, wasVirtual, caller);
        return nil;
    }
    return ps_sanitize_loaded_plist_dictionary(self, dict, resolvedPath, caller);
}

- (instancetype) pm_dict_initWithContentsOfFile:(NSString *)path __attribute__((objc_method_family(init))) {
    const void *caller = __builtin_return_address(0);
    NSString *resolved = nil;
    BOOL usedBackup = NO;
    if (!ps_prepare_dict_url_for_load(path, caller, NULL, &resolved, NULL, NULL, &usedBackup)) {
        return nil;
    }
    NSDictionary *dict = nil;
    if (usedBackup) {
        pt_enter_internal_scope();
        dict = [self pm_dict_initWithContentsOfFile:resolved];
        pt_leave_internal_scope();
    } else {
        dict = [self pm_dict_initWithContentsOfFile:resolved];
    }
    if (dict == nil) {
        return nil;
    }
    return ps_sanitize_loaded_plist_dictionary([dict class], dict, resolved, caller);
}

- (instancetype) pm_dict_initWithContentsOfURL:(NSURL *)url __attribute__((objc_method_family(init))) {
    const void *caller = __builtin_return_address(0);
    NSURL *resolved = nil;
    NSString *resolvedPath = nil;
    BOOL usedBackup = NO;
    if (!ps_prepare_dict_url_for_load(url, caller, &resolved, &resolvedPath, NULL, NULL, &usedBackup)) {
        return nil;
    }
    NSDictionary *dict = nil;
    if (usedBackup) {
        pt_enter_internal_scope();
        dict = [self pm_dict_initWithContentsOfURL:resolved];
        pt_leave_internal_scope();
    } else {
        dict = [self pm_dict_initWithContentsOfURL:resolved];
    }
    if (dict == nil) {
        return nil;
    }
    return ps_sanitize_loaded_plist_dictionary([dict class], dict, resolvedPath, caller);
}

- (instancetype) pm_dict_initWithContentsOfURL:(NSURL *)url error:(NSError * __autoreleasing *)error __attribute__((objc_method_family(init))) {
    const void *caller = __builtin_return_address(0);
    NSURL *resolved = nil;
    NSString *resolvedPath = nil;
    BOOL wasVirtual = NO;
    BOOL usePrivatePrefix = NO;
    BOOL usedBackup = NO;
    if (!ps_prepare_dict_url_for_load(url, caller, &resolved, &resolvedPath, &wasVirtual, &usePrivatePrefix, &usedBackup)) {
        // Clear *error instead of populating an autoreleased NSError for hidden host paths so
        // manual/non-ARC callers that pass &strongVar directly do not over-release on exit.
        if (error != NULL) {
            *error = nil;
        }
        return nil;
    }
    NSError *localErr = nil;
    NSDictionary *dict = nil;
    if (usedBackup) {
        pt_enter_internal_scope();
        dict = [self pm_dict_initWithContentsOfURL:resolved error:(error != NULL ? &localErr : NULL)];
        pt_leave_internal_scope();
    } else {
        dict = [self pm_dict_initWithContentsOfURL:resolved error:(error != NULL ? &localErr : NULL)];
    }
    if (dict == nil) {
        ps_assign_virtualized_nserror(error, localErr, usePrivatePrefix, wasVirtual, caller);
        return nil;
    }
    return ps_sanitize_loaded_plist_dictionary([dict class], dict, resolvedPath, caller);
}

+ (id) pm_propertyListWithData:(NSData *)data options:(NSPropertyListReadOptions)opt format:(NSPropertyListFormat *)format error:(NSError **)error {
    id plist = [self pm_propertyListWithData:data options:opt format:format error:error];
    if ([plist isKindOfClass:[NSDictionary class]]) {
        NSDictionary *dict = (NSDictionary *)plist;
        BOOL isSysVer = pt_is_system_version_plist_dict(dict);
        BOOL isInfoPlist = (!isSysVer && pt_is_info_plist_dict(dict) && pt_info_dict_needs_sanitize(dict));
        BOOL isCodeRes = (!isSysVer && !isInfoPlist &&
                          ([dict[@"files"] isKindOfClass:[NSDictionary class]] ||
                           [dict[@"files2"] isKindOfClass:[NSDictionary class]] ||
                           [dict[@"rules"] isKindOfClass:[NSDictionary class]] ||
                           [dict[@"rules2"] isKindOfClass:[NSDictionary class]]));
        if ((isSysVer || isCodeRes || isInfoPlist) &&
            pt_is_bypass_enabled() &&
            !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
            BOOL wantMutableContainers = ((opt & (NSPropertyListMutableContainers | NSPropertyListMutableContainersAndLeaves)) != 0);
            if (isSysVer) {
                NSMutableDictionary *modified = ps_sanitized_system_version_mutable_dict(dict);
                if (!wantMutableContainers) {
                    return [modified copy];
                }
                return modified;
            }
            if (isCodeRes) {
                NSMutableDictionary *modified = pt_sanitize_code_resources_dict(dict, wantMutableContainers);
                if (modified != nil) {
                    if (!wantMutableContainers) {
                        return [modified copy];
                    }
                    return modified;
                }
            }
            if (isInfoPlist) {
                NSMutableDictionary *modified = pt_build_sanitized_mutable_info_dict(dict);
                if (modified != nil) {
                    if (!wantMutableContainers &&
                        [modified[@"CFBundleSupportedPlatforms"] isKindOfClass:[NSMutableArray class]]) {
                        modified[@"CFBundleSupportedPlatforms"] = [modified[@"CFBundleSupportedPlatforms"] copy];
                    }
                    return wantMutableContainers ? modified : [modified copy];
                }
            }
        }
    }
    return plist;
}

- (BOOL) pm_return_no {
    return NO;
}

static inline NSUInteger ps_spoofed_pi_cpu_cores(void) {
    uint32_t cores = pt_get_spoofed_cpu_cores();
    return (NSUInteger)(cores > 0 ? cores : 8);
}

static inline NSProcessInfoThermalState ps_spoofed_pi_thermal_state(void) {
    pt_shield_hit(PT_SHIELD_PROCESSINFO_THERMAL_SPOOF);
    return NSProcessInfoThermalStateNominal;
}

#define PS_DEF_PI_BYPASS_PAIR(retType, baseSel, swiftSel, spoofExpr) \
PS_DEF_BYPASS_GETTER(retType, baseSel, YES, spoofExpr) \
PS_DEF_BYPASS_GETTER(retType, swiftSel, YES, spoofExpr)

PS_DEF_PI_BYPASS_PAIR(BOOL, pm_isMacCatalystApp, pm_swift_isMacCatalystApp, NO)
PS_DEF_PI_BYPASS_PAIR(BOOL, pm_isiOSAppOnMac, pm_swift_isiOSAppOnMac, NO)
PS_DEF_PI_BYPASS_PAIR(NSUInteger, pm_pi_processorCount, pm_swift_pi_processorCount, ps_spoofed_pi_cpu_cores())
PS_DEF_PI_BYPASS_PAIR(NSUInteger, pm_pi_activeProcessorCount, pm_swift_pi_activeProcessorCount, ps_spoofed_pi_cpu_cores())

- (BOOL) pm_isiOSAppOnVision_no {
    return NO;
}

- (BOOL) pm_swift_isiOSAppOnVision_no {
    return NO;
}

#define PS_DEF_PI_MAC_CAT_AT_LEAST(selName) \
- (BOOL) selName:(NSOperatingSystemVersion)version { \
    if (ps_is_app_bypass_caller(__builtin_return_address(0))) { \
        return NO; \
    } \
    return [self selName:version]; \
}

PS_DEF_PI_MAC_CAT_AT_LEAST(pm_macCatalystVersionIsAtLeastVersion)
PS_DEF_PI_MAC_CAT_AT_LEAST(pm_swift_macCatalystVersionIsAtLeastVersion)

#define PS_DEF_PI_PHYSICAL_MEM(selName) \
- (unsigned long long) selName { \
    if (ps_is_app_bypass_caller(__builtin_return_address(0))) { \
        uint64_t mem = pt_get_spoofed_physical_memory(); \
        if (mem > 0) { \
            return (unsigned long long)mem; \
        } \
    } \
    return [self selName]; \
}

PS_DEF_PI_PHYSICAL_MEM(pm_pi_physicalMemory)
PS_DEF_PI_PHYSICAL_MEM(pm_swift_pi_physicalMemory)

__attribute__((visibility("hidden"))) BOOL ps_get_cached_ios_sysver(NSOperatingSystemVersion *outVer, NSString * __autoreleasing *outVerString) {
    const char *effBuild = NULL;
    const char *effVer = NULL;
    pt_get_effective_ios_version_and_build(&effVer, &effBuild);
    if (effVer != NULL && effVer[0] != '\0') {
        int maj = 0, min = 0, pat = 0;
        if (sscanf(effVer, "%d.%d.%d", &maj, &min, &pat) >= 1 && maj > 0) {
            if (outVer != NULL) {
                *outVer = (NSOperatingSystemVersion){ maj, min, pat };
            }
            if (outVerString != NULL) {
                NSString *verStr = [NSString stringWithUTF8String:effVer];
                if (effBuild != NULL && effBuild[0] != '\0') {
                    NSString *buildStr = [NSString stringWithUTF8String:effBuild];
                    *outVerString = [NSString stringWithFormat:@"Version %@ (Build %@)",
                                     verStr ?: @"18.3", buildStr ?: @"22D63"];
                } else {
                    *outVerString = [NSString stringWithFormat:@"Version %@", verStr ?: @"18.3"];
                }
            }
            return YES;
        }
    }
    static NSOperatingSystemVersion s_iosVer = {0, 0, 0};
    static BOOL s_hasParsedVer = NO;
    static NSString *s_fullVerString = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        pt_enter_internal_scope();
        @try {
            NSDictionary *sysVer = [NSDictionary dictionaryWithContentsOfFile:@"/System/Library/CoreServices/SystemVersion.plist"];
            NSString *verStr = nil;
            NSString *iosVer = sysVer[@"iOSSupportVersion"];
            if (!([iosVer isKindOfClass:[NSString class]] && iosVer.length > 0)) {
                const char *fallbackCStr = pt_get_spoofed_ios_version_cstr();
                if (fallbackCStr != NULL && fallbackCStr[0] != '\0') {
                    iosVer = [NSString stringWithUTF8String:fallbackCStr];
                }
            }
            if ([iosVer isKindOfClass:[NSString class]] && iosVer.length > 0) {
                verStr = [iosVer copy];
                NSArray<NSString *> *parts = [iosVer componentsSeparatedByString:@"."];
                if (parts.count >= 1) {
                    s_iosVer.majorVersion = [parts[0] integerValue];
                    s_iosVer.minorVersion = (parts.count >= 2) ? [parts[1] integerValue] : 0;
                    s_iosVer.patchVersion = (parts.count >= 3) ? [parts[2] integerValue] : 0;
                    s_hasParsedVer = (s_iosVer.majorVersion > 0);
                }
            }
            NSString *buildStr = sysVer[@"ProductBuildVersion"];
            if ([buildStr isKindOfClass:[NSString class]] && buildStr.length > 0) {
                char sanitizedBuild[64] = {0};
                if (pt_sanitize_ios_build_version_cstr(buildStr.UTF8String,
                                                       verStr.UTF8String,
                                                       sanitizedBuild,
                                                       sizeof(sanitizedBuild))) {
                    NSString *mapped = [NSString stringWithUTF8String:sanitizedBuild];
                    if (mapped.length > 0) {
                        buildStr = mapped;
                    }
                }
            } else {
                buildStr = nil;
            }
            if (verStr.length > 0) {
                s_fullVerString = (buildStr.length > 0)
                    ? [NSString stringWithFormat:@"Version %@ (Build %@)", verStr, buildStr]
                    : [NSString stringWithFormat:@"Version %@", verStr];
            }
        } @finally {
            pt_leave_internal_scope();
        }
    });
    if (outVer != NULL && s_hasParsedVer) {
        *outVer = s_iosVer;
    }
    if (outVerString != NULL) {
        *outVerString = s_fullVerString;
    }
    return s_hasParsedVer;
}

static NSString *ps_spoofed_os_version_string(NSProcessInfo *pi) {
    (void)pi;
    NSString *cached = nil;
    ps_get_cached_ios_sysver(NULL, &cached);
    if (cached.length > 0) {
        return cached;
    }
    const char *verC = NULL;
    const char *buildC = NULL;
    pt_get_effective_ios_version_and_build(&verC, &buildC);
    NSString *verStr = (verC != NULL && verC[0] != '\0')
        ? [NSString stringWithUTF8String:verC]
        : @"18.0";
    NSString *buildStr = (buildC != NULL && buildC[0] != '\0')
        ? [NSString stringWithUTF8String:buildC]
        : nil;
    if (buildStr.length > 0) {
        return [NSString stringWithFormat:@"Version %@ (Build %@)", verStr, buildStr];
    }
    return [NSString stringWithFormat:@"Version %@", verStr];
}

static BOOL ps_os_version_at_least(NSOperatingSystemVersion cur, NSOperatingSystemVersion target) {
    if (cur.majorVersion != target.majorVersion) {
        return cur.majorVersion > target.majorVersion;
    }
    if (cur.minorVersion != target.minorVersion) {
        return cur.minorVersion > target.minorVersion;
    }
    return cur.patchVersion >= target.patchVersion;
}

static NSString *ps_cached_bundle_executable_name(void) {
    static NSString *s_execName = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        id val = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleExecutable"];
        if ([val isKindOfClass:[NSString class]] && [(NSString *)val length] > 0) {
            s_execName = [(NSString *)val copy];
        }
    });
    return s_execName;
}

static NSString *ps_sanitize_process_name(NSString *orig) {
    if (orig.length > 0 &&
        ([orig rangeOfString:@"PlayCover" options:NSCaseInsensitiveSearch].location == NSNotFound) &&
        ([orig rangeOfString:@"MacOver" options:NSCaseInsensitiveSearch].location == NSNotFound) &&
        ([orig rangeOfString:@"PlayTools" options:NSCaseInsensitiveSearch].location == NSNotFound)) {
        return orig;
    }
    return ps_cached_bundle_executable_name() ?: orig;
}

#define PS_DEF_PI_OS_VER_STR(selName) \
- (NSString *) selName { \
    if (pt_is_bypass_enabled() && pt_is_processinfo_osver_app_caller(__builtin_return_address(0))) { \
        return ps_spoofed_os_version_string((NSProcessInfo *)self); \
    } \
    return PS_CALL_IN_INTERNAL_SCOPE(YES, [self selName]); \
}

#define PS_DEF_PI_OS_VER(selName) \
- (NSOperatingSystemVersion) selName { \
    if (pt_is_bypass_enabled() && pt_is_processinfo_osver_app_caller(__builtin_return_address(0))) { \
        NSOperatingSystemVersion ver = {0, 0, 0}; \
        if (ps_get_cached_ios_sysver(&ver, NULL)) { \
            return ver; \
        } \
    } \
    return PS_CALL_IN_INTERNAL_SCOPE(YES, [self selName]); \
}

#define PS_DEF_PI_OS_AT_LEAST(selName) \
- (BOOL) selName:(NSOperatingSystemVersion)version { \
    if (pt_is_bypass_enabled() && pt_is_processinfo_osver_app_caller(__builtin_return_address(0))) { \
        NSOperatingSystemVersion ver = {0, 0, 0}; \
        if (ps_get_cached_ios_sysver(&ver, NULL)) { \
            return ps_os_version_at_least(ver, version); \
        } \
    } \
    return PS_CALL_IN_INTERNAL_SCOPE(YES, [self selName:version]); \
}

#define PS_DEF_PI_PROCESS_NAME(selName) \
- (NSString *) selName { \
    NSString *orig = [self selName]; \
    if (ps_is_app_bypass_caller(__builtin_return_address(0))) { \
        return ps_sanitize_process_name(orig); \
    } \
    return orig; \
}

PS_DEF_PI_OS_VER_STR(pm_ps_operatingSystemVersionString)
PS_DEF_PI_OS_VER_STR(pm_ps_swift_operatingSystemVersionString)
PS_DEF_PI_OS_VER(pm_ps_operatingSystemVersion)
PS_DEF_PI_OS_VER(pm_ps_swift_operatingSystemVersion)
PS_DEF_PI_OS_AT_LEAST(pm_ps_isOperatingSystemAtLeastVersion)
PS_DEF_PI_OS_AT_LEAST(pm_ps_swift_isOperatingSystemAtLeastVersion)
PS_DEF_PI_PROCESS_NAME(pm_ps_processName)
PS_DEF_PI_PROCESS_NAME(pm_ps_swift_processName)
PS_DEF_PI_BYPASS_PAIR(BOOL, pm_ps_isLowPowerModeEnabled, pm_ps_swift_isLowPowerModeEnabled, NO)
PS_DEF_PI_BYPASS_PAIR(NSProcessInfoThermalState, pm_ps_thermalState, pm_ps_swift_thermalState, ps_spoofed_pi_thermal_state())


static BOOL ps_is_hidden_user_default_key(NSString *key) {
    if (key == nil || key.length == 0) {
        return NO;
    }
    if ([key isEqualToString:@"playtoolsKeymappingDisabledAt"]) {
        return YES;
    }
    const char *ckey = [key UTF8String];
    return (ckey != NULL && pt_is_hidden_macos_pref_key(ckey));
}

static NSDictionary<NSString *, id> *ps_sanitize_user_defaults_dict(NSDictionary<NSString *, id> *dict) {
    if (dict == nil || dict.count == 0) {
        return dict;
    }
    NSMutableDictionary<NSString *, id> *filtered = nil;
    for (NSString *k in dict) {
        if (pt_is_app_written_pref_key(k)) {
            continue;
        }
        id v = dict[k];
        if (ps_is_hidden_user_default_key(k) || pt_pref_value_leaks_host_user(v)) {
            if (filtered == nil) {
                filtered = [dict mutableCopy];
            }
            [filtered removeObjectForKey:k];
        }
    }
    return (filtered != nil) ? [filtered copy] : dict;
}

static NSString *ps_rewrite_app_group_domain_if_app(NSString *domain, BOOL isAppCaller) {
    if (isAppCaller && domain.length > 0) {
        CFStringRef rewritten = pt_rewrite_declared_app_group_pref_domain((__bridge CFStringRef)domain);
        if (rewritten != NULL) {
            return (__bridge_transfer NSString *)rewritten;
        }
    }
    return domain;
}

- (instancetype) pm_ps_ud_initWithSuiteName:(NSString *)suitename __attribute__((objc_method_family(init))) {
    NSString *effectiveSuite = ps_rewrite_app_group_domain_if_app(
        suitename, !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)));
    return [self pm_ps_ud_initWithSuiteName:effectiveSuite];
}

- (void) pm_ps_ud_setObject:(id)value forKey:(NSString *)defaultName {
    if (ps_is_app_bypass_caller(__builtin_return_address(0))) {
        if (value == nil) {
            pt_remove_app_written_pref_key(defaultName);
        } else {
            pt_note_app_written_pref_key(defaultName, value);
        }
    }
    [self pm_ps_ud_setObject:value forKey:defaultName];
}

- (void) pm_ps_ud_removeObjectForKey:(NSString *)defaultName {
    if (ps_is_app_bypass_caller(__builtin_return_address(0))) {
        pt_remove_app_written_pref_key(defaultName);
    }
    [self pm_ps_ud_removeObjectForKey:defaultName];
}

- (void) pm_ps_ud_setValue:(id)value forKey:(NSString *)key {
    if (ps_is_app_bypass_caller(__builtin_return_address(0))) {
        if (value == nil) {
            pt_remove_app_written_pref_key(key);
        } else {
            pt_note_app_written_pref_key(key, value);
        }
    }
    [self pm_ps_ud_setValue:value forKey:key];
}

- (void) pm_ps_ud_setBool:(BOOL)value forKey:(NSString *)defaultName {
    if (ps_is_app_bypass_caller(__builtin_return_address(0))) {
        pt_note_app_written_pref_key(defaultName, @(value));
    }
    [self pm_ps_ud_setBool:value forKey:defaultName];
}

- (void) pm_ps_ud_setInteger:(NSInteger)value forKey:(NSString *)defaultName {
    if (ps_is_app_bypass_caller(__builtin_return_address(0))) {
        pt_note_app_written_pref_key(defaultName, @(value));
    }
    [self pm_ps_ud_setInteger:value forKey:defaultName];
}

- (void) pm_ps_ud_setFloat:(float)value forKey:(NSString *)defaultName {
    if (ps_is_app_bypass_caller(__builtin_return_address(0))) {
        pt_note_app_written_pref_key(defaultName, @(value));
    }
    [self pm_ps_ud_setFloat:value forKey:defaultName];
}

- (void) pm_ps_ud_setDouble:(double)value forKey:(NSString *)defaultName {
    if (ps_is_app_bypass_caller(__builtin_return_address(0))) {
        pt_note_app_written_pref_key(defaultName, @(value));
    }
    [self pm_ps_ud_setDouble:value forKey:defaultName];
}

- (void) pm_ps_ud_setURL:(NSURL *)url forKey:(NSString *)defaultName {
    if (ps_is_app_bypass_caller(__builtin_return_address(0))) {
        if (url == nil) {
            pt_remove_app_written_pref_key(defaultName);
        } else {
            pt_note_app_written_pref_key(defaultName, url);
        }
    }
    [self pm_ps_ud_setURL:url forKey:defaultName];
}

- (void) pm_ps_ud_registerDefaults:(NSDictionary<NSString *, id> *)registrationDictionary {
    if (ps_is_app_bypass_caller(__builtin_return_address(0)) &&
        [registrationDictionary isKindOfClass:[NSDictionary class]]) {
        for (id k in registrationDictionary) {
            if ([k isKindOfClass:[NSString class]]) {
                pt_note_app_written_pref_key((NSString *)k, registrationDictionary[k]);
            }
        }
    }
    [self pm_ps_ud_registerDefaults:registrationDictionary];
}

- (id) pm_ps_objectForKey:(NSString *)defaultName {
    BOOL isAppCaller = ps_is_app_bypass_caller(__builtin_return_address(0));
    BOOL appOwned = isAppCaller && pt_is_app_written_pref_key(defaultName);
    if (isAppCaller && !appOwned && ps_is_hidden_user_default_key(defaultName)) {
        return nil;
    }
    id val = [self pm_ps_objectForKey:defaultName];
    if (isAppCaller && !appOwned && pt_pref_value_leaks_host_user(val)) {
        return nil;
    }
    return val;
}

- (BOOL) pm_ps_boolForKey:(NSString *)defaultName {
    if (ps_is_app_bypass_caller(__builtin_return_address(0)) &&
        !pt_is_app_written_pref_key(defaultName) &&
        ps_is_hidden_user_default_key(defaultName)) {
        return NO;
    }
    return [self pm_ps_boolForKey:defaultName];
}

- (NSInteger) pm_ps_integerForKey:(NSString *)defaultName {
    if (ps_is_app_bypass_caller(__builtin_return_address(0)) &&
        !pt_is_app_written_pref_key(defaultName) &&
        ps_is_hidden_user_default_key(defaultName)) {
        return 0;
    }
    return [self pm_ps_integerForKey:defaultName];
}

- (float) pm_ps_floatForKey:(NSString *)defaultName {
    if (ps_is_app_bypass_caller(__builtin_return_address(0)) &&
        !pt_is_app_written_pref_key(defaultName) &&
        ps_is_hidden_user_default_key(defaultName)) {
        return 0.0f;
    }
    return [self pm_ps_floatForKey:defaultName];
}

- (double) pm_ps_doubleForKey:(NSString *)defaultName {
    if (ps_is_app_bypass_caller(__builtin_return_address(0)) &&
        !pt_is_app_written_pref_key(defaultName) &&
        ps_is_hidden_user_default_key(defaultName)) {
        return 0.0;
    }
    return [self pm_ps_doubleForKey:defaultName];
}

#define PS_DEF_UD_OBJ_GETTER(retType, selName) \
- (retType) pm_ps_##selName:(NSString *)defaultName { \
    BOOL isAppCaller = ps_is_app_bypass_caller(__builtin_return_address(0)); \
    BOOL appOwned = isAppCaller && pt_is_app_written_pref_key(defaultName); \
    if (isAppCaller && !appOwned && ps_is_hidden_user_default_key(defaultName)) { \
        return nil; \
    } \
    retType val = [self pm_ps_##selName:defaultName]; \
    if (isAppCaller && !appOwned && pt_pref_value_leaks_host_user(val)) { \
        return nil; \
    } \
    return val; \
}

PS_DEF_UD_OBJ_GETTER(NSString *, stringForKey)
PS_DEF_UD_OBJ_GETTER(NSArray *, arrayForKey)
PS_DEF_UD_OBJ_GETTER(NSData *, dataForKey)
PS_DEF_UD_OBJ_GETTER(NSArray<NSString *> *, stringArrayForKey)
PS_DEF_UD_OBJ_GETTER(NSURL *, URLForKey)
#undef PS_DEF_UD_OBJ_GETTER

- (NSDictionary<NSString *, id> *) pm_ps_dictionaryForKey:(NSString *)defaultName {
    BOOL isAppCaller = ps_is_app_bypass_caller(__builtin_return_address(0));
    BOOL appOwned = isAppCaller && pt_is_app_written_pref_key(defaultName);
    if (isAppCaller && !appOwned && ps_is_hidden_user_default_key(defaultName)) {
        return nil;
    }
    NSDictionary<NSString *, id> *dict = [self pm_ps_dictionaryForKey:defaultName];
    if (dict != nil && isAppCaller && !appOwned) {
        return ps_sanitize_user_defaults_dict(dict);
    }
    return dict;
}

- (id) pm_ps_valueForKey:(NSString *)key {
    BOOL isAppCaller = ps_is_app_bypass_caller(__builtin_return_address(0));
    BOOL appOwned = isAppCaller && pt_is_app_written_pref_key(key);
    if (isAppCaller && !appOwned && ps_is_hidden_user_default_key(key)) {
        return nil;
    }
    id val = [self pm_ps_valueForKey:key];
    if (isAppCaller && !appOwned && pt_pref_value_leaks_host_user(val)) {
        return nil;
    }
    return val;
}

- (void) pm_ps_ud_addSuiteNamed:(NSString *)suiteName {
    NSString *effectiveSuite = ps_rewrite_app_group_domain_if_app(
        suiteName, !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)));
    [self pm_ps_ud_addSuiteNamed:effectiveSuite];
}

- (void) pm_ps_ud_removeSuiteNamed:(NSString *)suiteName {
    NSString *effectiveSuite = ps_rewrite_app_group_domain_if_app(
        suiteName, !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)));
    [self pm_ps_ud_removeSuiteNamed:effectiveSuite];
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
- (NSArray<NSString *> *) pm_ps_persistentDomainNames {
    NSArray<NSString *> *orig = [self pm_ps_persistentDomainNames];
    if (orig.count == 0 ||
        ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return orig;
    }
    BOOL bypassEnabled = pt_is_bypass_enabled();
    NSString *mainBid = [[NSBundle mainBundle] bundleIdentifier];
    NSMutableArray<NSString *> *filtered = [NSMutableArray arrayWithCapacity:orig.count];
    for (NSString *dom in orig) {
        CFStringRef unmappedRef = pt_unmap_app_group_pref_domain_cstr((__bridge CFStringRef)dom);
        if (unmappedRef != NULL) {
            NSString *unmapped = (__bridge_transfer NSString *)unmappedRef;
            if (![filtered containsObject:unmapped]) {
                [filtered addObject:unmapped];
            }
            continue;
        }
        if (!bypassEnabled ||
            (mainBid.length > 0 && [dom isEqualToString:mainBid]) ||
            [dom isEqualToString:@"Apple Global Domain"] ||
            [dom isEqualToString:@"NSGlobalDomain"]) {
            [filtered addObject:dom];
        }
    }
    return [filtered copy];
}
#pragma clang diagnostic pop

- (NSDictionary<NSString *, id> *) pm_ps_dictionaryRepresentation {
    NSDictionary<NSString *, id> *dict = [self pm_ps_dictionaryRepresentation];
    if (dict != nil && ps_is_app_bypass_caller(__builtin_return_address(0))) {
        return ps_sanitize_user_defaults_dict(dict);
    }
    return dict;
}

- (NSDictionary<NSString *, id> *) pm_ps_persistentDomainForName:(NSString *)domainName {
    BOOL isAppCaller = !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0));
    NSString *effDomain = ps_rewrite_app_group_domain_if_app(domainName, isAppCaller);
    NSDictionary<NSString *, id> *dict = [self pm_ps_persistentDomainForName:effDomain];
    if (dict != nil && pt_is_bypass_enabled() && isAppCaller) {
        return ps_sanitize_user_defaults_dict(dict);
    }
    return dict;
}

- (void) pm_ps_setPersistentDomain:(NSDictionary<NSString *, id> *)domain forName:(NSString *)domainName {
    BOOL isAppCaller = !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0));
    if (isAppCaller && pt_is_bypass_enabled() && [domain isKindOfClass:[NSDictionary class]]) {
        for (id k in domain) {
            if ([k isKindOfClass:[NSString class]]) {
                pt_note_app_written_pref_key((NSString *)k, domain[k]);
            }
        }
    }
    NSString *effDomain = ps_rewrite_app_group_domain_if_app(domainName, isAppCaller);
    [self pm_ps_setPersistentDomain:domain forName:effDomain];
}

- (void) pm_ps_removePersistentDomainForName:(NSString *)domainName {
    NSString *effDomain = ps_rewrite_app_group_domain_if_app(
        domainName, !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)));
    [self pm_ps_removePersistentDomainForName:effDomain];
}

- (NSDictionary<NSString *, id> *) pm_ps_volatileDomainForName:(NSString *)domainName {
    NSDictionary<NSString *, id> *dict = [self pm_ps_volatileDomainForName:domainName];
    if (dict != nil && ps_is_app_bypass_caller(__builtin_return_address(0))) {
        return ps_sanitize_user_defaults_dict(dict);
    }
    return dict;
}

static const void *ps_internal_overlay_tag_key(void) {
    static const void *s_key = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        s_key = (const void *)(uintptr_t)[PlaySettings pm_internalOverlayTagKeyAddress];
    });
    return s_key;
}

static BOOL ps_class_belongs_to_playtools_image(Class cls) {
    if (cls == Nil) {
        return NO;
    }
    static os_unfair_lock s_clsCacheLock = OS_UNFAIR_LOCK_INIT;
    static CFMutableDictionaryRef s_clsCache = NULL;
    os_unfair_lock_lock(&s_clsCacheLock);
    if (s_clsCache != NULL) {
        const void *cached = CFDictionaryGetValue(s_clsCache, (__bridge const void *)cls);
        if (cached != NULL) {
            os_unfair_lock_unlock(&s_clsCacheLock);
            return ((uintptr_t)cached == 2);
        }
    }
    os_unfair_lock_unlock(&s_clsCacheLock);

    static const char *s_ptPath = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        s_ptPath = dyld_image_path_containing_address((__bridge const void *)[PlayShadowLoader class]);
    });
    if (s_ptPath == NULL) {
        return NO;
    }
    const char *clsPath = dyld_image_path_containing_address((__bridge const void *)cls);
    if (clsPath == NULL) {
        Class superCls = class_getSuperclass(cls);
        if (superCls != Nil) {
            clsPath = dyld_image_path_containing_address((__bridge const void *)superCls);
        }
    }
    BOOL isPT = (clsPath != NULL && strcmp(clsPath, s_ptPath) == 0);

    os_unfair_lock_lock(&s_clsCacheLock);
    if (s_clsCache == NULL) {
        s_clsCache = CFDictionaryCreateMutable(kCFAllocatorDefault, 0, NULL, NULL);
    }
    if (s_clsCache != NULL && CFDictionaryGetCount(s_clsCache) < 4096) {
        CFDictionarySetValue(s_clsCache, (__bridge const void *)cls, (const void *)(uintptr_t)(isPT ? 2 : 1));
    }
    os_unfair_lock_unlock(&s_clsCacheLock);
    return isPT;
}

static BOOL ps_is_internal_playtools_view(UIView *view) {
    if (view == nil) {
        return NO;
    }
    const void *tagKey = ps_internal_overlay_tag_key();
    if (tagKey != NULL && objc_getAssociatedObject(view, tagKey) != nil) {
        return YES;
    }
    Class cls = object_getClass(view);
    if (ps_class_belongs_to_playtools_image(cls)) {
        return YES;
    }
    const char *cname = (cls != Nil) ? class_getName(cls) : NULL;
    if (cname != NULL && pt_is_hidden_objc_class(cname)) {
        return YES;
    }
    UIResponder *next = [view nextResponder];
    if ([next isKindOfClass:[UIViewController class]] &&
        ps_class_belongs_to_playtools_image(object_getClass(next))) {
        return YES;
    }
    return NO;
}

static BOOL ps_is_internal_playtools_window(UIWindow *window) {
    if (window == nil) {
        return NO;
    }
    if (ps_is_internal_playtools_view(window)) {
        return YES;
    }
    UIViewController *rootVC = window.rootViewController;
    if (rootVC != nil && ps_class_belongs_to_playtools_image(object_getClass(rootVC))) {
        return YES;
    }
    return NO;
}

static BOOL ps_is_internal_playtools_layer(CALayer *layer) {
    if (layer == nil) {
        return NO;
    }
    const void *tagKey = ps_internal_overlay_tag_key();
    if (tagKey != NULL && objc_getAssociatedObject(layer, tagKey) != nil) {
        return YES;
    }
    Class cls = object_getClass(layer);
    if (ps_class_belongs_to_playtools_image(cls)) {
        return YES;
    }
    const char *cname = (cls != Nil) ? class_getName(cls) : NULL;
    if (cname != NULL && pt_is_hidden_objc_class(cname)) {
        return YES;
    }
    id delegate = layer.delegate;
    if (delegate != nil) {
        if ([delegate isKindOfClass:[UIView class]] && ps_is_internal_playtools_view((UIView *)delegate)) {
            return YES;
        }
        if (ps_class_belongs_to_playtools_image(object_getClass(delegate))) {
            return YES;
        }
    }
    return NO;
}

static UIWindow *ps_first_non_internal_window(NSArray<UIWindow *> *windows) {
    UIWindow *firstNonInternal = nil;
    UIWindow *firstVisible = nil;
    for (UIWindow *win in windows) {
        if (ps_is_internal_playtools_window(win)) {
            continue;
        }
        if (firstNonInternal == nil) {
            firstNonInternal = win;
        }
        if (!win.isHidden) {
            if (firstVisible == nil) {
                firstVisible = win;
            }
            if (win.windowLevel == UIWindowLevelNormal) {
                return win;
            }
        }
    }
    return firstVisible ?: firstNonInternal;
}

static BOOL ps_is_hidden_gc_mouse_notification_name(NSNotificationName name) {
    if (![name isKindOfClass:[NSString class]] || name.length == 0) {
        return NO;
    }
    return ([name isEqualToString:@"GCMouseDidConnectNotification"] ||
            [name isEqualToString:@"GCMouseDidDisconnectNotification"] ||
            [name isEqualToString:@"GCMouseDidBecomeCurrentNotification"] ||
            [name isEqualToString:@"GCMouseDidStopBeingCurrentNotification"]);
}

static BOOL ps_is_hidden_gc_input_notification_name(NSNotificationName name) {
    if (![name isKindOfClass:[NSString class]] || name.length == 0) {
        return NO;
    }
    return (ps_is_hidden_gc_mouse_notification_name(name) ||
            [name isEqualToString:@"GCKeyboardDidConnectNotification"] ||
            [name isEqualToString:@"GCKeyboardDidDisconnectNotification"]);
}

static BOOL ps_is_hidden_gc_mouse_object(id obj) {
    if (obj == nil) {
        return NO;
    }
    Class mouseCls = objc_getClass("GCMouse");
    return (mouseCls != Nil && [obj isKindOfClass:mouseCls]);
}

static BOOL ps_is_hidden_gc_input_object(id obj) {
    if (obj == nil) {
        return NO;
    }
    if (ps_is_hidden_gc_mouse_object(obj)) {
        return YES;
    }
    Class keyCls = objc_getClass("GCKeyboard");
    if (keyCls != Nil && [obj isKindOfClass:keyCls]) {
        return YES;
    }
    return NO;
}

static BOOL ps_should_disable_builtin_mouse_events(void) {
    return (![PTSafeMode isActive] && [[PlaySettings shared] disableBuiltinMouse]);
}

static _Thread_local int s_ps_bridged_popover_orient_depth = 0;

static BOOL ps_is_status_bar_orientation_notification_name(NSNotificationName name) {
    if (![name isKindOfClass:[NSString class]] || name.length == 0) {
        return NO;
    }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    return ([name isEqualToString:UIApplicationWillChangeStatusBarOrientationNotification] ||
            [name isEqualToString:UIApplicationDidChangeStatusBarOrientationNotification]);
#pragma clang diagnostic pop
}

static BOOL ps_is_bridged_scene_notification_name(NSNotificationName name) {
    if (![name isKindOfClass:[NSString class]] || name.length == 0) {
        return NO;
    }
    return ([name isEqualToString:UISceneWillConnectNotification] ||
            [name isEqualToString:UISceneDidDisconnectNotification] ||
            [name isEqualToString:UISceneDidActivateNotification] ||
            [name isEqualToString:UISceneWillDeactivateNotification] ||
            [name isEqualToString:UISceneWillEnterForegroundNotification] ||
            [name isEqualToString:UISceneDidEnterBackgroundNotification]);
}

static BOOL ps_is_non_application_bridged_scene_session(id session) {
    if (session == nil) {
        return NO;
    }
    SEL roleSel = @selector(role);
    if (![session respondsToSelector:roleSel]) {
        return NO;
    }
    id role = ((id (*)(id, SEL))objc_msgSend)(session, roleSel);
    if (![role isKindOfClass:[NSString class]] || [(NSString *)role length] == 0) {
        return NO;
    }
    NSString *roleStr = (NSString *)role;
    if ([roleStr isEqualToString:UIWindowSceneSessionRoleApplication]) {
        return NO;
    }
    if ([roleStr isEqualToString:UIWindowSceneSessionRoleExternalDisplayNonInteractive]) {
        return NO;
    }
    return YES;
}

static BOOL ps_is_non_application_bridged_scene(id obj) {
    if (obj == nil) {
        return NO;
    }
    Class sceneCls = objc_getClass("UIScene");
    if (sceneCls != Nil && [obj isKindOfClass:sceneCls]) {
        SEL sessionSel = @selector(session);
        if ([obj respondsToSelector:sessionSel]) {
            id session = ((id (*)(id, SEL))objc_msgSend)(obj, sessionSel);
            return ps_is_non_application_bridged_scene_session(session);
        }
    }
    return NO;
}

static BOOL ps_is_non_application_bridged_window(UIWindow *win) {
    if (win == nil) {
        return NO;
    }
    if (ps_is_non_application_bridged_scene(win.windowScene)) {
        return YES;
    }
    const char *cname = class_getName(object_getClass(win));
    if (cname != NULL &&
        (strstr(cname, "BridgedPresentation") != NULL ||
         strstr(cname, "PopoverWindow") != NULL)) {
        return YES;
    }
    return NO;
}

static BOOL ps_is_filtered_notification_name(NSNotificationName name) {
    if (name == nil) {
        return YES;
    }
    if (ps_is_bridged_scene_notification_name(name) ||
        ps_is_status_bar_orientation_notification_name(name)) {
        return ![PTSafeMode isActive];
    }
    if (ps_is_hidden_gc_mouse_notification_name(name)) {
        return (pt_is_bypass_enabled() || ps_should_disable_builtin_mouse_events());
    }
    return (pt_is_bypass_enabled() &&
            ([name hasPrefix:@"NSWindow"] ||
             [name hasPrefix:@"NSApplication"] ||
             [name isEqualToString:UIWindowDidBecomeKeyNotification] ||
             [name isEqualToString:UIWindowDidResignKeyNotification] ||
             [name isEqualToString:UIWindowDidBecomeVisibleNotification] ||
             [name isEqualToString:UIWindowDidBecomeHiddenNotification] ||
             [name isEqualToString:NSProcessInfoThermalStateDidChangeNotification] ||
             ps_is_hidden_gc_input_notification_name(name)));
}

static BOOL ps_is_appkit_window_or_app_object(id obj) {
    if (obj == nil) {
        return NO;
    }
    Class cls = object_getClass(obj);
    while (cls != Nil) {
        const char *cname = class_getName(cls);
        if (cname != NULL &&
            (strcmp(cname, "NSWindow") == 0 ||
             strcmp(cname, "NSApplication") == 0 ||
             strcmp(cname, "NSPanel") == 0 ||
             strcmp(cname, "UINSWindow") == 0 ||
             strcmp(cname, "UINSApplication") == 0)) {
            return YES;
        }
        cls = class_getSuperclass(cls);
    }
    return NO;
}

static BOOL ps_should_suppress_notification_for_app(NSNotification *note) {
    if (note == nil) {
        return NO;
    }
    NSNotificationName name = note.name;
    if (![PTSafeMode isActive] &&
        ps_is_bridged_scene_notification_name(name) &&
        ps_is_non_application_bridged_scene(note.object)) {
        return YES;
    }
    if (![PTSafeMode isActive] &&
        ps_is_status_bar_orientation_notification_name(name) &&
        s_ps_bridged_popover_orient_depth > 0) {
        return YES;
    }
    BOOL bypass = pt_is_bypass_enabled();
    if ((bypass || ps_should_disable_builtin_mouse_events()) &&
        (ps_is_hidden_gc_mouse_notification_name(name) || ps_is_hidden_gc_mouse_object(note.object))) {
        pt_shield_hit(PT_SHIELD_GC_MOUSE_KBD_CLOAK);
        return YES;
    }
    if (!bypass) {
        return NO;
    }
    if (ps_is_hidden_gc_input_notification_name(name) ||
        ps_is_hidden_gc_input_object(note.object)) {
        pt_shield_hit(PT_SHIELD_GC_MOUSE_KBD_CLOAK);
        return YES;
    }
    if (name == nil) {
        return NO;
    }
    if ([name hasPrefix:@"NSWindow"] || [name hasPrefix:@"NSApplication"]) {
        return ps_is_appkit_window_or_app_object(note.object);
    }
    if ([name isEqualToString:NSProcessInfoThermalStateDidChangeNotification]) {
        return (note.object == nil || note.object == [NSProcessInfo processInfo]);
    }
    if ([name isEqualToString:UIWindowDidBecomeKeyNotification] ||
        [name isEqualToString:UIWindowDidResignKeyNotification] ||
        [name isEqualToString:UIWindowDidBecomeVisibleNotification] ||
        [name isEqualToString:UIWindowDidBecomeHiddenNotification]) {
        id obj = note.object;
        if ([obj isKindOfClass:[UIWindow class]] && ps_is_internal_playtools_window((UIWindow *)obj)) {
            return YES;
        }
    }
    return NO;
}

static BOOL ps_hide_view_pred(id obj, const void *ctx) {
    (void)ctx;
    return ps_is_internal_playtools_view((UIView *)obj);
}

static BOOL ps_hide_layer_pred(id obj, const void *ctx) {
    (void)ctx;
    return ps_is_internal_playtools_layer((CALayer *)obj);
}

static BOOL ps_hide_window_pred(id obj, const void *ctx) {
    (void)ctx;
    return ps_is_internal_playtools_window((UIWindow *)obj);
}

- (NSArray<__kindof UIView *> *) pm_ps_subviews {
    return ps_filter_nsarray_lazy([self pm_ps_subviews], __builtin_return_address(0), ps_hide_view_pred, NULL);
}

- (NSArray<CALayer *> *) pm_ps_layer_sublayers {
    return ps_filter_nsarray_lazy([self pm_ps_layer_sublayers], __builtin_return_address(0), ps_hide_layer_pred, NULL);
}

static NSArray<UIWindow *> *ps_filter_windows_array(NSArray<UIWindow *> *orig, const void *caller) {
    return ps_filter_nsarray_lazy(orig, caller, ps_hide_window_pred, NULL);
}

- (NSArray<UIWindow *> *) pm_ps_app_windows {
    return ps_filter_windows_array([self pm_ps_app_windows], __builtin_return_address(0));
}

- (NSArray<UIWindow *> *) pm_ps_scene_windows {
    return ps_filter_windows_array([self pm_ps_scene_windows], __builtin_return_address(0));
}

- (UIWindow *) pm_ps_app_keyWindow {
    UIWindow *orig = [self pm_ps_app_keyWindow];
    if (orig != nil && pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)) &&
        ps_is_internal_playtools_window(orig)) {
        return ps_first_non_internal_window([self pm_ps_app_windows]);
    }
    return orig;
}

- (UIWindow *) pm_ps_scene_keyWindow {
    UIWindow *orig = [self pm_ps_scene_keyWindow];
    if (orig != nil && pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)) &&
        ps_is_internal_playtools_window(orig)) {
        return ps_first_non_internal_window([self pm_ps_scene_windows]);
    }
    return orig;
}

- (BOOL) pm_ps_window_isKeyWindow {
    BOOL orig = [self pm_ps_window_isKeyWindow];
    if (!pt_is_bypass_enabled() ||
        ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return orig;
    }
    UIWindow *win = (UIWindow *)self;
    if (ps_is_internal_playtools_window(win)) {
        return NO;
    }
    if (!orig) {
        UIWindowScene *scene = win.windowScene;
        UIWindow *actualKey = nil;
        NSArray<UIWindow *> *allWindows = nil;
        if (scene != nil) {
            if ([scene respondsToSelector:@selector(keyWindow)]) {
                actualKey = scene.keyWindow;
            }
            allWindows = scene.windows;
        } else {
            UIApplication *app = [UIApplication sharedApplication];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
            actualKey = app.keyWindow;
            allWindows = app.windows;
#pragma clang diagnostic pop
        }
        if (actualKey != nil && ps_is_internal_playtools_window(actualKey)) {
            UIWindow *fallback = ps_first_non_internal_window(allWindows);
            if (fallback == win) {
                return YES;
            }
        }
    }
    return orig;
}

static BOOL ps_should_filter_nc_observer(NSNotificationName name, id obj, const void *caller) {
    BOOL bypass = pt_is_bypass_enabled();
    BOOL filterBridgedScene = (![PTSafeMode isActive] &&
                               (name == nil ||
                                ps_is_bridged_scene_notification_name(name) ||
                                ps_is_status_bar_orientation_notification_name(name) ||
                                ps_is_non_application_bridged_scene(obj)));
    return ((bypass || ps_should_disable_builtin_mouse_events() || filterBridgedScene) &&
            !ps_is_effective_system_or_playtools_caller(caller) &&
            (filterBridgedScene ||
             ps_is_filtered_notification_name(name) ||
             (bypass ? ps_is_hidden_gc_input_object(obj) : ps_is_hidden_gc_mouse_object(obj))));
}

- (id<NSObject>) pm_ps_nc_addObserverForName:(NSNotificationName)name
                                      object:(id)obj
                                       queue:(NSOperationQueue *)queue
                                  usingBlock:(void (^)(NSNotification * _Nonnull))block {
    if (block != nil && ps_should_filter_nc_observer(name, obj, __builtin_return_address(0))) {
        void (^origBlock)(NSNotification * _Nonnull) = [block copy];
        if (queue != nil && ![PTSafeMode isActive] &&
            (name == nil || ps_is_status_bar_orientation_notification_name(name))) {
            void (^wrappedAsyncBlock)(NSNotification * _Nonnull) = ^(NSNotification * _Nonnull note) {
                if (ps_should_suppress_notification_for_app(note)) {
                    return;
                }
                [queue addOperationWithBlock:^{
                    origBlock(note);
                }];
            };
            return [self pm_ps_nc_addObserverForName:name object:obj queue:nil usingBlock:wrappedAsyncBlock];
        }
        void (^wrappedBlock)(NSNotification * _Nonnull) = ^(NSNotification * _Nonnull note) {
            if (ps_should_suppress_notification_for_app(note)) {
                return;
            }
            origBlock(note);
        };
        return [self pm_ps_nc_addObserverForName:name object:obj queue:queue usingBlock:wrappedBlock];
    }
    return [self pm_ps_nc_addObserverForName:name object:obj queue:queue usingBlock:block];
}

- (void) pm_ps_nc_addObserver:(id)observer
                     selector:(SEL)aSelector
                         name:(NSNotificationName)aName
                       object:(id)anObject {
    if (observer != nil &&
        aSelector != NULL &&
        ![observer isKindOfClass:[PSNotifFilterProxy class]] &&
        ps_should_filter_nc_observer(aName, anObject, __builtin_return_address(0))) {
        PSNotifFilterProxy *proxy = [[PSNotifFilterProxy alloc] init];
        proxy.target = observer;
        proxy.action = aSelector;
        proxy.center = (NSNotificationCenter *)self;
        proxy.filterName = aName;
        proxy.filterObjectPtr = (uintptr_t)(__bridge const void *)anObject;
        proxy.hasFilterObject = (anObject != nil);
        os_unfair_lock_lock(&s_ps_notif_proxy_lock);
        NSMutableArray<PSNotifFilterProxy *> *proxies = objc_getAssociatedObject(observer, &kPSNotifProxyAssocKey);
        if (proxies == nil) {
            proxies = [NSMutableArray arrayWithCapacity:2];
            objc_setAssociatedObject(observer, &kPSNotifProxyAssocKey, proxies, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        [proxies addObject:proxy];
        os_unfair_lock_unlock(&s_ps_notif_proxy_lock);
        [self pm_ps_nc_addObserver:proxy selector:@selector(handleNotification:) name:aName object:anObject];
        return;
    }
    [self pm_ps_nc_addObserver:observer selector:aSelector name:aName object:anObject];
}

- (void) pm_ps_nc_removeObserver:(id)observer {
    if (observer != nil && ![observer isKindOfClass:[PSNotifFilterProxy class]]) {
        NSMutableArray<PSNotifFilterProxy *> *toRemove = nil;
        os_unfair_lock_lock(&s_ps_notif_proxy_lock);
        NSMutableArray<PSNotifFilterProxy *> *proxies = objc_getAssociatedObject(observer, &kPSNotifProxyAssocKey);
        if (proxies.count > 0) {
            for (NSInteger i = (NSInteger)proxies.count - 1; i >= 0; i--) {
                PSNotifFilterProxy *p = proxies[(NSUInteger)i];
                if (p.center == (NSNotificationCenter *)self || p.center == nil) {
                    if (toRemove == nil) toRemove = [NSMutableArray array];
                    [toRemove addObject:p];
                    [proxies removeObjectAtIndex:(NSUInteger)i];
                }
            }
        }
        os_unfair_lock_unlock(&s_ps_notif_proxy_lock);
        for (PSNotifFilterProxy *p in toRemove) {
            p.center = nil;
            [self pm_ps_nc_removeObserver:p];
        }
    }
    [self pm_ps_nc_removeObserver:observer];
}

- (void) pm_ps_nc_removeObserver:(id)observer name:(NSNotificationName)aName object:(id)anObject {
    if (observer != nil && ![observer isKindOfClass:[PSNotifFilterProxy class]]) {
        NSMutableArray<PSNotifFilterProxy *> *toRemove = nil;
        NSMutableArray<PSNotifFilterProxy *> *toForwardPartial = nil;
        uintptr_t objPtr = (uintptr_t)(__bridge const void *)anObject;
        os_unfair_lock_lock(&s_ps_notif_proxy_lock);
        NSMutableArray<PSNotifFilterProxy *> *proxies = objc_getAssociatedObject(observer, &kPSNotifProxyAssocKey);
        if (proxies.count > 0) {
            for (NSInteger i = (NSInteger)proxies.count - 1; i >= 0; i--) {
                PSNotifFilterProxy *p = proxies[(NSUInteger)i];
                if (p.center != (NSNotificationCenter *)self && p.center != nil) {
                    continue;
                }
                BOOL exactName = (aName == nil || (p.filterName != nil && [p.filterName isEqualToString:aName]));
                BOOL exactObj = (anObject == nil || (p.hasFilterObject && p.filterObjectPtr == objPtr));
                if (exactName && exactObj) {
                    if (toRemove == nil) toRemove = [NSMutableArray array];
                    [toRemove addObject:p];
                    [proxies removeObjectAtIndex:(NSUInteger)i];
                } else if ((p.filterName == nil || exactName) && (!p.hasFilterObject || exactObj)) {
                    // Wildcard observer (name == nil or object == nil) partially unsubscribing a specific name/object.
                    if (toForwardPartial == nil) toForwardPartial = [NSMutableArray array];
                    [toForwardPartial addObject:p];
                }
            }
        }
        os_unfair_lock_unlock(&s_ps_notif_proxy_lock);
        for (PSNotifFilterProxy *p in toRemove) {
            p.center = nil;
            [self pm_ps_nc_removeObserver:p name:aName object:anObject];
        }
        for (PSNotifFilterProxy *p in toForwardPartial) {
            [self pm_ps_nc_removeObserver:p name:aName object:anObject];
        }
    }
    [self pm_ps_nc_removeObserver:observer name:aName object:anObject];
}

PS_DEF_BYPASS_GETTER(id, pm_ps_scene_titlebar, YES, nil)
PS_DEF_BYPASS_GETTER(id, pm_ps_scene_sizeRestrictions, YES, nil)

+ (NSString *) pm_ps_tz_timeZoneDataVersion {
    if (ps_is_app_bypass_caller(__builtin_return_address(0)) && pt_is_compat13_7_active()) {
        return @"2020a";
    }
    return [self pm_ps_tz_timeZoneDataVersion];
}

PS_DEF_BYPASS_GETTER(BOOL, pm_ps_app_supportsMultipleScenes, ps_is_iphone_device_model(), NO)

- (NSSet<UIScene *> *) pm_ps_app_connectedScenes {
    NSSet<UIScene *> *orig = [self pm_ps_app_connectedScenes];
    if (orig.count == 0 ||
        [PTSafeMode isActive] ||
        ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return orig;
    }
    NSMutableSet<UIScene *> *filtered = nil;
    for (UIScene *scene in orig) {
        if (ps_is_non_application_bridged_scene(scene)) {
            if (filtered == nil) {
                filtered = [NSMutableSet setWithCapacity:orig.count];
                for (UIScene *prev in orig) {
                    if (prev == scene) break;
                    [filtered addObject:prev];
                }
            }
        } else if (filtered != nil) {
            [filtered addObject:scene];
        }
    }
    return filtered ?: orig;
}

- (NSSet<UISceneSession *> *) pm_ps_app_openSessions {
    NSSet<UISceneSession *> *orig = [self pm_ps_app_openSessions];
    if (orig.count == 0 ||
        [PTSafeMode isActive] ||
        ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return orig;
    }
    NSMutableSet<UISceneSession *> *filtered = nil;
    for (UISceneSession *session in orig) {
        if (ps_is_non_application_bridged_scene_session(session)) {
            if (filtered == nil) {
                filtered = [NSMutableSet setWithCapacity:orig.count];
                for (UISceneSession *prev in orig) {
                    if (prev == session) break;
                    [filtered addObject:prev];
                }
            }
        } else if (filtered != nil) {
            [filtered addObject:session];
        }
    }
    return filtered ?: orig;
}

- (void) pm_ps_app_requestSceneSessionDestruction:(id)sceneSession
                                          options:(id)options
                                     errorHandler:(void (^)(NSError * _Nonnull))errorHandler {
    if (![PTSafeMode isActive] &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)) &&
        ps_is_non_application_bridged_scene_session(sceneSession)) {
        return;
    }
    [self pm_ps_app_requestSceneSessionDestruction:sceneSession
                                           options:options
                                      errorHandler:errorHandler];
}

- (id) pm_ps_popoverHostMac_createPopoverWithConfiguration:(id)config {
    if (![PTSafeMode isActive]) {
        s_ps_bridged_popover_orient_depth++;
        @try {
            return [self pm_ps_popoverHostMac_createPopoverWithConfiguration:config];
        } @finally {
            s_ps_bridged_popover_orient_depth--;
        }
    }
    return [self pm_ps_popoverHostMac_createPopoverWithConfiguration:config];
}

- (void) pm_ps_window_rotateToOrientation:(NSInteger)orientation
                          updateStatusBar:(BOOL)updateStatusBar
                                 duration:(double)duration
                            skipCallbacks:(BOOL)skipCallbacks {
    if (![PTSafeMode isActive] &&
        [self isKindOfClass:[UIWindow class]] &&
        ps_is_non_application_bridged_window((UIWindow *)self)) {
        s_ps_bridged_popover_orient_depth++;
        @try {
            [self pm_ps_window_rotateToOrientation:orientation
                                   updateStatusBar:updateStatusBar
                                          duration:duration
                                     skipCallbacks:skipCallbacks];
        } @finally {
            s_ps_bridged_popover_orient_depth--;
        }
        return;
    }
    [self pm_ps_window_rotateToOrientation:orientation
                           updateStatusBar:updateStatusBar
                                  duration:duration
                             skipCallbacks:skipCallbacks];
}

- (void) pm_ps_app_setStatusBarOrientation:(UIInterfaceOrientation)toOrientation
                           fromOrientation:(UIInterfaceOrientation)fromOrientation
                               windowScene:(id)windowScene
                       animationParameters:(id)params
                               updateBlock:(id)updateBlock {
    if (![PTSafeMode isActive] && ps_is_non_application_bridged_scene(windowScene)) {
        s_ps_bridged_popover_orient_depth++;
        @try {
            [self pm_ps_app_setStatusBarOrientation:toOrientation
                                    fromOrientation:fromOrientation
                                        windowScene:windowScene
                                animationParameters:params
                                        updateBlock:updateBlock];
        } @finally {
            s_ps_bridged_popover_orient_depth--;
        }
        return;
    }
    [self pm_ps_app_setStatusBarOrientation:toOrientation
                            fromOrientation:fromOrientation
                                windowScene:windowScene
                        animationParameters:params
                                updateBlock:updateBlock];
}

- (id) pm_ps_menuBuilder_menuForIdentifier:(NSString *)identifier {
    if (identifier.length > 0 &&
        pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)) &&
        [identifier hasPrefix:@"com.apple.menu.application.ext"]) {
        return nil;
    }
    return [self pm_ps_menuBuilder_menuForIdentifier:identifier];
}

static NSDictionary *ps_sanitize_process_environment(NSDictionary *orig) {
    BOOL bypass = pt_is_bypass_enabled();
    if (!bypass) {
        return orig ?: @{};
    }
    const char *vh = pt_get_virtual_home_cstr();
    const char *vt = pt_get_virtual_tmpdir_cstr();
    NSMutableDictionary *sanitized = [NSMutableDictionary dictionaryWithCapacity:orig.count];
    if (orig != nil) {
        [orig enumerateKeysAndObjectsUsingBlock:^(id keyObj, id valObj, BOOL *stop) {
            (void)stop;
            if (![keyObj isKindOfClass:[NSString class]]) {
                return;
            }
            NSString *key = (NSString *)keyObj;
            const char *keyCStr = [key UTF8String];
            if (keyCStr == NULL || keyCStr[0] == '\0') {
                return;
            }
            NSString *valStr = [valObj isKindOfClass:[NSString class]] ? (NSString *)valObj : [valObj description];
            const char *valCStr = (valStr != nil) ? [valStr UTF8String] : "";
            const char *rewritten = NULL;
            pt_env_entry_action_t act = pt_resolve_env_entry(
                keyCStr, valCStr, YES, bypass, vh, vt, &rewritten);
            if (act == PT_ENV_ENTRY_REWRITE && rewritten != NULL) {
                NSString *rewrittenStr = [NSString stringWithUTF8String:rewritten];
                if (rewrittenStr != nil) {
                    sanitized[key] = rewrittenStr;
                }
            } else if (act == PT_ENV_ENTRY_KEEP && valStr != nil) {
                sanitized[key] = valStr;
            }
        }];
    }
    return [sanitized copy];
}

#define PS_DEF_PI_ENV(selName) \
- (NSDictionary *) selName { \
    NSDictionary *orig = [self selName]; \
    if (ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) { \
        return orig ?: @{}; \
    } \
    return ps_sanitize_process_environment(orig); \
}

PS_DEF_PI_ENV(pm_environment)
PS_DEF_PI_ENV(pm_swift_environment)

PS_DEF_PI_BYPASS_PAIR(NSString *, pm_hostName, pm_swift_hostName, pt_get_spoofed_device_is_ipad() ? @"iPad.local" : @"iPhone.local")
PS_DEF_PI_BYPASS_PAIR(NSString *, pm_userName, pm_swift_userName, @"mobile")
PS_DEF_PI_BYPASS_PAIR(NSString *, pm_fullUserName, pm_swift_fullUserName, @"Mobile User")
PS_DEF_PI_BYPASS_PAIR(NSString *, pm_ps_userHomeDirectory, pm_ps_swift_userHomeDirectory,
                       ps_cstr_or_default_nsstring(pt_get_virtual_home_cstr(), @"/var/mobile"))

static NSArray<NSString *> *ps_sanitize_process_arguments(NSArray<NSString *> *orig) {
    NSUInteger count = orig.count;
    if (count == 0) {
        return orig;
    }
    NSMutableArray<NSString *> *modified = [NSMutableArray arrayWithCapacity:count];
    BOOL changed = NO;
    for (NSUInteger i = 0; i < count; i++) {
        NSString *item = orig[i];
        const char *cstr = [item isKindOfClass:[NSString class]] ? [item UTF8String] : NULL;
        if (i == 0) {
            if (cstr != NULL && cstr[0] != '\0') {
                const char *sanitized = pt_sanitize_image_path_for_cstr(cstr);
                if (sanitized != NULL && sanitized[0] != '\0') {
                    NSString *sanitizedStr = [NSString stringWithUTF8String:sanitized];
                    if (sanitizedStr != nil && ![sanitizedStr isEqualToString:item]) {
                        [modified addObject:sanitizedStr];
                        changed = YES;
                        continue;
                    }
                }
            }
            [modified addObject:item];
            continue;
        }
        const char *nextCstr = NULL;
        if (i + 1 < count && [orig[i + 1] isKindOfClass:[NSString class]]) {
            nextCstr = [orig[i + 1] UTF8String];
        }
        int skip = pt_macos_launch_arg_skip_count(cstr, nextCstr);
        if (skip > 0) {
            changed = YES;
            if (skip == 2 && i + 1 < count) {
                i++;
            }
            continue;
        }
        [modified addObject:item];
    }
    return changed ? [modified copy] : orig;
}

#define PS_DEF_PI_ARGS(selName) \
- (NSArray<NSString *> *) selName { \
    NSArray<NSString *> *orig = [self selName]; \
    if (orig.count > 0 && ps_is_app_bypass_caller(__builtin_return_address(0))) { \
        return ps_sanitize_process_arguments(orig); \
    } \
    return orig; \
}

PS_DEF_PI_ARGS(pm_arguments)
PS_DEF_PI_ARGS(pm_swift_arguments)

// Class methods

+ (BOOL) pm_clsm_return_no {
    return NO;
}

+ (UIImage *) pm_ps_uiimage_priv_systemImageNamed:(NSString *)name
                                withConfiguration:(UIImageConfiguration *)configuration
                                     allowPrivate:(BOOL)allowPrivate {
    if (name.length > 0 &&
        pt_should_hide_sf_symbol_for_caller([name UTF8String], __builtin_return_address(0))) {
        return nil;
    }
    return [self pm_ps_uiimage_priv_systemImageNamed:name
                                   withConfiguration:configuration
                                        allowPrivate:allowPrivate];
}

PS_DEF_PI_BYPASS_PAIR(NSOperatingSystemVersion, pm_macCatalystVersion, pm_swift_macCatalystVersion, ((NSOperatingSystemVersion){ 0, 0, 0 }))

- (Class) pm_swift_pi_class {
    if (pt_is_compat13_7_active() && ps_is_app_bypass_caller(__builtin_return_address(0))) {
        return [NSProcessInfo class];
    }
    return [self pm_swift_pi_class];
}

- (BOOL) pm_swift_pi_isMemberOfClass:(Class)aClass {
    if (pt_is_compat13_7_active() && ps_is_app_bypass_caller(__builtin_return_address(0))) {
        return (aClass == [NSProcessInfo class]);
    }
    return [self pm_swift_pi_isMemberOfClass:aClass];
}

#define PS_DEF_SWIFT_PI_DESC(selName) \
- (NSString *) selName { \
    if (pt_is_compat13_7_active() && ps_is_app_bypass_caller(__builtin_return_address(0))) { \
        return [NSString stringWithFormat:@"<NSProcessInfo: %p>", (const void *)self]; \
    } \
    return [self selName]; \
}

PS_DEF_SWIFT_PI_DESC(pm_swift_pi_description)
PS_DEF_SWIFT_PI_DESC(pm_swift_pi_debugDescription)

@end

static _Atomic bool s_ps_dynamic_hooks_ready = false;
static _Atomic bool s_ps_bypass_dynamic_hooks_enabled = false;

static void ps_register_safe_false_cf_imp(Class cls, SEL hookSel) {
    Method safeFalseM = class_getInstanceMethod([NSObject class], NSSelectorFromString(@"isNSString__"));
    IMP safeImp = (safeFalseM != NULL) ? method_getImplementation(safeFalseM) : NULL;
    if (safeImp == NULL) {
        return;
    }
    Method hookM = class_getInstanceMethod(cls, hookSel);
    if (hookM != NULL) {
        pt_register_swizzled_imp((const void *)method_getImplementation(hookM),
                                 (const void *)safeImp);
    }
}

enum {
    PS_STATIC_HOOK_REPLACE = 1 << 2,
};

typedef struct {
    const char *className; // NULL reuses previous resolved Class
    const char *origSelName;
    const char *hookSelName;
    uint8_t flags;
} ps_static_hook_entry_t;

#define PS_SH_INST(cls, orig, hook) { (cls), (orig), (hook), PS_HOOK_INSTANCE }
#define PS_SH_CLS(cls, orig, hook) { (cls), (orig), (hook), PS_HOOK_CLASS }
#define PS_SH_REPLACE_INST(cls, orig, hook) { (cls), (orig), (hook), PS_HOOK_INSTANCE | PS_STATIC_HOOK_REPLACE }
#define PS_SH_REPLACE_CLS(cls, orig, hook) { (cls), (orig), (hook), PS_HOOK_CLASS | PS_STATIC_HOOK_REPLACE }
#define PS_SH_SAME_INST(cls, sel) PS_SH_INST((cls), sel, "pm_" sel)
#define PS_SH_SAME_CLS(cls, sel) PS_SH_CLS((cls), sel, "pm_" sel)

static void ps_apply_static_hook_table(const ps_static_hook_entry_t *entries, size_t count) {
    Class cls = Nil;
    for (size_t i = 0; i < count; i++) {
        if (entries[i].className != NULL) {
            cls = objc_getClass(entries[i].className);
        }
        if (cls == Nil) {
            continue;
        }
        SEL origSel = sel_registerName(entries[i].origSelName);
        SEL hookSel = sel_registerName(entries[i].hookSelName);
        if ((entries[i].flags & PS_HOOK_ONLY_IF_OWN_METHOD) != 0 &&
            !ps_class_defines_instance_method(cls, origSel)) {
            continue;
        }
        if ((entries[i].flags & PS_HOOK_CLASS) != 0) {
            if ((entries[i].flags & PS_STATIC_HOOK_REPLACE) != 0) {
                ps_replace_class_method(cls, origSel, hookSel);
            } else {
                ps_swizzle_class_method(cls, origSel, hookSel);
            }
        } else {
            if ((entries[i].flags & PS_STATIC_HOOK_REPLACE) != 0) {
                ps_replace_instance_method(cls, origSel, hookSel);
            } else {
                ps_swizzle_instance_method(cls, origSel, hookSel);
            }
        }
    }
}

static void ps_apply_init_collection_hooks(const char *const *classNames,
                                           size_t classCount,
                                           const char *prefix) {
    static const char *const kInitSels[] = {
        "initWithContentsOfFile:",
        "initWithContentsOfURL:",
        "initWithContentsOfURL:error:",
    };
    for (size_t c = 0; c < classCount; c++) {
        Class cls = objc_getClass(classNames[c]);
        if (cls == Nil) {
            continue;
        }
        for (size_t i = 0; i < PS_ARRAY_COUNT(kInitSels); i++) {
            SEL origSel = sel_registerName(kInitSels[i]);
            if (!ps_class_defines_instance_method(cls, origSel)) {
                continue;
            }
            char hookName[64];
            snprintf(hookName, sizeof(hookName), "%s%s", prefix, kInitSels[i]);
            ps_swizzle_instance_method(cls, origSel, sel_registerName(hookName));
        }
    }
}

__attribute__((visibility("hidden")))
void ps_load_environment_bypass_hooks(void) {
    enum {
        PS_PI_SWIZZLE = 0,
        PS_PI_REPLACE = 1 << 0,
        PS_PI_SAFE_FALSE = 1 << 1,
        PS_PI_BASE_OWN_ONLY = 1 << 2,
    };
    static const struct {
        const char *origSelName;
        const char *baseHookName;
        const char *swiftHookName;
        uint8_t flags;
    } kPIHooks[] = {
        { "isMacCatalystApp", "pm_isMacCatalystApp", "pm_swift_isMacCatalystApp", PS_PI_SAFE_FALSE },
        { "isiOSAppOnMac", "pm_isiOSAppOnMac", "pm_swift_isiOSAppOnMac", PS_PI_SAFE_FALSE },
        { "isiOSAppOnVision", "pm_isiOSAppOnVision_no", "pm_swift_isiOSAppOnVision_no", PS_PI_REPLACE },
        { "macCatalystVersionIsAtLeastVersion:", "pm_macCatalystVersionIsAtLeastVersion:", "pm_swift_macCatalystVersionIsAtLeastVersion:", PS_PI_SAFE_FALSE },
        { "macCatalystVersion", "pm_macCatalystVersion", "pm_swift_macCatalystVersion", PS_PI_SWIZZLE },
        { "isLowPowerModeEnabled", "pm_ps_isLowPowerModeEnabled", "pm_ps_swift_isLowPowerModeEnabled", PS_PI_SWIZZLE },
        { "thermalState", "pm_ps_thermalState", "pm_ps_swift_thermalState", PS_PI_SWIZZLE },
        { "environment", "pm_environment", "pm_swift_environment", PS_PI_SWIZZLE },
        { "hostName", "pm_hostName", "pm_swift_hostName", PS_PI_SWIZZLE },
        { "processName", "pm_ps_processName", "pm_ps_swift_processName", PS_PI_SWIZZLE },
        { "userName", "pm_userName", "pm_swift_userName", PS_PI_SWIZZLE },
        { "fullUserName", "pm_fullUserName", "pm_swift_fullUserName", PS_PI_SWIZZLE },
        { "userHomeDirectory", "pm_ps_userHomeDirectory", "pm_ps_swift_userHomeDirectory", PS_PI_SWIZZLE },
        { "arguments", "pm_arguments", "pm_swift_arguments", PS_PI_SWIZZLE },
        { "operatingSystemVersion", "pm_ps_operatingSystemVersion", "pm_ps_swift_operatingSystemVersion", PS_PI_BASE_OWN_ONLY },
        { "isOperatingSystemAtLeastVersion:", "pm_ps_isOperatingSystemAtLeastVersion:", "pm_ps_swift_isOperatingSystemAtLeastVersion:", PS_PI_BASE_OWN_ONLY },
        { "operatingSystemVersionString", "pm_ps_operatingSystemVersionString", "pm_ps_swift_operatingSystemVersionString", PS_PI_BASE_OWN_ONLY },
        { "processorCount", "pm_pi_processorCount", "pm_swift_pi_processorCount", PS_PI_BASE_OWN_ONLY },
        { "activeProcessorCount", "pm_pi_activeProcessorCount", "pm_swift_pi_activeProcessorCount", PS_PI_BASE_OWN_ONLY },
        { "physicalMemory", "pm_pi_physicalMemory", "pm_swift_pi_physicalMemory", PS_PI_BASE_OWN_ONLY },
    };

    Class piClass = objc_getClass("NSProcessInfo");
    Class concretePIClass = object_getClass([NSProcessInfo processInfo]);
    for (size_t i = 0; i < PS_ARRAY_COUNT(kPIHooks); i++) {
        SEL origSel = sel_registerName(kPIHooks[i].origSelName);
        uint8_t flags = kPIHooks[i].flags;
        BOOL isReplace = ((flags & PS_PI_REPLACE) != 0);
        BOOL safeFalse = ((flags & PS_PI_SAFE_FALSE) != 0);
        if ((flags & PS_PI_BASE_OWN_ONLY) == 0 || ps_class_defines_instance_method(piClass, origSel)) {
            SEL hookSel = sel_registerName(kPIHooks[i].baseHookName);
            if (safeFalse) {
                ps_register_safe_false_cf_imp([PSSwizzleHooks class], hookSel);
            }
            if (isReplace) {
                ps_replace_instance_method(piClass, origSel, hookSel);
            } else {
                ps_swizzle_instance_method(piClass, origSel, hookSel);
            }
        }
        if (concretePIClass != nil && concretePIClass != piClass &&
            ps_class_defines_instance_method(concretePIClass, origSel)) {
            SEL swiftHookSel = sel_registerName(kPIHooks[i].swiftHookName);
            if (safeFalse) {
                ps_register_safe_false_cf_imp([PSSwizzleHooks class], swiftHookSel);
            }
            if (isReplace) {
                ps_replace_instance_method(concretePIClass, origSel, swiftHookSel);
            } else {
                ps_swizzle_instance_method(concretePIClass, origSel, swiftHookSel);
            }
        }
    }
    if (concretePIClass != nil && concretePIClass != piClass) {
        static const struct { const char *orig; const char *hook; } kSwiftPIExtra[] = {
            { "class", "pm_swift_pi_class" },
            { "isMemberOfClass:", "pm_swift_pi_isMemberOfClass:" },
            { "description", "pm_swift_pi_description" },
            { "debugDescription", "pm_swift_pi_debugDescription" },
        };
        for (size_t i = 0; i < PS_ARRAY_COUNT(kSwiftPIExtra); i++) {
            ps_swizzle_instance_method(concretePIClass,
                                       sel_registerName(kSwiftPIExtra[i].orig),
                                       sel_registerName(kSwiftPIExtra[i].hook));
        }
    }

    static const ps_static_hook_entry_t kEnvHooksBeforeScene[] = {
        PS_SH_INST("NSUserDefaults", "initWithSuiteName:", "pm_ps_ud_initWithSuiteName:"),
        PS_SH_INST(NULL, "addSuiteNamed:", "pm_ps_ud_addSuiteNamed:"),
        PS_SH_INST(NULL, "removeSuiteNamed:", "pm_ps_ud_removeSuiteNamed:"),
        PS_SH_INST(NULL, "setObject:forKey:", "pm_ps_ud_setObject:forKey:"),
        PS_SH_INST(NULL, "removeObjectForKey:", "pm_ps_ud_removeObjectForKey:"),
        PS_SH_INST(NULL, "setValue:forKey:", "pm_ps_ud_setValue:forKey:"),
        PS_SH_INST(NULL, "setBool:forKey:", "pm_ps_ud_setBool:forKey:"),
        PS_SH_INST(NULL, "setInteger:forKey:", "pm_ps_ud_setInteger:forKey:"),
        PS_SH_INST(NULL, "setFloat:forKey:", "pm_ps_ud_setFloat:forKey:"),
        PS_SH_INST(NULL, "setDouble:forKey:", "pm_ps_ud_setDouble:forKey:"),
        PS_SH_INST(NULL, "setURL:forKey:", "pm_ps_ud_setURL:forKey:"),
        PS_SH_INST(NULL, "registerDefaults:", "pm_ps_ud_registerDefaults:"),
        PS_SH_INST(NULL, "objectForKey:", "pm_ps_objectForKey:"),
        PS_SH_INST(NULL, "valueForKey:", "pm_ps_valueForKey:"),
        PS_SH_INST(NULL, "stringForKey:", "pm_ps_stringForKey:"),
        PS_SH_INST(NULL, "arrayForKey:", "pm_ps_arrayForKey:"),
        PS_SH_INST(NULL, "dictionaryForKey:", "pm_ps_dictionaryForKey:"),
        PS_SH_INST(NULL, "dataForKey:", "pm_ps_dataForKey:"),
        PS_SH_INST(NULL, "stringArrayForKey:", "pm_ps_stringArrayForKey:"),
        PS_SH_INST(NULL, "URLForKey:", "pm_ps_URLForKey:"),
        PS_SH_INST(NULL, "floatForKey:", "pm_ps_floatForKey:"),
        PS_SH_INST(NULL, "doubleForKey:", "pm_ps_doubleForKey:"),
        PS_SH_INST(NULL, "boolForKey:", "pm_ps_boolForKey:"),
        PS_SH_INST(NULL, "integerForKey:", "pm_ps_integerForKey:"),
        PS_SH_INST(NULL, "persistentDomainNames", "pm_ps_persistentDomainNames"),
        PS_SH_INST(NULL, "dictionaryRepresentation", "pm_ps_dictionaryRepresentation"),
        PS_SH_INST(NULL, "persistentDomainForName:", "pm_ps_persistentDomainForName:"),
        PS_SH_INST(NULL, "volatileDomainForName:", "pm_ps_volatileDomainForName:"),
        PS_SH_INST(NULL, "setPersistentDomain:forName:", "pm_ps_setPersistentDomain:forName:"),
        PS_SH_INST(NULL, "removePersistentDomainForName:", "pm_ps_removePersistentDomainForName:"),
        PS_SH_INST("UIView", "subviews", "pm_ps_subviews"),
        PS_SH_INST("CALayer", "sublayers", "pm_ps_layer_sublayers"),
        PS_SH_INST("UIApplication", "windows", "pm_ps_app_windows"),
        PS_SH_INST(NULL, "keyWindow", "pm_ps_app_keyWindow"),
        PS_SH_INST(NULL, "connectedScenes", "pm_ps_app_connectedScenes"),
        PS_SH_INST(NULL, "openSessions", "pm_ps_app_openSessions"),
        PS_SH_INST(NULL, "supportsMultipleScenes", "pm_ps_app_supportsMultipleScenes"),
        PS_SH_INST("UIWindowScene", "windows", "pm_ps_scene_windows"),
        PS_SH_INST(NULL, "keyWindow", "pm_ps_scene_keyWindow"),
        PS_SH_INST(NULL, "titlebar", "pm_ps_scene_titlebar"),
        PS_SH_INST(NULL, "sizeRestrictions", "pm_ps_scene_sizeRestrictions"),
        PS_SH_INST("UIWindow", "isKeyWindow", "pm_ps_window_isKeyWindow"),
    };
    ps_apply_static_hook_table(kEnvHooksBeforeScene, PS_ARRAY_COUNT(kEnvHooksBeforeScene));
    ps_install_bridged_scene_hooks();
    static const ps_static_hook_entry_t kMenuBuilderHook[] = {
        PS_SH_INST("_UIMenuBuilder", "menuForIdentifier:", "pm_ps_menuBuilder_menuForIdentifier:"),
    };
    ps_apply_static_hook_table(kMenuBuilderHook, PS_ARRAY_COUNT(kMenuBuilderHook));

    atomic_store_explicit(&s_ps_bypass_dynamic_hooks_enabled, true, memory_order_release);
    ps_enable_dynamic_feature_hooks();
}

__attribute__((visibility("hidden")))
void ps_install_notification_center_hooks(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        pt_register_hidden_class("PSNotifFilterProxy");
        static const ps_static_hook_entry_t kNCHooks[] = {
            PS_SH_INST("NSNotificationCenter", "addObserverForName:object:queue:usingBlock:", "pm_ps_nc_addObserverForName:object:queue:usingBlock:"),
            PS_SH_INST(NULL, "addObserver:selector:name:object:", "pm_ps_nc_addObserver:selector:name:object:"),
            PS_SH_INST(NULL, "removeObserver:", "pm_ps_nc_removeObserver:"),
            PS_SH_INST(NULL, "removeObserver:name:object:", "pm_ps_nc_removeObserver:name:object:"),
        };
        ps_apply_static_hook_table(kNCHooks, PS_ARRAY_COUNT(kNCHooks));
    });
}

__attribute__((visibility("hidden")))
void ps_install_bridged_scene_hooks(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class appCls = objc_getClass("UIApplication");
        if (appCls != Nil) {
            SEL destroySceneSel = sel_registerName("requestSceneSessionDestruction:options:errorHandler:");
            if (class_getInstanceMethod(appCls, destroySceneSel) != NULL) {
                ps_swizzle_instance_method(appCls, destroySceneSel,
                                           @selector(pm_ps_app_requestSceneSessionDestruction:options:errorHandler:));
            }
            SEL setStatusBarOrientSel = sel_registerName("setStatusBarOrientation:fromOrientation:windowScene:animationParameters:updateBlock:");
            Method setSBOMethod = class_getInstanceMethod(appCls, setStatusBarOrientSel);
            if (setSBOMethod != NULL && method_getNumberOfArguments(setSBOMethod) == 7) {
                ps_swizzle_instance_method(appCls, setStatusBarOrientSel,
                                           @selector(pm_ps_app_setStatusBarOrientation:fromOrientation:windowScene:animationParameters:updateBlock:));
            }
        }
        Class popoverHostMacCls = objc_getClass("_UIPopoverHostManagerMac");
        if (popoverHostMacCls != Nil) {
            SEL createPopoverSel = sel_registerName("createPopoverWithConfiguration:");
            Method createPopoverMethod = class_getInstanceMethod(popoverHostMacCls, createPopoverSel);
            if (createPopoverMethod != NULL && method_getNumberOfArguments(createPopoverMethod) == 3) {
                ps_swizzle_instance_method(popoverHostMacCls, createPopoverSel,
                                           @selector(pm_ps_popoverHostMac_createPopoverWithConfiguration:));
            }
        }
        Class winCls = objc_getClass("UIWindow");
        if (winCls != Nil) {
            SEL rotateSel = sel_registerName("_rotateWindowToOrientation:updateStatusBar:duration:skipCallbacks:");
            Method rotateMethod = class_getInstanceMethod(winCls, rotateSel);
            if (rotateMethod != NULL && method_getNumberOfArguments(rotateMethod) == 6) {
                ps_swizzle_instance_method(winCls, rotateSel,
                                           @selector(pm_ps_window_rotateToOrientation:updateStatusBar:duration:skipCallbacks:));
            }
        }
        ps_install_notification_center_hooks();
    });
}

__attribute__((visibility("hidden")))
void ps_install_dynamic_system_bundle_hooks(void);

static _Atomic uint64_t s_dyn_hooks_last_dyld_gen = UINT64_MAX;
static _Atomic uint32_t s_dyn_hooks_last_img_count = UINT32_MAX;

static void ps_install_dynamic_system_bundle_hooks_internal(BOOL force) {
    static _Thread_local bool s_tls_installing_dynamic_hooks = false;
    static _Thread_local bool s_tls_needs_rescan = false;
    if (!force) {
        uint64_t cur_gen = atomic_load_explicit(&s_dyld_generation, memory_order_acquire);
        uint32_t cur_ic = _dyld_image_count();
        if (cur_gen == atomic_load_explicit(&s_dyn_hooks_last_dyld_gen, memory_order_acquire) &&
            cur_ic == atomic_load_explicit(&s_dyn_hooks_last_img_count, memory_order_acquire)) {
            return;
        }
    }
    if (s_tls_installing_dynamic_hooks) {
        s_tls_needs_rescan = true;
        return;
    }
    BOOL installBypassHooks = atomic_load_explicit(&s_ps_bypass_dynamic_hooks_enabled, memory_order_acquire);
    BOOL isSafeMode = [PTSafeMode isActive];
    s_tls_installing_dynamic_hooks = true;
    uint64_t start_gen = 0;
    uint32_t start_ic = 0;
    do {
        s_tls_needs_rescan = false;
        start_gen = atomic_load_explicit(&s_dyld_generation, memory_order_acquire);
        start_ic = _dyld_image_count();
        if (!isSafeMode) {
            pt_install_graphics_hooks_if_loaded();
            ps_install_webkit_hooks_if_loaded();
            ps_install_webkit_network_hooks_if_loaded();
            ps_install_avcapture_hooks_if_loaded();
            ps_install_corelocation_hooks_if_loaded();
            ps_install_framework_compat_hooks_if_loaded();
            ps_install_app_attest_hooks_if_loaded();
            ps_install_game_controller_hooks_if_loaded();
        }
        if (installBypassHooks) {
            ps_install_uifont_hooks_if_loaded();
            ps_install_quicklook_hooks_if_loaded();
            ps_install_audio_session_port_hooks();
            ps_install_avfoundation_audio_unit_hooks_if_loaded();
            ps_install_corehaptics_hooks_if_loaded();
            ps_install_coretelephony_hooks_if_loaded();
            ps_install_coremotion_hooks_if_loaded();
            ps_install_local_auth_hooks_if_loaded();
            ps_install_jscontext_hooks_if_loaded();
        }
    } while (s_tls_needs_rescan);
    uint64_t end_gen = atomic_load_explicit(&s_dyld_generation, memory_order_acquire);
    uint32_t end_ic = _dyld_image_count();
    if (start_gen == end_gen && start_ic == end_ic) {
        atomic_store_explicit(&s_dyn_hooks_last_dyld_gen, end_gen, memory_order_release);
        atomic_store_explicit(&s_dyn_hooks_last_img_count, end_ic, memory_order_release);
    }
    s_tls_installing_dynamic_hooks = false;
}

__attribute__((visibility("hidden")))
void ps_notify_dynamic_image_loaded(void) {
    if (atomic_load_explicit(&s_ps_dynamic_hooks_ready, memory_order_acquire)) {
        ps_install_dynamic_system_bundle_hooks_internal(NO);
    }
    ps_notify_compat_image_loaded();
}



@interface PSSwizzleHooks (PlayShadowNSURLFilePath)
- (NSURL *) pm_filePathURL;
@end


__attribute__((visibility("hidden")))
void ps_install_dynamic_system_bundle_hooks(void) {
    ps_install_dynamic_system_bundle_hooks_internal(YES);
}

__attribute__((visibility("hidden")))
void ps_enable_dynamic_feature_hooks(void) {
    ps_install_dynamic_system_bundle_hooks_internal(YES);
    atomic_store_explicit(&s_ps_dynamic_hooks_ready, true, memory_order_release);
    static dispatch_once_t observerOnce;
    dispatch_once(&observerOnce, ^{
        [[NSNotificationCenter defaultCenter] addObserverForName:NSBundleDidLoadNotification
                                                          object:nil
                                                           queue:nil
                                                      usingBlock:^(NSNotification * _Nonnull note) {
            (void)note;
            ps_install_dynamic_system_bundle_hooks();
        }];
    });
}


typedef id (*ps_next_responder_imp_t)(id, SEL);
static ps_next_responder_imp_t s_orig_nextResponder[6];

static id ps_hook_nextResponder_at(size_t idx, id self, SEL _cmd, const void *caller) {
    ps_next_responder_imp_t origIMP = (idx < 6U) ? s_orig_nextResponder[idx] : NULL;
    id next = (origIMP != NULL) ? origIMP(self, _cmd) : nil;
    if (next == nil ||
        [PTSafeMode isActive] ||
        !pt_is_bypass_enabled() ||
        ps_is_effective_system_or_playtools_caller(caller)) {
        return next;
    }
    pt_enter_internal_scope();
    @try {
        for (int hops = 0; hops < 32 && next != nil; hops++) {
            Class ncls = object_getClass(next);
            const char *cname = (ncls != Nil) ? class_getName(ncls) : NULL;
            if (ncls == Nil || !pt_should_hide_resolved_objc_class(cname, ncls)) {
                break;
            }
            if (![next respondsToSelector:@selector(nextResponder)]) {
                next = nil;
                break;
            }
            id hop = ((id (*)(id, SEL))objc_msgSend)(next, _cmd);
            if (hop == next) {
                next = nil;
                break;
            }
            next = hop;
        }
    } @finally {
        pt_leave_internal_scope();
    }
    return next;
}

#define PS_DEF_NEXT_RESPONDER_HOOK(IDX) \
    static id ps_hook_nextResponder_##IDX(id self, SEL _cmd) { \
        return ps_hook_nextResponder_at(IDX, self, _cmd, __builtin_return_address(0)); \
    }

PS_DEF_NEXT_RESPONDER_HOOK(0)
PS_DEF_NEXT_RESPONDER_HOOK(1)
PS_DEF_NEXT_RESPONDER_HOOK(2)
PS_DEF_NEXT_RESPONDER_HOOK(3)
PS_DEF_NEXT_RESPONDER_HOOK(4)
PS_DEF_NEXT_RESPONDER_HOOK(5)
#undef PS_DEF_NEXT_RESPONDER_HOOK

static void ps_install_next_responder_hooks(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        static const char *const kResponderClasses[6] = {
            "UIResponder",
            "UIView",
            "UIViewController",
            "UIWindow",
            "UIWindowScene",
            "UIApplication",
        };
        static const IMP kHookIMPs[6] = {
            (IMP)ps_hook_nextResponder_0,
            (IMP)ps_hook_nextResponder_1,
            (IMP)ps_hook_nextResponder_2,
            (IMP)ps_hook_nextResponder_3,
            (IMP)ps_hook_nextResponder_4,
            (IMP)ps_hook_nextResponder_5,
        };
        SEL nrSel = @selector(nextResponder);
        for (size_t i = 0; i < 6; i++) {
            Class cls = objc_getClass(kResponderClasses[i]);
            if (cls == Nil) {
                continue;
            }
            Method m = class_getInstanceMethod(cls, nrSel);
            if (m == NULL) {
                continue;
            }
            Class superCls = class_getSuperclass(cls);
            Method superM = (superCls != Nil) ? class_getInstanceMethod(superCls, nrSel) : NULL;
            if (superM != NULL && method_getImplementation(m) == method_getImplementation(superM)) {
                continue;
            }
            ps_replace_imp_with_backup(cls, nrSel, kHookIMPs[i], (IMP *)&s_orig_nextResponder[i], NO);
        }
    });
}

__attribute__((visibility("hidden")))
void ps_install_system_jailbreak_bypass_hooks(void) {
    static const ps_static_hook_entry_t kPreReflectionHooks[] = {
        PS_SH_INST("UIDevice", "platform", "pm_hook_platform"),
        PS_SH_INST(NULL, "hwModel", "pm_hook_hwModel"),
        PS_SH_INST(NULL, "name", "pm_hook_deviceName"),
        PS_SH_INST(NULL, "model", "pm_hook_deviceModel"),
        PS_SH_INST(NULL, "localizedModel", "pm_hook_deviceLocalizedModel"),
        PS_SH_INST(NULL, "systemName", "pm_hook_systemName"),
        PS_SH_INST(NULL, "systemVersion", "pm_hook_systemVersion"),
        PS_SH_INST(NULL, "userInterfaceIdiom", "pm_hook_userInterfaceIdiom"),
        PS_SH_INST(NULL, "setProximityMonitoringEnabled:", "pm_ps_setProximityMonitoringEnabled:"),
        PS_SH_INST(NULL, "isProximityMonitoringEnabled", "pm_ps_isProximityMonitoringEnabled"),
        PS_SH_INST(NULL, "proximityState", "pm_ps_proximityState"),
        PS_SH_INST(NULL, "_feedbackSupportLevel", "pm_ps_feedbackSupportLevel"),
        PS_SH_INST("UITraitCollection", "userInterfaceIdiom", "pm_hook_traitUserInterfaceIdiom"),
        PS_SH_INST(NULL, "description", "pm_hook_traitDescription"),
        PS_SH_INST(NULL, "sceneCaptureState", "pm_hook_traitSceneCaptureState"),
        PS_SH_CLS(NULL, "currentTraitCollection", "pm_ps_tc_currentTraitCollection"),
        PS_SH_INST(NULL, "performAsCurrentTraitCollection:", "pm_ps_tc_performAsCurrentTraitCollection:"),
        PS_SH_INST("UIScreen", "traitCollection", "pm_ps_screen_traitCollection"),
        PS_SH_INST("UIWindowScene", "traitCollection", "pm_ps_scene_traitCollection"),
        PS_SH_INST("UIWindow", "traitCollection", "pm_ps_window_traitCollection"),
        PS_SH_INST(NULL, "safeAreaInsets", "pm_ps_window_safeAreaInsets"),
        PS_SH_INST("UIView", "traitCollection", "pm_ps_view_traitCollection"),
        PS_SH_INST(NULL, "safeAreaInsets", "pm_ps_view_safeAreaInsets"),
        PS_SH_INST(NULL, "setContentScaleFactor:", "pm_ps_view_setContentScaleFactor:"),
        PS_SH_INST(NULL, "contentScaleFactor", "pm_ps_view_contentScaleFactor"),
        PS_SH_INST("UILayoutGuide", "layoutFrame", "pm_ps_layoutGuide_layoutFrame"),
        PS_SH_INST("UIViewController", "traitCollection", "pm_ps_vc_traitCollection"),
        PS_SH_INST("UIPresentationController", "traitCollection", "pm_ps_pc_traitCollection"),
        PS_SH_INST("CALayer", "setContentsScale:", "pm_ps_layer_setContentsScale:"),
        PS_SH_INST(NULL, "contentsScale", "pm_ps_layer_contentsScale"),
        PS_SH_INST("UIStatusBarManager", "statusBarFrame", "pm_ps_sbm_statusBarFrame"),
        PS_SH_INST(NULL, "isStatusBarHidden", "pm_ps_sbm_isStatusBarHidden"),
        PS_SH_CLS("UIImage", "systemImageNamed:", "pm_ps_uiimage_systemImageNamed:"),
        PS_SH_CLS(NULL, "systemImageNamed:withConfiguration:", "pm_ps_uiimage_systemImageNamed:withConfiguration:"),
        PS_SH_CLS(NULL, "systemImageNamed:compatibleWithTraitCollection:", "pm_ps_uiimage_systemImageNamed:compatibleWithTraitCollection:"),
        PS_SH_CLS(NULL, "systemImageNamed:variableValue:withConfiguration:", "pm_ps_uiimage_systemImageNamed:variableValue:withConfiguration:"),
        PS_SH_CLS(NULL, "_systemImageNamed:", "pm_ps_uiimage_priv_systemImageNamed:"),
        PS_SH_CLS(NULL, "_systemImageNamed:withConfiguration:", "pm_ps_uiimage_priv_systemImageNamed:withConfiguration:"),
        PS_SH_CLS(NULL, "_systemImageNamed:withConfiguration:allowPrivate:", "pm_ps_uiimage_priv_systemImageNamed:withConfiguration:allowPrivate:"),
    };
    ps_apply_static_hook_table(kPreReflectionHooks, PS_ARRAY_COUNT(kPreReflectionHooks));
    ps_replace_imp_with_backup(
        objc_getClass("UIDevice"),
        @selector(identifierForVendor),
        (IMP)ps_hook_device_identifierForVendor,
        (IMP *)&s_orig_device_identifierForVendor,
        NO);

    ps_install_nsobject_reflection_hooks();

    static const ps_static_hook_entry_t kPostReflectionHooks[] = {
        PS_SH_CLS("NSTimeZone", "timeZoneDataVersion", "pm_ps_tz_timeZoneDataVersion"),
        PS_SH_REPLACE_INST("RNDeviceInfo", "getDeviceType", "pm_hook_deviceType"),
        PS_SH_SAME_INST("UIApplication", "canOpenURL:"),
        PS_SH_INST(NULL, "openURL:options:completionHandler:", "pm_ps_openURL:options:completionHandler:"),
        PS_SH_INST(NULL, "openURL:", "pm_ps_openURL:"),
        PS_SH_INST(NULL, "statusBarFrame", "pm_ps_app_statusBarFrame"),
        PS_SH_INST(NULL, "isStatusBarHidden", "pm_ps_app_isStatusBarHidden"),
        PS_SH_SAME_INST("NSFileManager", "fileExistsAtPath:"),
        PS_SH_SAME_INST(NULL, "fileExistsAtPath:isDirectory:"),
        PS_SH_SAME_INST(NULL, "isReadableFileAtPath:"),
        PS_SH_SAME_INST(NULL, "isWritableFileAtPath:"),
        PS_SH_SAME_INST(NULL, "isExecutableFileAtPath:"),
        PS_SH_SAME_INST(NULL, "isDeletableFileAtPath:"),
        PS_SH_SAME_INST(NULL, "attributesOfItemAtPath:error:"),
        PS_SH_SAME_INST(NULL, "contentsAtPath:"),
        PS_SH_SAME_INST(NULL, "destinationOfSymbolicLinkAtPath:error:"),
        PS_SH_SAME_INST(NULL, "contentsOfDirectoryAtPath:error:"),
        PS_SH_SAME_INST(NULL, "subpathsOfDirectoryAtPath:error:"),
        PS_SH_SAME_INST(NULL, "subpathsAtPath:"),
        PS_SH_SAME_INST(NULL, "contentsOfDirectoryAtURL:includingPropertiesForKeys:options:error:"),
        PS_SH_SAME_INST(NULL, "enumeratorAtPath:"),
        PS_SH_SAME_INST(NULL, "enumeratorAtURL:includingPropertiesForKeys:options:errorHandler:"),
        PS_SH_SAME_INST(NULL, "URLsForDirectory:inDomains:"),
        PS_SH_SAME_INST(NULL, "URLForDirectory:inDomain:appropriateForURL:create:error:"),
        PS_SH_SAME_INST(NULL, "temporaryDirectory"),
        PS_SH_SAME_INST(NULL, "currentDirectoryPath"),
        PS_SH_SAME_INST(NULL, "changeCurrentDirectoryPath:"),
        PS_SH_SAME_INST(NULL, "createDirectoryAtPath:withIntermediateDirectories:attributes:error:"),
        PS_SH_SAME_INST(NULL, "createDirectoryAtURL:withIntermediateDirectories:attributes:error:"),
        PS_SH_SAME_INST(NULL, "createFileAtPath:contents:attributes:"),
        PS_SH_SAME_INST(NULL, "removeItemAtPath:error:"),
        PS_SH_SAME_INST(NULL, "removeItemAtURL:error:"),
        PS_SH_SAME_INST(NULL, "copyItemAtPath:toPath:error:"),
        PS_SH_SAME_INST(NULL, "copyItemAtURL:toURL:error:"),
        PS_SH_SAME_INST(NULL, "moveItemAtPath:toPath:error:"),
        PS_SH_SAME_INST(NULL, "moveItemAtURL:toURL:error:"),
        PS_SH_SAME_INST(NULL, "linkItemAtPath:toPath:error:"),
        PS_SH_SAME_INST(NULL, "linkItemAtURL:toURL:error:"),
        PS_SH_SAME_INST(NULL, "createSymbolicLinkAtPath:withDestinationPath:error:"),
        PS_SH_SAME_INST(NULL, "createSymbolicLinkAtURL:withDestinationURL:error:"),
        PS_SH_SAME_INST(NULL, "replaceItemAtURL:withItemAtURL:backupItemName:options:resultingItemURL:error:"),
        PS_SH_INST(NULL, "homeDirectoryForCurrentUser", "pm_ps_homeDirectoryForCurrentUser"),
        PS_SH_INST(NULL, "homeDirectoryForUser:", "pm_ps_homeDirectoryForUser:"),
        PS_SH_SAME_INST(NULL, "setAttributes:ofItemAtPath:error:"),
        PS_SH_INST(NULL, "containerURLForSecurityApplicationGroupIdentifier:", "pm_ps_containerURLForSecurityApplicationGroupIdentifier:"),
        PS_SH_SAME_INST("NSURL", "checkResourceIsReachableAndReturnError:"),
        PS_SH_SAME_INST(NULL, "resourceValuesForKeys:error:"),
        PS_SH_SAME_INST(NULL, "getResourceValue:forKey:error:"),
        PS_SH_SAME_INST(NULL, "setResourceValue:forKey:error:"),
        PS_SH_SAME_INST(NULL, "setResourceValues:error:"),
        PS_SH_SAME_INST(NULL, "URLByResolvingSymlinksInPath"),
        PS_SH_SAME_INST(NULL, "URLByStandardizingPath"),
        PS_SH_SAME_INST(NULL, "filePathURL"),
        PS_SH_SAME_INST(NULL, "fileReferenceURL"),
        PS_SH_SAME_CLS(NULL, "resourceValuesForKeys:fromBookmarkData:"),
        PS_SH_SAME_CLS(NULL, "URLByResolvingBookmarkData:options:relativeToURL:bookmarkDataIsStale:error:"),
        PS_SH_SAME_INST(NULL, "initByResolvingBookmarkData:options:relativeToURL:bookmarkDataIsStale:error:"),
        PS_SH_SAME_INST(NULL, "bookmarkDataWithOptions:includingResourceValuesForKeys:relativeToURL:error:"),
        PS_SH_INST("NSURLDirectoryEnumerator", "nextObject", "pm_urlDirEnumeratorNextObject"),
        PS_SH_INST("NSAllDescendantPathsEnumerator", "nextObject", "pm_ps_allDescendantNextObject"),
        PS_SH_SAME_INST("NSString", "stringByExpandingTildeInPath"),
        PS_SH_SAME_INST(NULL, "stringByResolvingSymlinksInPath"),
        PS_SH_SAME_INST(NULL, "stringByStandardizingPath"),
        PS_SH_SAME_CLS(NULL, "stringWithContentsOfFile:encoding:error:"),
        PS_SH_SAME_CLS(NULL, "stringWithContentsOfURL:encoding:error:"),
        PS_SH_INST(NULL, "writeToFile:atomically:encoding:error:", "pm_str_writeToFile:atomically:encoding:error:"),
        PS_SH_INST(NULL, "writeToURL:atomically:encoding:error:", "pm_str_writeToURL:atomically:encoding:error:"),
        PS_SH_INST("NSPathStore2", "stringByExpandingTildeInPath", "pm_ps2_stringByExpandingTildeInPath"),
        PS_SH_INST(NULL, "stringByResolvingSymlinksInPath", "pm_ps2_stringByResolvingSymlinksInPath"),
        PS_SH_INST(NULL, "stringByStandardizingPath", "pm_ps2_stringByStandardizingPath"),
        PS_SH_SAME_CLS("NSData", "dataWithContentsOfFile:"),
        PS_SH_SAME_CLS(NULL, "dataWithContentsOfFile:options:error:"),
        PS_SH_SAME_CLS(NULL, "dataWithContentsOfURL:options:error:"),
        PS_SH_INST(NULL, "writeToFile:options:error:", "pm_data_writeToFile:options:error:"),
        PS_SH_INST(NULL, "writeToURL:options:error:", "pm_data_writeToURL:options:error:"),
        PS_SH_SAME_CLS("NSBundle", "allFrameworks"),
        PS_SH_SAME_CLS(NULL, "allBundles"),
        PS_SH_SAME_CLS(NULL, "bundleWithIdentifier:"),
        PS_SH_SAME_CLS(NULL, "bundleWithPath:"),
        PS_SH_SAME_CLS(NULL, "bundleWithURL:"),
        PS_SH_INST(NULL, "initWithPath:", "pm_ps_initWithPath:"),
        PS_SH_INST(NULL, "initWithURL:", "pm_ps_initWithURL:"),
        PS_SH_INST(NULL, "bundlePath", "pm_ps_bundlePath"),
        PS_SH_INST(NULL, "resourcePath", "pm_ps_resourcePath"),
        PS_SH_INST(NULL, "executablePath", "pm_ps_executablePath"),
        PS_SH_INST(NULL, "privateFrameworksPath", "pm_ps_privateFrameworksPath"),
        PS_SH_INST(NULL, "sharedFrameworksPath", "pm_ps_sharedFrameworksPath"),
        PS_SH_INST(NULL, "sharedSupportPath", "pm_ps_sharedSupportPath"),
        PS_SH_INST(NULL, "builtInPlugInsPath", "pm_ps_builtInPlugInsPath"),
        PS_SH_INST(NULL, "bundleURL", "pm_ps_bundleURL"),
        PS_SH_INST(NULL, "resourceURL", "pm_ps_resourceURL"),
        PS_SH_INST(NULL, "executableURL", "pm_ps_executableURL"),
        PS_SH_INST(NULL, "privateFrameworksURL", "pm_ps_privateFrameworksURL"),
        PS_SH_INST(NULL, "sharedFrameworksURL", "pm_ps_sharedFrameworksURL"),
        PS_SH_INST(NULL, "sharedSupportURL", "pm_ps_sharedSupportURL"),
        PS_SH_INST(NULL, "builtInPlugInsURL", "pm_ps_builtInPlugInsURL"),
        PS_SH_INST(NULL, "appStoreReceiptURL", "pm_ps_appStoreReceiptURL"),
        PS_SH_INST(NULL, "pathForAuxiliaryExecutable:", "pm_ps_pathForAuxiliaryExecutable:"),
        PS_SH_INST(NULL, "URLForAuxiliaryExecutable:", "pm_ps_URLForAuxiliaryExecutable:"),
        PS_SH_INST(NULL, "pathForResource:ofType:", "pm_ps_pathForResource:ofType:"),
        PS_SH_INST(NULL, "pathForResource:ofType:inDirectory:", "pm_ps_pathForResource:ofType:inDirectory:"),
        PS_SH_INST(NULL, "pathForResource:ofType:inDirectory:forLocalization:", "pm_ps_pathForResource:ofType:inDirectory:forLocalization:"),
        PS_SH_INST(NULL, "URLForResource:withExtension:", "pm_ps_URLForResource:withExtension:"),
        PS_SH_INST(NULL, "URLForResource:withExtension:subdirectory:", "pm_ps_URLForResource:withExtension:subdirectory:"),
        PS_SH_INST(NULL, "URLForResource:withExtension:subdirectory:localization:", "pm_ps_URLForResource:withExtension:subdirectory:localization:"),
        PS_SH_INST(NULL, "pathsForResourcesOfType:inDirectory:", "pm_ps_pathsForResourcesOfType:inDirectory:"),
        PS_SH_INST(NULL, "URLsForResourcesWithExtension:subdirectory:", "pm_ps_URLsForResourcesWithExtension:subdirectory:"),
        PS_SH_INST(NULL, "URLsForResourcesWithExtension:subdirectory:localization:", "pm_ps_URLsForResourcesWithExtension:subdirectory:localization:"),
        PS_SH_INST(NULL, "bundleIdentifier", "pm_ps_bundleIdentifier"),
        PS_SH_INST(NULL, "localizedInfoDictionary", "pm_ps_localizedInfoDictionary"),
        PS_SH_INST(NULL, "infoDictionary", "pm_ps_infoDictionary"),
        PS_SH_INST(NULL, "objectForInfoDictionaryKey:", "pm_ps_objectForInfoDictionaryKey:"),
        PS_SH_INST(NULL, "executableArchitectures", "pm_ps_bundle_executableArchitectures"),
        PS_SH_INST(NULL, "classNamed:", "pm_ps_bundle_classNamed:"),
        PS_SH_INST(NULL, "principalClass", "pm_ps_bundle_principalClass"),
        PS_SH_INST(NULL, "description", "pm_ps_bundle_description"),
        PS_SH_CLS(NULL, "pathForResource:ofType:inDirectory:", "pm_ps_cls_pathForResource:ofType:inDirectory:"),
        PS_SH_CLS(NULL, "URLForResource:withExtension:subdirectory:inBundleWithURL:", "pm_ps_URLForResource:withExtension:subdirectory:inBundleWithURL:"),
        PS_SH_CLS(NULL, "pathsForResourcesOfType:inDirectory:", "pm_ps_cls_pathsForResourcesOfType:inDirectory:"),
        PS_SH_CLS(NULL, "URLsForResourcesWithExtension:subdirectory:inBundleWithURL:", "pm_ps_URLsForResourcesWithExtension:subdirectory:inBundleWithURL:"),
        PS_SH_SAME_CLS("NSArray", "arrayWithContentsOfFile:"),
        PS_SH_SAME_CLS(NULL, "arrayWithContentsOfURL:"),
        PS_SH_SAME_CLS(NULL, "arrayWithContentsOfURL:error:"),
        PS_SH_SAME_CLS("NSDictionary", "dictionaryWithContentsOfFile:"),
        PS_SH_SAME_CLS(NULL, "dictionaryWithContentsOfURL:"),
        PS_SH_SAME_CLS(NULL, "dictionaryWithContentsOfURL:error:"),
        PS_SH_SAME_CLS("NSPropertyListSerialization", "propertyListWithData:options:format:error:"),
        PS_SH_REPLACE_CLS("UIDevice", "isJailbroken", "pm_clsm_return_no"),
        PS_SH_REPLACE_INST(NULL, "isJailBreak", "pm_return_no"),
        PS_SH_REPLACE_INST(NULL, "isJailBroken", "pm_return_no"),
    };
    ps_apply_static_hook_table(kPostReflectionHooks, PS_ARRAY_COUNT(kPostReflectionHooks));
    ps_replace_imp_with_backup(
        objc_getClass("NSBundle"),
        @selector(bundleForClass:),
        (IMP)ps_hook_bundle_for_class,
        (IMP *)&s_orig_bundleForClass,
        YES);
    static const char *const kArrTargets[] = { "__NSPlaceholderArray", "NSMutableArray", "NSArray" };
    ps_apply_init_collection_hooks(kArrTargets, PS_ARRAY_COUNT(kArrTargets), "pm_arr_");
    static const char *const kDictTargets[] = { "__NSPlaceholderDictionary", "NSMutableDictionary", "NSDictionary" };
    ps_apply_init_collection_hooks(kDictTargets, PS_ARRAY_COUNT(kDictTargets), "pm_dict_");
    ps_install_next_responder_hooks();
}
