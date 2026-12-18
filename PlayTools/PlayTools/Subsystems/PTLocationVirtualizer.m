//
//  PTLocationVirtualizer.m
//  PlayTools
//
//  Virtual CoreLocation & MapKit location provider reading per-app simulation settings live
//  (hot-switch) via stat() mtime cache, without hard-linking CoreLocation or MapKit.
//  Covers CLLocationManager, iOS 17+ CLLocationUpdater/CLUpdate, XPC CLLocation decoding,
//  and MKUserLocation with continuous GNSS random-walk drift and decoupled accuracy physics.
//

#import "PSInternal.h"
#include <math.h>
#include <sys/stat.h>
#include <time.h>

typedef struct {
    double latitude;
    double longitude;
} pt_cl_coord2d_t;

typedef struct {
    BOOL enabled;
    double latitude;
    double longitude;
    double altitude;
    double horizontalAccuracy;
    double speed;
    double course;
    double jitterMeters;
    uint64_t generation;
} pt_virtual_loc_config_t;

typedef struct {
    double latitude;
    double longitude;
    double altitude;
    double horizontalAccuracy;
    double verticalAccuracy;
    double speed;
    double speedAccuracy;
    double course;
    double courseAccuracy;
    uint64_t anchorGen;
} pt_virtual_loc_sample_t;

static const char kPSCLVirtualObjectTagKey = 0;
static const char kPSCLLastDeliveredInfoKey = 0;
static const char kPSCLLastSentLocationKey = 0;
static const char kPSCLUpdaterStateKey = 0;
static const char kPSCLUpdateOverrideLocKey = 0;
static const char kPSCLManagerStateKey = 0;
static const char kPSCLHeadingPayloadKey = 0;
static const char kPSCLMonitorStateKey = 0;

static _Atomic int s_cl_virtual_auth_status = 4; // kCLAuthorizationStatusAuthorizedWhenInUse

static os_unfair_lock s_loc_cfg_lock = OS_UNFAIR_LOCK_INIT;
static pt_virtual_loc_config_t s_loc_cfg = {
    .enabled = NO,
    .latitude = 37.334606,
    .longitude = -122.009102,
    .altitude = 15.0,
    .horizontalAccuracy = 6.5,
    .speed = -1.0,
    .course = -1.0,
    .jitterMeters = 2.5,
    .generation = 0ULL
};
static ps_plist_mtime_state_t s_loc_mtime = {0};

static inline double ps_dict_double(NSDictionary *dict, NSString *key, double fallback) {
    id v = dict[key];
    return [v respondsToSelector:@selector(doubleValue)] ? [v doubleValue] : fallback;
}

static double ps_clamp_double(double val, double lo, double hi) {
    if (!isfinite(val)) {
        return lo;
    }
    if (val < lo) return lo;
    if (val > hi) return hi;
    return val;
}

static uint64_t ps_loc_monotonic_ms(void) {
    uint64_t ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    return ns / 1000000ULL;
}

static double ps_loc_rand01(void) {
    return (double)arc4random_uniform(100000U) / 100000.0;
}

static double ps_loc_unit_gauss(void) {
    double sum = 0.0;
    for (int i = 0; i < 3; i++) {
        sum += (ps_loc_rand01() * 2.0 - 1.0);
    }
    return sum / 3.0;
}

static double ps_cl_distance_meters(double lat1, double lon1, double lat2, double lon2) {
    double dLat = (lat2 - lat1) * (M_PI / 180.0) * 6371000.0;
    double meanLat = ((lat1 + lat2) * 0.5) * (M_PI / 180.0);
    double dLon = (lon2 - lon1) * (M_PI / 180.0) * 6371000.0 * fmax(0.1, cos(meanLat));
    return hypot(dLat, dLon);
}

static pt_virtual_loc_config_t ps_get_virtual_location_config(void) {
    if ([PTSafeMode isActive]) {
        pt_virtual_loc_config_t disabledCfg = {0};
        disabledCfg.speed = -1.0;
        disabledCfg.course = -1.0;
        return disabledCfg;
    }

    time_t now = time(NULL);
    os_unfair_lock_lock(&s_loc_cfg_lock);
    pt_virtual_loc_config_t cached = s_loc_cfg;
    time_t lastCheck = s_loc_mtime.lastCheck;
    os_unfair_lock_unlock(&s_loc_cfg_lock);

    // Reload every second (time_t 1s resolution) so live UI changes apply without relaunch.
    if (cached.generation > 0ULL && now == lastCheck) {
        return cached;
    }

    struct stat st = {0};
    BOOL exists = NO;
    NSDictionary *dict = nil;
    if (!ps_app_settings_plist_poll(&s_loc_cfg_lock, &s_loc_mtime, &s_loc_cfg.generation, now, &st, &exists, &dict)) {
        os_unfair_lock_lock(&s_loc_cfg_lock);
        cached = s_loc_cfg;
        os_unfair_lock_unlock(&s_loc_cfg_lock);
        return cached;
    }
    pt_virtual_loc_config_t nextCfg = {0};
    nextCfg.speed = -1.0;
    nextCfg.course = -1.0;
    if ([dict isKindOfClass:[NSDictionary class]]) {
        id enabledVal = dict[@"virtualLocationEnabled"];
        nextCfg.enabled = [enabledVal respondsToSelector:@selector(boolValue)] ? [enabledVal boolValue] : NO;
        nextCfg.latitude = ps_clamp_double(ps_dict_double(dict, @"virtualLocationLatitude", 37.334606), -90.0, 90.0);
        nextCfg.longitude = ps_clamp_double(ps_dict_double(dict, @"virtualLocationLongitude", -122.009102), -180.0, 180.0);
        nextCfg.altitude = ps_dict_double(dict, @"virtualLocationAltitude", 15.0);
        nextCfg.horizontalAccuracy = fmax(1.0, ps_dict_double(dict, @"virtualLocationHorizontalAccuracy", 6.5));
        nextCfg.speed = ps_dict_double(dict, @"virtualLocationSpeed", -1.0);
        nextCfg.course = ps_dict_double(dict, @"virtualLocationCourse", -1.0);
        nextCfg.jitterMeters = ps_clamp_double(ps_dict_double(dict, @"virtualLocationJitterMeters", 2.5), 0.0, 50.0);
    }

    os_unfair_lock_lock(&s_loc_cfg_lock);
    ps_app_settings_plist_commit_locked(&s_loc_mtime, exists, &st, now);
    uint64_t nextGen = s_loc_cfg.generation + 1ULL;
    nextCfg.generation = nextGen;
    s_loc_cfg = nextCfg;
    os_unfair_lock_unlock(&s_loc_cfg_lock);
    return nextCfg;
}

static id ps_build_virtual_cllocation_raw(double lat,
                                          double lon,
                                          double alt,
                                          double hAcc,
                                          double vAcc,
                                          double speed,
                                          double speedAcc,
                                          double course,
                                          double courseAcc,
                                          NSDate *timestamp) {
    Class locCls = objc_getClass("CLLocation");
    if (locCls == Nil) {
        return nil;
    }
    pt_cl_coord2d_t coord = { lat, lon };
    NSDate *ts = timestamp ?: [NSDate date];

    Class srcInfoCls = objc_getClass("CLLocationSourceInformation");
    id srcInfo = nil;
    if (srcInfoCls != Nil) {
        SEL srcInitSel = sel_registerName("initWithSoftwareSimulationState:andExternalAccessoryState:");
        if ([srcInfoCls instancesRespondToSelector:srcInitSel]) {
            typedef id __attribute__((ns_returns_retained)) (*pt_src_init_fn)(
                id __attribute__((ns_consumed)), SEL, BOOL, BOOL);
            id allocSrc = [srcInfoCls alloc];
            if (allocSrc != nil) {
                srcInfo = ((pt_src_init_fn)objc_msgSend)(allocSrc, srcInitSel, NO, NO);
            }
        }
    }

    id result = nil;
    SEL fullSrcSel = sel_registerName(
        "initWithCoordinate:altitude:horizontalAccuracy:verticalAccuracy:course:courseAccuracy:speed:speedAccuracy:timestamp:sourceInfo:"
    );
    if (srcInfo != nil && [locCls instancesRespondToSelector:fullSrcSel]) {
        typedef id __attribute__((ns_returns_retained)) (*pt_loc_init_full_src_fn)(
            id __attribute__((ns_consumed)), SEL, pt_cl_coord2d_t, double, double, double, double, double, double, double, NSDate *, id);
        id allocLoc = [locCls alloc];
        if (allocLoc != nil) {
            result = ((pt_loc_init_full_src_fn)objc_msgSend)(
                allocLoc, fullSrcSel, coord, alt, hAcc, vAcc, course, courseAcc, speed, speedAcc, ts, srcInfo
            );
        }
    }

    if (result == nil) {
        SEL fullSel = sel_registerName(
            "initWithCoordinate:altitude:horizontalAccuracy:verticalAccuracy:course:speed:timestamp:"
        );
        if ([locCls instancesRespondToSelector:fullSel]) {
            typedef id __attribute__((ns_returns_retained)) (*pt_loc_init_full_fn)(
                id __attribute__((ns_consumed)), SEL, pt_cl_coord2d_t, double, double, double, double, double, NSDate *);
            id allocLoc = [locCls alloc];
            if (allocLoc != nil) {
                result = ((pt_loc_init_full_fn)objc_msgSend)(
                    allocLoc, fullSel, coord, alt, hAcc, vAcc, course, speed, ts
                );
            }
        }
    }

    if (result == nil) {
        SEL simpleSel = sel_registerName("initWithLatitude:longitude:");
        if ([locCls instancesRespondToSelector:simpleSel]) {
            typedef id __attribute__((ns_returns_retained)) (*pt_loc_init_simple_fn)(
                id __attribute__((ns_consumed)), SEL, double, double);
            id allocLoc = [locCls alloc];
            if (allocLoc != nil) {
                result = ((pt_loc_init_simple_fn)objc_msgSend)(allocLoc, simpleSel, lat, lon);
            }
        }
    }

    if (result != nil) {
        objc_setAssociatedObject(result, &kPSCLVirtualObjectTagKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return result;
}

typedef struct {
    uint64_t anchorGen;
    double curOffsetNorthM;
    double curOffsetEastM;
    double curAltOffsetM;
    double curHAcc;
    double curVAcc;
    uint64_t lastSampleMonoMs;
    pt_virtual_loc_sample_t cachedSample;
} pt_virtual_loc_physics_state_t;

static os_unfair_lock s_loc_state_lock = OS_UNFAIR_LOCK_INIT;
static pt_virtual_loc_physics_state_t s_loc_state = {0};
static id s_loc_cached_object = nil;
static NSDate *s_loc_cached_timestamp = nil;

static BOOL ps_loc_get_or_advance_sample(double desiredAccuracy,
                                         pt_virtual_loc_sample_t *outSample,
                                         id __autoreleasing *outLocationObj) {
    pt_virtual_loc_config_t cfg = ps_get_virtual_location_config();
    if (!cfg.enabled) {
        os_unfair_lock_lock(&s_loc_state_lock);
        s_loc_cached_object = nil;
        s_loc_cached_timestamp = nil;
        s_loc_state.anchorGen = 0ULL;
        os_unfair_lock_unlock(&s_loc_state_lock);
        return NO;
    }

    uint64_t nowMs = ps_loc_monotonic_ms();
    BOOL needBuildCache = NO;
    pt_virtual_loc_sample_t sample = {0};
    NSDate *sampleDate = nil;
    id cachedObj = nil;

    os_unfair_lock_lock(&s_loc_state_lock);
    BOOL anchorChanged = (s_loc_state.anchorGen != cfg.generation);
    BOOL expired = (s_loc_cached_object == nil ||
                    s_loc_cached_timestamp == nil ||
                    s_loc_state.lastSampleMonoMs == 0ULL ||
                    (nowMs >= s_loc_state.lastSampleMonoMs && (nowMs - s_loc_state.lastSampleMonoMs) >= 900ULL));
    if (anchorChanged) {
        s_loc_state.anchorGen = cfg.generation;
        s_loc_state.curOffsetNorthM = 0.0;
        s_loc_state.curOffsetEastM = 0.0;
        s_loc_state.curAltOffsetM = 0.0;
        double baseH = fmax(1.0, cfg.horizontalAccuracy);
        s_loc_state.curHAcc = baseH * (0.92 + 0.20 * ps_loc_rand01());
        s_loc_state.curVAcc = fmax(s_loc_state.curHAcc + 0.8,
                                   s_loc_state.curHAcc * (1.28 + 0.57 * ps_loc_rand01()));
        s_loc_cached_object = nil;
        s_loc_cached_timestamp = nil;
        expired = YES;
    }

    if (expired) {
        if (!anchorChanged && cfg.jitterMeters > 0.05) {
            double stepScale = fmin(0.35, cfg.jitterMeters * 0.22);
            double nextN = s_loc_state.curOffsetNorthM * 0.86 + ps_loc_unit_gauss() * stepScale;
            double nextE = s_loc_state.curOffsetEastM * 0.86 + ps_loc_unit_gauss() * stepScale;
            double dist = hypot(nextN, nextE);
            if (dist > cfg.jitterMeters && dist > 1e-6) {
                double scale = cfg.jitterMeters / dist;
                nextN *= scale;
                nextE *= scale;
            }
            s_loc_state.curOffsetNorthM = nextN;
            s_loc_state.curOffsetEastM = nextE;
        } else {
            s_loc_state.curOffsetNorthM = 0.0;
            s_loc_state.curOffsetEastM = 0.0;
        }

        s_loc_state.curAltOffsetM = ps_clamp_double(
            s_loc_state.curAltOffsetM * 0.85 + ps_loc_unit_gauss() * 0.22,
            -1.2,
            1.2
        );

        double baseH = fmax(1.0, cfg.horizontalAccuracy);
        double targetH = baseH * (0.82 + 0.46 * ps_loc_rand01());
        s_loc_state.curHAcc = ps_clamp_double(
            s_loc_state.curHAcc * 0.8 + targetH * 0.2,
            fmax(1.0, baseH * 0.82),
            baseH * 1.28
        );
        double targetV = s_loc_state.curHAcc * (1.18 + 1.07 * ps_loc_rand01());
        double nextV = s_loc_state.curVAcc * 0.8 + targetV * 0.2;
        s_loc_state.curVAcc = fmax(s_loc_state.curHAcc + 0.8,
                                   ps_clamp_double(nextV, s_loc_state.curHAcc * 1.18, s_loc_state.curHAcc * 2.25));

        double dLat = s_loc_state.curOffsetNorthM / 111111.0;
        double cosLat = fmax(0.1, cos(cfg.latitude * M_PI / 180.0));
        double dLon = s_loc_state.curOffsetEastM / (111111.0 * cosLat);

        sample.latitude = ps_clamp_double(cfg.latitude + dLat, -90.0, 90.0);
        sample.longitude = ps_clamp_double(cfg.longitude + dLon, -180.0, 180.0);
        sample.altitude = cfg.altitude + s_loc_state.curAltOffsetM;
        sample.horizontalAccuracy = s_loc_state.curHAcc;
        sample.verticalAccuracy = s_loc_state.curVAcc;
        if (cfg.speed <= 0.05 && cfg.course < 0.0) {
            sample.speed = -1.0;
            sample.speedAccuracy = -1.0;
            sample.course = -1.0;
            sample.courseAccuracy = -1.0;
        } else {
            sample.speed = fmax(0.0, cfg.speed);
            sample.speedAccuracy = 0.45 + 0.35 * ps_loc_rand01();
            sample.course = cfg.course;
            sample.courseAccuracy = (cfg.course >= 0.0) ? (6.0 + 9.0 * ps_loc_rand01()) : -1.0;
        }
        sample.anchorGen = cfg.generation;
        s_loc_state.cachedSample = sample;
        s_loc_state.lastSampleMonoMs = nowMs;
        sampleDate = [NSDate date];
        s_loc_cached_timestamp = sampleDate;
        s_loc_cached_object = nil;
        needBuildCache = YES;
    } else {
        sample = s_loc_state.cachedSample;
        sampleDate = s_loc_cached_timestamp;
        cachedObj = s_loc_cached_object;
    }
    os_unfair_lock_unlock(&s_loc_state_lock);

    if (needBuildCache && outLocationObj != NULL) {
        id built = ps_build_virtual_cllocation_raw(
            sample.latitude,
            sample.longitude,
            sample.altitude,
            sample.horizontalAccuracy,
            sample.verticalAccuracy,
            sample.speed,
            sample.speedAccuracy,
            sample.course,
            sample.courseAccuracy,
            sampleDate
        );
        if (built != nil) {
            os_unfair_lock_lock(&s_loc_state_lock);
            if (s_loc_state.anchorGen == sample.anchorGen && s_loc_cached_timestamp == sampleDate) {
                if (s_loc_cached_object == nil) {
                    s_loc_cached_object = built;
                }
                cachedObj = s_loc_cached_object;
            } else {
                cachedObj = built;
            }
            os_unfair_lock_unlock(&s_loc_state_lock);
        }
    }

    if (desiredAccuracy >= 100.0) {
        double coarseH = fmax(sample.horizontalAccuracy, fmin(desiredAccuracy * 0.35, 650.0));
        double coarseV = coarseH * 1.45;
        sample.horizontalAccuracy = coarseH;
        sample.verticalAccuracy = coarseV;
        if (outLocationObj != NULL) {
            cachedObj = ps_build_virtual_cllocation_raw(
                sample.latitude,
                sample.longitude,
                sample.altitude,
                coarseH,
                coarseV,
                sample.speed,
                sample.speedAccuracy,
                sample.course,
                sample.courseAccuracy,
                sampleDate
            );
        }
    }

    if (outSample != NULL) {
        *outSample = sample;
    }
    if (outLocationObj != NULL) {
        *outLocationObj = cachedObj;
    }
    return YES;
}

__attribute__((visibility("hidden")))
BOOL pt_virtual_location_get_current_with_vacc(double *outLat,
                                                 double *outLon,
                                                 double *outAlt,
                                                 double *outHAcc,
                                                 double *outVAcc,
                                                 double *outSpeed,
                                                 double *outCourse) {
    pt_virtual_loc_sample_t sample = {0};
    if (!ps_loc_get_or_advance_sample(-1.0, &sample, NULL)) {
        return NO;
    }
    if (outLat != NULL) *outLat = sample.latitude;
    if (outLon != NULL) *outLon = sample.longitude;
    if (outAlt != NULL) *outAlt = sample.altitude;
    if (outHAcc != NULL) *outHAcc = sample.horizontalAccuracy;
    if (outVAcc != NULL) *outVAcc = sample.verticalAccuracy;
    if (outSpeed != NULL) *outSpeed = sample.speed;
    if (outCourse != NULL) *outCourse = sample.course;
    return YES;
}

__attribute__((visibility("hidden")))
BOOL pt_virtual_location_get_anchor_generation(uint64_t *outGen) {
    pt_virtual_loc_config_t cfg = ps_get_virtual_location_config();
    if (!cfg.enabled) {
        return NO;
    }
    if (outGen != NULL) {
        *outGen = cfg.generation;
    }
    return YES;
}

__attribute__((visibility("hidden")))
BOOL pt_virtual_location_get_current(double *outLat,
                                     double *outLon,
                                     double *outAlt,
                                     double *outAcc,
                                     double *outSpeed,
                                     double *outCourse) {
    return pt_virtual_location_get_current_with_vacc(
        outLat, outLon, outAlt, outAcc, NULL, outSpeed, outCourse
    );
}

__attribute__((visibility("hidden")))
@interface PSCLUpdaterWeakBox : NSObject
@property (nonatomic, weak) id updater;
@end

@implementation PSCLUpdaterWeakBox
+ (void)load {
    pt_register_hidden_class("PSCLUpdaterWeakBox");
}
@end

__attribute__((visibility("hidden")))
@interface PSVirtualHeadingPayload : NSObject
@property (nonatomic, assign) double magneticHeading;
@property (nonatomic, assign) double trueHeading;
@property (nonatomic, assign) double headingAccuracy;
@property (nonatomic, assign) double x;
@property (nonatomic, assign) double y;
@property (nonatomic, assign) double z;
@property (nonatomic, strong) NSDate *timestamp;
@end

@implementation PSVirtualHeadingPayload
+ (void)load {
    pt_register_hidden_class("PSVirtualHeadingPayload");
}
@end

__attribute__((visibility("hidden")))
@interface PSVirtualLocationManagerState : NSObject {
@public
    os_unfair_lock _lock;
    BOOL _isMainThread;
    CFRunLoopRef _affinityRunLoop;
    BOOL _updatingLocation;
    BOOL _monitoringSigChanges;
    BOOL _updatingHeading;
    uint64_t _locationGen;
    uint64_t _sigChangeGen;
    uint64_t _headingGen;
    id _lastHeading;
    NSDictionary *_lastSigInfo;
}
@end

@implementation PSVirtualLocationManagerState
+ (void)load {
    pt_register_hidden_class("PSVirtualLocationManagerState");
}
- (instancetype)init {
    self = [super init];
    if (self != nil) {
        _lock = OS_UNFAIR_LOCK_INIT;
        _isMainThread = [NSThread isMainThread];
        CFRunLoopRef cur = CFRunLoopGetCurrent();
        _affinityRunLoop = cur ? (CFRunLoopRef)CFRetain(cur) : NULL;
    }
    return self;
}
- (void)dealloc {
    if (_affinityRunLoop != NULL) {
        CFRelease(_affinityRunLoop);
        _affinityRunLoop = NULL;
    }
}
@end

__attribute__((visibility("hidden")))
@interface PSVirtualMonitorState : NSObject {
@public
    os_unfair_lock _lock;
    dispatch_queue_t _queue;
    void (^_handler)(id monitor, id event);
    NSMutableDictionary<NSString *, NSDictionary *> *_conditions;
}
@end

@implementation PSVirtualMonitorState
+ (void)load {
    pt_register_hidden_class("PSVirtualMonitorState");
}
- (instancetype)init {
    self = [super init];
    if (self != nil) {
        _lock = OS_UNFAIR_LOCK_INIT;
        _conditions = [[NSMutableDictionary alloc] init];
    }
    return self;
}
@end

__attribute__((visibility("hidden")))
@interface PSVirtualLocationUpdaterState : NSObject {
@public
    os_unfair_lock _lock;
    dispatch_queue_t _queue;
    void (^_origHandler)(id update);
    BOOL _isHistorical;
    BOOL _active;
    BOOL _realRunning;
    BOOL _historicalDelivered;
    uint64_t _gen;
}
@end

@implementation PSVirtualLocationUpdaterState
+ (void)load {
    pt_register_hidden_class("PSVirtualLocationUpdaterState");
}
- (instancetype)init {
    self = [super init];
    if (self != nil) {
        _lock = OS_UNFAIR_LOCK_INIT;
    }
    return self;
}
@end

static os_unfair_lock s_cl_managers_lock = OS_UNFAIR_LOCK_INIT;
static NSHashTable *s_cl_updating_managers = nil;
static NSHashTable *s_cl_sigchange_managers = nil;
static NSHashTable *s_cl_heading_managers = nil;
static NSHashTable *s_cl_active_updaters = nil;
static dispatch_source_t s_cl_timer = nil;
static BOOL s_cl_timer_suspended = NO;
static BOOL s_cl_prev_enabled = NO;
static uint64_t s_cl_prev_gen = 0ULL;

static PSVirtualLocationManagerState *ps_cl_manager_state(id manager, BOOL createIfMissing) {
    if (manager == nil) {
        return nil;
    }
    os_unfair_lock_lock(&s_cl_managers_lock);
    PSVirtualLocationManagerState *st = objc_getAssociatedObject(manager, &kPSCLManagerStateKey);
    if (st == nil && createIfMissing) {
        st = [[PSVirtualLocationManagerState alloc] init];
        objc_setAssociatedObject(manager, &kPSCLManagerStateKey, st, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    os_unfair_lock_unlock(&s_cl_managers_lock);
    return st;
}

static void ps_cl_dispatch_on_manager_runloop(id manager, void (^block)(void)) {
    if (block == nil) {
        return;
    }
    PSVirtualLocationManagerState *st = ps_cl_manager_state(manager, NO);
    CFRunLoopRef rl = NULL;
    BOOL isMain = YES;
    if (st != nil) {
        os_unfair_lock_lock(&st->_lock);
        isMain = st->_isMainThread;
        rl = st->_affinityRunLoop;
        if (rl != NULL) {
            CFRetain(rl);
        }
        os_unfair_lock_unlock(&st->_lock);
    }
    if (isMain || rl == NULL || rl == CFRunLoopGetMain()) {
        if (rl != NULL) {
            CFRelease(rl);
        }
        dispatch_async(dispatch_get_main_queue(), block);
        return;
    }
    CFRunLoopMode mode = CFRunLoopCopyCurrentMode(rl);
    if (mode != NULL) {
        CFRelease(mode);
        CFRunLoopPerformBlock(rl, kCFRunLoopCommonModes, block);
        CFRunLoopWakeUp(rl);
        CFRelease(rl);
        return;
    }
    CFRelease(rl);
    dispatch_async(dispatch_get_main_queue(), block);
}

static double ps_cl_manager_double_prop(id manager, const char *selName) {
    if (manager == nil) {
        return -1.0;
    }
    SEL sel = sel_registerName(selName);
    if ([manager respondsToSelector:sel]) {
        return ((double (*)(id, SEL))objc_msgSend)(manager, sel);
    }
    return -1.0;
}

static id ps_build_virtual_clupdate(id location) {
    if (location == nil) {
        return nil;
    }
    Class updCls = objc_getClass("CLUpdate");
    if (updCls == Nil) {
        return nil;
    }
    SEL initSel = sel_registerName("initWithLocation:diagnostics:");
    Method m = class_getInstanceMethod(updCls, initSel);
    if (m != NULL) {
        const char *enc = method_getTypeEncoding(m);
        if (enc != NULL && strchr(enc, 'Q') != NULL) {
            typedef id __attribute__((ns_returns_retained)) (*pt_upd_init_fn)(
                id __attribute__((ns_consumed)), SEL, id, uint64_t);
            id allocUpd = [updCls alloc];
            if (allocUpd != nil) {
                id upd = ((pt_upd_init_fn)objc_msgSend)(allocUpd, initSel, location, 0ULL);
                if (upd != nil) {
                    objc_setAssociatedObject(upd, &kPSCLVirtualObjectTagKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    objc_setAssociatedObject(upd, &kPSCLUpdateOverrideLocKey, location, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    return upd;
                }
            }
        }
    }
    id fallbackUpd = [[updCls alloc] init];
    if (fallbackUpd != nil) {
        objc_setAssociatedObject(fallbackUpd, &kPSCLVirtualObjectTagKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(fallbackUpd, &kPSCLUpdateOverrideLocKey, location, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return fallbackUpd;
}

static void ps_cl_deliver_location_to_manager(id manager,
                                              id loc,
                                              double lat,
                                              double lon,
                                              uint64_t anchorGen,
                                              BOOL enforceDistanceFilter) {
    if (manager == nil || loc == nil) {
        return;
    }
    if (enforceDistanceFilter) {
        double distFilter = ps_cl_manager_double_prop(manager, "distanceFilter");
        if (distFilter > 0.0) {
            NSDictionary *lastInfo = objc_getAssociatedObject(manager, &kPSCLLastDeliveredInfoKey);
            if ([lastInfo isKindOfClass:[NSDictionary class]]) {
                uint64_t lastGen = [lastInfo[@"gen"] unsignedLongLongValue];
                if (lastGen == anchorGen) {
                    double lastLat = [lastInfo[@"lat"] doubleValue];
                    double lastLon = [lastInfo[@"lon"] doubleValue];
                    if (ps_cl_distance_meters(lastLat, lastLon, lat, lon) < distFilter) {
                        return;
                    }
                }
            }
        }
    }

    SEL delSel = sel_registerName("delegate");
    if (![manager respondsToSelector:delSel]) {
        return;
    }
    id delegate = ((id (*)(id, SEL))objc_msgSend)(manager, delSel);
    if (delegate == nil) {
        return;
    }

    objc_setAssociatedObject(manager,
                             &kPSCLLastDeliveredInfoKey,
                             @{ @"lat": @(lat), @"lon": @(lon), @"gen": @(anchorGen) },
                             OBJC_ASSOCIATION_COPY_NONATOMIC);
    id prevLoc = objc_getAssociatedObject(manager, &kPSCLLastSentLocationKey);
    objc_setAssociatedObject(manager, &kPSCLLastSentLocationKey, loc, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    SEL updateLocationsSel = sel_registerName("locationManager:didUpdateLocations:");
    SEL legacyUpdateSel = sel_registerName("locationManager:didUpdateToLocation:fromLocation:");
    if ([delegate respondsToSelector:updateLocationsSel]) {
        ((void (*)(id, SEL, id, NSArray *))objc_msgSend)(delegate, updateLocationsSel, manager, @[loc]);
    } else if ([delegate respondsToSelector:legacyUpdateSel]) {
        ((void (*)(id, SEL, id, id, id))objc_msgSend)(delegate, legacyUpdateSel, manager, loc, prevLoc ?: loc);
    }
}

static void ps_cl_deliver_to_updater(id updater, id loc) {
    if (updater == nil || loc == nil) {
        return;
    }
    PSVirtualLocationUpdaterState *state = objc_getAssociatedObject(updater, &kPSCLUpdaterStateKey);
    if (state == nil) {
        return;
    }
    os_unfair_lock_lock(&state->_lock);
    BOOL canDeliver = (state->_active && state->_origHandler != nil &&
                       !(state->_isHistorical && state->_historicalDelivered));
    os_unfair_lock_unlock(&state->_lock);
    if (!canDeliver) {
        return;
    }
    id upd = ps_build_virtual_clupdate(loc);
    if (upd == nil) {
        return;
    }
    os_unfair_lock_lock(&state->_lock);
    if (!state->_active || state->_origHandler == nil ||
        (state->_isHistorical && state->_historicalDelivered)) {
        os_unfair_lock_unlock(&state->_lock);
        return;
    }
    dispatch_queue_t q = state->_queue ?: dispatch_get_main_queue();
    void (^handler)(id) = state->_origHandler;
    uint64_t expectedGen = state->_gen;
    BOOL sendHistoricalEnd = NO;
    if (state->_isHistorical) {
        state->_historicalDelivered = YES;
        sendHistoricalEnd = YES;
    }
    os_unfair_lock_unlock(&state->_lock);
    __weak PSVirtualLocationUpdaterState *weakSt = state;
    dispatch_async(q, ^{
        PSVirtualLocationUpdaterState *curSt = weakSt;
        if (curSt == nil) {
            return;
        }
        os_unfair_lock_lock(&curSt->_lock);
        BOOL stillValid = (curSt->_active && curSt->_gen == expectedGen && curSt->_origHandler != nil);
        os_unfair_lock_unlock(&curSt->_lock);
        if (!stillValid) {
            return;
        }
        handler(upd);
        if (sendHistoricalEnd) {
            handler(nil);
        }
    });
}

static void ps_cl_sync_updaters_real_running(NSArray *updaters, BOOL wantRunning) {
    if (updaters.count == 0) {
        return;
    }
    SEL sel = sel_registerName(wantRunning ? "pm_ps_cl_updater_resume" : "pm_ps_cl_updater_pause");
    for (id upd in updaters) {
        PSVirtualLocationUpdaterState *st = objc_getAssociatedObject(upd, &kPSCLUpdaterStateKey);
        if (st == nil) {
            continue;
        }
        BOOL shouldCall = NO;
        dispatch_queue_t uq = nil;
        os_unfair_lock_lock(&st->_lock);
        if (wantRunning) {
            if (st->_active && !st->_realRunning && [upd respondsToSelector:sel]) {
                st->_realRunning = YES;
                shouldCall = YES;
                uq = st->_queue ?: dispatch_get_main_queue();
            }
        } else if (st->_realRunning) {
            st->_realRunning = NO;
            if ([upd respondsToSelector:sel]) {
                shouldCall = YES;
                uq = st->_queue ?: dispatch_get_main_queue();
            }
        }
        os_unfair_lock_unlock(&st->_lock);
        if (shouldCall) {
            dispatch_async(uq, ^{
                ((void (*)(id, SEL))objc_msgSend)(upd, sel);
            });
        }
    }
}

static id ps_build_virtual_clheading(id manager, double courseDeg, BOOL hasCourse, double *outMagHeadingDeg) {
    Class cls = objc_getClass("CLHeading");
    if (cls == Nil) {
        return nil;
    }
    double magHeading = 0.0, acc = 12.0, mx = 0.0, my = 0.0, mz = -40.0;
    (void)pt_cm_get_current_heading_and_mag(&magHeading, &acc, &mx, &my, &mz);
    double trueHeading = (hasCourse && courseDeg >= 0.0) ? courseDeg : magHeading;
    if (outMagHeadingDeg != NULL) {
        *outMagHeadingDeg = magHeading;
    }

    if (manager != nil) {
        double filter = ps_cl_manager_double_prop(manager, "headingFilter");
        PSVirtualLocationManagerState *st = ps_cl_manager_state(manager, NO);
        id prev = nil;
        if (st != nil) {
            os_unfair_lock_lock(&st->_lock);
            prev = st->_lastHeading;
            os_unfair_lock_unlock(&st->_lock);
        }
        if (prev != nil && filter > 0.0 && filter < 360.0) {
            PSVirtualHeadingPayload *pp = objc_getAssociatedObject(prev, &kPSCLHeadingPayloadKey);
            if (pp != nil) {
                double diff = fabs(magHeading - pp.magneticHeading);
                if (diff > 180.0) {
                    diff = 360.0 - diff;
                }
                if (diff < filter) {
                    return nil;
                }
            }
        }
    }

    id headingObj = [[cls alloc] init];
    if (headingObj == nil) {
        return nil;
    }
    PSVirtualHeadingPayload *payload = [[PSVirtualHeadingPayload alloc] init];
    payload.magneticHeading = magHeading;
    payload.trueHeading = trueHeading;
    payload.headingAccuracy = acc;
    payload.x = mx;
    payload.y = my;
    payload.z = mz;
    payload.timestamp = [NSDate date];
    objc_setAssociatedObject(headingObj, &kPSCLHeadingPayloadKey, payload, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (manager != nil) {
        PSVirtualLocationManagerState *st = ps_cl_manager_state(manager, YES);
        if (st != nil) {
            os_unfair_lock_lock(&st->_lock);
            st->_lastHeading = headingObj;
            os_unfair_lock_unlock(&st->_lock);
        }
    }
    return headingObj;
}

static void ps_cl_deliver_heading_to_manager(id manager, id headingObj) {
    if (manager == nil || headingObj == nil) {
        return;
    }
    SEL delSel = sel_registerName("delegate");
    if (![manager respondsToSelector:delSel]) {
        return;
    }
    id delegate = ((id (*)(id, SEL))objc_msgSend)(manager, delSel);
    if (delegate == nil) {
        return;
    }
    SEL updSel = sel_registerName("locationManager:didUpdateHeading:");
    if ([delegate respondsToSelector:updSel]) {
        ((void (*)(id, SEL, id, id))objc_msgSend)(delegate, updSel, manager, headingObj);
    }
}

static void ps_cl_ensure_timer_running(void) {
    os_unfair_lock_lock(&s_cl_managers_lock);
    if (s_cl_timer == nil) {
        dispatch_queue_t q = dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0);
        dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
        if (timer != nil) {
            dispatch_source_set_timer(timer,
                                      dispatch_time(DISPATCH_TIME_NOW, (int64_t)(200 * NSEC_PER_MSEC)),
                                      NSEC_PER_SEC,
                                      100 * NSEC_PER_MSEC);
            dispatch_source_set_event_handler(timer, ^{
                pt_virtual_loc_config_t cfg = ps_get_virtual_location_config();
                os_unfair_lock_lock(&s_cl_managers_lock);
                NSArray *managers = [s_cl_updating_managers allObjects];
                NSArray *sigManagers = [s_cl_sigchange_managers allObjects];
                NSArray *headingManagers = [s_cl_heading_managers allObjects];
                NSArray *updaters = [s_cl_active_updaters allObjects];
                BOOL wasEnabled = s_cl_prev_enabled;
                if (managers.count == 0 && sigManagers.count == 0 &&
                    headingManagers.count == 0 && updaters.count == 0) {
                    if (s_cl_timer != nil && !s_cl_timer_suspended) {
                        dispatch_suspend(s_cl_timer);
                        s_cl_timer_suspended = YES;
                    }
                    os_unfair_lock_unlock(&s_cl_managers_lock);
                    return;
                }
                s_cl_prev_enabled = cfg.enabled;
                s_cl_prev_gen = cfg.generation;
                os_unfair_lock_unlock(&s_cl_managers_lock);

                double headingCourse = (cfg.course >= 0.0) ? cfg.course : 0.0;
                BOOL headingCourseValid = NO;
                if (cfg.enabled) {
                    pt_virtual_loc_sample_t sample = {0};
                    id baseLoc = nil;
                    if (ps_loc_get_or_advance_sample(-1.0, &sample, &baseLoc) && baseLoc != nil) {
                        headingCourse = sample.course;
                        headingCourseValid = (cfg.course >= 0.0);
                        if (!wasEnabled) {
                            ps_cl_sync_updaters_real_running(updaters, NO);
                        }
                        for (id upd in updaters) {
                            ps_cl_deliver_to_updater(upd, baseLoc);
                        }
                    }
                    for (id mgr in managers) {
                        PSVirtualLocationManagerState *st = ps_cl_manager_state(mgr, NO);
                        uint64_t gen = 0ULL;
                        if (st != nil) {
                            os_unfair_lock_lock(&st->_lock);
                            BOOL active = st->_updatingLocation;
                            gen = st->_locationGen;
                            os_unfair_lock_unlock(&st->_lock);
                            if (!active) continue;
                        }
                        __weak id weakMgr = mgr;
                        ps_cl_dispatch_on_manager_runloop(mgr, ^{
                            id strongMgr = weakMgr;
                            if (strongMgr == nil) return;
                            PSVirtualLocationManagerState *curSt = ps_cl_manager_state(strongMgr, NO);
                            if (curSt != nil) {
                                os_unfair_lock_lock(&curSt->_lock);
                                BOOL ok = (curSt->_updatingLocation && curSt->_locationGen == gen);
                                os_unfair_lock_unlock(&curSt->_lock);
                                if (!ok) return;
                            }
                            SEL stopSel = sel_registerName("pm_ps_cl_stopUpdatingLocation");
                            if (!wasEnabled && [strongMgr respondsToSelector:stopSel]) {
                                ((void (*)(id, SEL))objc_msgSend)(strongMgr, stopSel);
                            }
                            double desired = ps_cl_manager_double_prop(strongMgr, "desiredAccuracy");
                            pt_virtual_loc_sample_t mgrSample = sample;
                            id mgrLoc = baseLoc;
                            if (desired >= 100.0) {
                                (void)ps_loc_get_or_advance_sample(desired, &mgrSample, &mgrLoc);
                            }
                            ps_cl_deliver_location_to_manager(
                                strongMgr, mgrLoc, mgrSample.latitude, mgrSample.longitude, mgrSample.anchorGen, YES
                            );
                        });
                    }
                    for (id mgr in sigManagers) {
                        PSVirtualLocationManagerState *st = ps_cl_manager_state(mgr, YES);
                        if (st == nil) continue;
                        os_unfair_lock_lock(&st->_lock);
                        BOOL active = st->_monitoringSigChanges;
                        uint64_t gen = st->_sigChangeGen;
                        NSDictionary *lastSig = st->_lastSigInfo;
                        os_unfair_lock_unlock(&st->_lock);
                        if (!active) continue;

                        BOOL shouldDeliver = (lastSig == nil);
                        if (!shouldDeliver) {
                            uint64_t lastGen = [lastSig[@"gen"] unsignedLongLongValue];
                            double lastLat = [lastSig[@"lat"] doubleValue];
                            double lastLon = [lastSig[@"lon"] doubleValue];
                            if (lastGen != sample.anchorGen ||
                                ps_cl_distance_meters(lastLat, lastLon, sample.latitude, sample.longitude) >= 500.0) {
                                shouldDeliver = YES;
                            }
                        }
                        if (!shouldDeliver && wasEnabled) continue;

                        __weak id weakMgr = mgr;
                        ps_cl_dispatch_on_manager_runloop(mgr, ^{
                            id strongMgr = weakMgr;
                            if (strongMgr == nil) return;
                            PSVirtualLocationManagerState *curSt = ps_cl_manager_state(strongMgr, NO);
                            if (curSt != nil) {
                                os_unfair_lock_lock(&curSt->_lock);
                                BOOL ok = (curSt->_monitoringSigChanges && curSt->_sigChangeGen == gen);
                                if (ok) {
                                    curSt->_lastSigInfo = @{
                                        @"lat": @(sample.latitude),
                                        @"lon": @(sample.longitude),
                                        @"gen": @(sample.anchorGen)
                                    };
                                }
                                os_unfair_lock_unlock(&curSt->_lock);
                                if (!ok) return;
                            }
                            SEL stopSigSel = sel_registerName("pm_ps_cl_stopMonitoringSignificantLocationChanges");
                            if (!wasEnabled && [strongMgr respondsToSelector:stopSigSel]) {
                                ((void (*)(id, SEL))objc_msgSend)(strongMgr, stopSigSel);
                            }
                            ps_cl_deliver_location_to_manager(
                                strongMgr, baseLoc, sample.latitude, sample.longitude, sample.anchorGen, NO
                            );
                        });
                    }
                } else if (wasEnabled) {
                    for (id mgr in managers) {
                        __weak id weakMgr = mgr;
                        ps_cl_dispatch_on_manager_runloop(mgr, ^{
                            id strongMgr = weakMgr;
                            SEL startSel = sel_registerName("pm_ps_cl_startUpdatingLocation");
                            if (strongMgr != nil && [strongMgr respondsToSelector:startSel]) {
                                ((void (*)(id, SEL))objc_msgSend)(strongMgr, startSel);
                            }
                        });
                    }
                    for (id mgr in sigManagers) {
                        __weak id weakMgr = mgr;
                        ps_cl_dispatch_on_manager_runloop(mgr, ^{
                            id strongMgr = weakMgr;
                            SEL startSigSel = sel_registerName("pm_ps_cl_startMonitoringSignificantLocationChanges");
                            if (strongMgr != nil && [strongMgr respondsToSelector:startSigSel]) {
                                ((void (*)(id, SEL))objc_msgSend)(strongMgr, startSigSel);
                            }
                        });
                    }
                    ps_cl_sync_updaters_real_running(updaters, YES);
                }

                if (headingManagers.count > 0 && (cfg.enabled || pt_is_bypass_enabled())) {
                    for (id mgr in headingManagers) {
                        PSVirtualLocationManagerState *st = ps_cl_manager_state(mgr, NO);
                        uint64_t gen = 0ULL;
                        if (st != nil) {
                            os_unfair_lock_lock(&st->_lock);
                            BOOL active = st->_updatingHeading;
                            gen = st->_headingGen;
                            os_unfair_lock_unlock(&st->_lock);
                            if (!active) continue;
                        }
                        id headingObj = ps_build_virtual_clheading(mgr, headingCourse, headingCourseValid, NULL);
                        if (headingObj == nil) continue;
                        __weak id weakMgr = mgr;
                        ps_cl_dispatch_on_manager_runloop(mgr, ^{
                            id strongMgr = weakMgr;
                            if (strongMgr == nil) return;
                            PSVirtualLocationManagerState *curSt = ps_cl_manager_state(strongMgr, NO);
                            if (curSt != nil) {
                                os_unfair_lock_lock(&curSt->_lock);
                                BOOL ok = (curSt->_updatingHeading && curSt->_headingGen == gen);
                                os_unfair_lock_unlock(&curSt->_lock);
                                if (!ok) return;
                            }
                            ps_cl_deliver_heading_to_manager(strongMgr, headingObj);
                        });
                    }
                }
            });
            dispatch_resume(timer);
            s_cl_timer = timer;
            s_cl_timer_suspended = NO;
        }
    } else if (s_cl_timer_suspended) {
        dispatch_resume(s_cl_timer);
        s_cl_timer_suspended = NO;
    }
    os_unfair_lock_unlock(&s_cl_managers_lock);
}

static void ps_cl_track_object(NSHashTable * __strong *slot, id obj, BOOL add) {
    if (obj == nil) {
        return;
    }
    os_unfair_lock_lock(&s_cl_managers_lock);
    if (add) {
        if (*slot == nil) {
            *slot = [NSHashTable weakObjectsHashTable];
        }
        [*slot addObject:obj];
    } else {
        [*slot removeObject:obj];
    }
    os_unfair_lock_unlock(&s_cl_managers_lock);
    if (add) {
        ps_cl_ensure_timer_running();
    }
}

static void ps_cl_notify_authorization(id manager) {
    if (manager == nil) {
        return;
    }
    __weak id weakMgr = manager;
    ps_cl_dispatch_on_manager_runloop(manager, ^{
        id strongMgr = weakMgr;
        if (strongMgr == nil) {
            return;
        }
        SEL delSel = sel_registerName("delegate");
        if (![strongMgr respondsToSelector:delSel]) {
            return;
        }
        id delegate = ((id (*)(id, SEL))objc_msgSend)(strongMgr, delSel);
        if (delegate == nil) {
            return;
        }
        int status = atomic_load_explicit(&s_cl_virtual_auth_status, memory_order_acquire);
        SEL modernSel = sel_registerName("locationManagerDidChangeAuthorization:");
        SEL legacySel = sel_registerName("locationManager:didChangeAuthorizationStatus:");
        if ([delegate respondsToSelector:modernSel]) {
            ((void (*)(id, SEL, id))objc_msgSend)(delegate, modernSel, strongMgr);
        } else if ([delegate respondsToSelector:legacySel]) {
            ((void (*)(id, SEL, id, int))objc_msgSend)(delegate, legacySel, strongMgr, status);
        }
    });
}

static void (^ps_cl_wrap_updater_handler(PSCLUpdaterWeakBox *box, void (^origHandler)(id)))(id) {
    if (origHandler == nil) {
        return nil;
    }
    void (^origCopy)(id) = [origHandler copy];
    return [^(id update) {
        pt_virtual_loc_config_t cfg = ps_get_virtual_location_config();
        if (cfg.enabled) {
            id loc = nil;
            pt_virtual_loc_sample_t sample = {0};
            if (ps_loc_get_or_advance_sample(-1.0, &sample, &loc) && loc != nil) {
                id strongUpdater = box.updater;
                if (strongUpdater != nil && update != nil) {
                    id existingTag = objc_getAssociatedObject(update, &kPSCLVirtualObjectTagKey);
                    if (existingTag == nil) {
                        id patchedUpd = ps_build_virtual_clupdate(loc);
                        if (patchedUpd != nil) {
                            origCopy(patchedUpd);
                            return;
                        }
                    }
                }
            }
        }
        origCopy(update);
    } copy];
}

__attribute__((visibility("hidden")))
@interface PSSwizzleHooks (PlayShadowCoreLocation)
- (id) pm_ps_cl_mgr_init __attribute__((objc_method_family(init)));
- (void) pm_ps_cl_setDelegate:(id)delegate;
- (BOOL) pm_ps_cl_headingAvailable_inst;
+ (BOOL) pm_ps_cl_headingAvailable;
+ (BOOL) pm_ps_cl_significantLocationChangeMonitoringAvailable;
+ (BOOL) pm_ps_cl_isRangingAvailable;
+ (BOOL) pm_ps_cl_isMonitoringAvailableForClass:(Class)regionClass;
- (void) pm_ps_cl_startUpdatingHeading;
- (void) pm_ps_cl_stopUpdatingHeading;
- (id) pm_ps_cl_heading;
- (id) pm_ps_cl_heading_copyWithZone:(NSZone *)zone NS_RETURNS_RETAINED;
- (NSString *) pm_ps_cl_heading_description;
- (NSString *) pm_ps_cl_heading_shortDescription;
- (void) pm_ps_cl_heading_encodeWithCoder:(NSCoder *)coder;
- (void) pm_ps_cl_dismissHeadingCalibrationDisplay;
+ (void) pm_ps_cl_monitor_requestWithConfiguration:(id)config completion:(void (^)(id monitor))completion;
- (void) pm_ps_cl_monitor_addCondition:(id)condition identifier:(NSString *)identifier;
- (void) pm_ps_cl_monitor_addCondition:(id)condition identifier:(NSString *)identifier assumedState:(NSUInteger)assumedState;
- (void) pm_ps_cl_monitor_removeConditionWithIdentifier:(NSString *)identifier;
- (id) pm_ps_cl_updater_initWithRegName:(const char *)msgName
                         messagePayload:(id)payload
                        locationManager:(id)mgr
                                  queue:(dispatch_queue_t)queue
                                handler:(void (^)(id update))handler
                      connectionManager:(id)connMgr __attribute__((objc_method_family(init)));
- (id) pm_ps_cl_updater_initWithRegName:(const char *)msgName
                         messagePayload:(id)payload
                        locationManager:(id)mgr
                                  queue:(dispatch_queue_t)queue
                                handler:(void (^)(id update))handler __attribute__((objc_method_family(init)));
@end

@implementation PSSwizzleHooks (PlayShadowCoreLocation)

- (id) pm_ps_cl_mgr_init {
    self = [self pm_ps_cl_mgr_init];
    if (self != nil) {
        (void)ps_cl_manager_state(self, YES);
    }
    return self;
}

- (void) pm_ps_cl_setDelegate:(id)delegate {
    [self pm_ps_cl_setDelegate:delegate];
    if (delegate != nil && ps_get_virtual_location_config().enabled) {
        ps_cl_notify_authorization(self);
    }
}

+ (BOOL) pm_ps_cl_locationServicesEnabled {
    pt_virtual_loc_config_t cfg = ps_get_virtual_location_config();
    if (cfg.enabled) {
        return YES;
    }
    return [self pm_ps_cl_locationServicesEnabled];
}

+ (BOOL) pm_ps_cl_headingAvailable {
    const void *caller = __builtin_return_address(0);
    if (![PTSafeMode isActive] &&
        (ps_get_virtual_location_config().enabled ||
         (pt_is_bypass_enabled() && !ps_is_effective_system_or_playtools_caller(caller)))) {
        return YES;
    }
    return [self pm_ps_cl_headingAvailable];
}

- (BOOL) pm_ps_cl_headingAvailable_inst {
    const void *caller = __builtin_return_address(0);
    if (![PTSafeMode isActive] &&
        (ps_get_virtual_location_config().enabled ||
         (pt_is_bypass_enabled() && !ps_is_effective_system_or_playtools_caller(caller)))) {
        return YES;
    }
    return [self pm_ps_cl_headingAvailable_inst];
}

+ (BOOL) pm_ps_cl_significantLocationChangeMonitoringAvailable {
    const void *caller = __builtin_return_address(0);
    if (![PTSafeMode isActive] &&
        (ps_get_virtual_location_config().enabled ||
         (pt_is_bypass_enabled() && !ps_is_effective_system_or_playtools_caller(caller)))) {
        return YES;
    }
    return [self pm_ps_cl_significantLocationChangeMonitoringAvailable];
}

+ (BOOL) pm_ps_cl_isRangingAvailable {
    const void *caller = __builtin_return_address(0);
    if (![PTSafeMode isActive] &&
        (ps_get_virtual_location_config().enabled ||
         (pt_is_bypass_enabled() && !ps_is_effective_system_or_playtools_caller(caller)))) {
        return YES;
    }
    return [self pm_ps_cl_isRangingAvailable];
}

+ (BOOL) pm_ps_cl_isMonitoringAvailableForClass:(Class)regionClass {
    const void *caller = __builtin_return_address(0);
    if (![PTSafeMode isActive] &&
        (ps_get_virtual_location_config().enabled ||
         (pt_is_bypass_enabled() && !ps_is_effective_system_or_playtools_caller(caller)))) {
        if (regionClass == Nil) {
            return NO;
        }
        Class circCls = objc_getClass("CLCircularRegion");
        Class beaconCls = objc_getClass("CLBeaconRegion");
        if ((circCls != Nil && [regionClass isSubclassOfClass:circCls]) ||
            (beaconCls != Nil && [regionClass isSubclassOfClass:beaconCls])) {
            return YES;
        }
        return NO;
    }
    return [self pm_ps_cl_isMonitoringAvailableForClass:regionClass];
}

+ (int) pm_ps_cl_cls_authorizationStatus {
    int orig = [self pm_ps_cl_cls_authorizationStatus];
    pt_virtual_loc_config_t cfg = ps_get_virtual_location_config();
    if (cfg.enabled) {
        return (orig == 3) ? 3 : atomic_load_explicit(&s_cl_virtual_auth_status, memory_order_acquire);
    }
    return orig;
}

- (int) pm_ps_cl_authorizationStatus {
    int orig = [self pm_ps_cl_authorizationStatus];
    pt_virtual_loc_config_t cfg = ps_get_virtual_location_config();
    if (cfg.enabled) {
        return (orig == 3) ? 3 : atomic_load_explicit(&s_cl_virtual_auth_status, memory_order_acquire);
    }
    return orig;
}

- (NSInteger) pm_ps_cl_accuracyAuthorization {
    pt_virtual_loc_config_t cfg = ps_get_virtual_location_config();
    if (cfg.enabled) {
        return 0; // Full accuracy
    }
    return [self pm_ps_cl_accuracyAuthorization];
}

- (id) pm_ps_cl_location {
    double desired = ps_cl_manager_double_prop(self, "desiredAccuracy");
    id vloc = nil;
    if (ps_loc_get_or_advance_sample(desired, NULL, &vloc) && vloc != nil) {
        return vloc;
    }
    return [self pm_ps_cl_location];
}

- (void) pm_ps_cl_requestWhenInUseAuthorization {
    pt_virtual_loc_config_t cfg = ps_get_virtual_location_config();
    if (cfg.enabled) {
        ps_cl_notify_authorization(self);
        return;
    }
    [self pm_ps_cl_requestWhenInUseAuthorization];
}

- (void) pm_ps_cl_requestAlwaysAuthorization {
    pt_virtual_loc_config_t cfg = ps_get_virtual_location_config();
    if (cfg.enabled) {
        atomic_store_explicit(&s_cl_virtual_auth_status, 3, memory_order_release);
        ps_cl_notify_authorization(self);
        return;
    }
    [self pm_ps_cl_requestAlwaysAuthorization];
}

static BOOL ps_cl_deliver_immediate_if_enabled(id manager, uint64_t expectedGen, BOOL isSigChange, BOOL isOneShot) {
    double desired = ps_cl_manager_double_prop(manager, "desiredAccuracy");
    pt_virtual_loc_sample_t sample = {0};
    id vloc = nil;
    if (ps_loc_get_or_advance_sample(desired, &sample, &vloc) && vloc != nil) {
        __weak id weakMgr = manager;
        ps_cl_dispatch_on_manager_runloop(manager, ^{
            id strongMgr = weakMgr;
            if (strongMgr == nil) {
                return;
            }
            if (!isOneShot) {
                PSVirtualLocationManagerState *st = ps_cl_manager_state(strongMgr, NO);
                if (st != nil) {
                    os_unfair_lock_lock(&st->_lock);
                    BOOL active = isSigChange ? (st->_monitoringSigChanges && st->_sigChangeGen == expectedGen)
                                              : (st->_updatingLocation && st->_locationGen == expectedGen);
                    if (active && isSigChange) {
                        st->_lastSigInfo = @{
                            @"lat": @(sample.latitude),
                            @"lon": @(sample.longitude),
                            @"gen": @(sample.anchorGen)
                        };
                    }
                    os_unfair_lock_unlock(&st->_lock);
                    if (!active) {
                        return;
                    }
                }
            }
            ps_cl_deliver_location_to_manager(strongMgr, vloc, sample.latitude, sample.longitude, sample.anchorGen, NO);
        });
        return YES;
    }
    return NO;
}

- (void) pm_ps_cl_startUpdatingLocation {
    PSVirtualLocationManagerState *st = ps_cl_manager_state(self, YES);
    uint64_t gen = 0ULL;
    if (st != nil) {
        os_unfair_lock_lock(&st->_lock);
        st->_updatingLocation = YES;
        gen = ++st->_locationGen;
        os_unfair_lock_unlock(&st->_lock);
    }
    ps_cl_track_object(&s_cl_updating_managers, self, YES);
    if (ps_cl_deliver_immediate_if_enabled(self, gen, NO, NO)) {
        return;
    }
    [self pm_ps_cl_startUpdatingLocation];
}

- (void) pm_ps_cl_stopUpdatingLocation {
    PSVirtualLocationManagerState *st = ps_cl_manager_state(self, NO);
    if (st != nil) {
        os_unfair_lock_lock(&st->_lock);
        st->_updatingLocation = NO;
        st->_locationGen++;
        os_unfair_lock_unlock(&st->_lock);
    }
    ps_cl_track_object(&s_cl_updating_managers, self, NO);
    [self pm_ps_cl_stopUpdatingLocation];
}

- (void) pm_ps_cl_startMonitoringSignificantLocationChanges {
    PSVirtualLocationManagerState *st = ps_cl_manager_state(self, YES);
    uint64_t gen = 0ULL;
    if (st != nil) {
        os_unfair_lock_lock(&st->_lock);
        st->_monitoringSigChanges = YES;
        gen = ++st->_sigChangeGen;
        os_unfair_lock_unlock(&st->_lock);
    }
    ps_cl_track_object(&s_cl_sigchange_managers, self, YES);
    if (ps_cl_deliver_immediate_if_enabled(self, gen, YES, NO)) {
        return;
    }
    [self pm_ps_cl_startMonitoringSignificantLocationChanges];
}

- (void) pm_ps_cl_stopMonitoringSignificantLocationChanges {
    PSVirtualLocationManagerState *st = ps_cl_manager_state(self, NO);
    if (st != nil) {
        os_unfair_lock_lock(&st->_lock);
        st->_monitoringSigChanges = NO;
        st->_sigChangeGen++;
        os_unfair_lock_unlock(&st->_lock);
    }
    ps_cl_track_object(&s_cl_sigchange_managers, self, NO);
    [self pm_ps_cl_stopMonitoringSignificantLocationChanges];
}

- (void) pm_ps_cl_requestLocation {
    if (ps_cl_deliver_immediate_if_enabled(self, 0ULL, NO, YES)) {
        return;
    }
    [self pm_ps_cl_requestLocation];
}

- (void) pm_ps_cl_startUpdatingHeading {
    pt_virtual_loc_config_t cfg = ps_get_virtual_location_config();
    Class clCls = objc_getClass("CLLocationManager");
    BOOL realHeadingAvail = (clCls != Nil && [clCls respondsToSelector:@selector(pm_ps_cl_headingAvailable)])
        ? ((BOOL (*)(id, SEL))objc_msgSend)((id)clCls, @selector(pm_ps_cl_headingAvailable))
        : NO;
    BOOL bypassHeading = (![PTSafeMode isActive] &&
                          (cfg.enabled || (pt_is_bypass_enabled() && !realHeadingAvail)));
    if (!cfg.enabled && !bypassHeading) {
        [self pm_ps_cl_startUpdatingHeading];
        return;
    }
    PSVirtualLocationManagerState *st = ps_cl_manager_state(self, YES);
    uint64_t gen = 0ULL;
    if (st != nil) {
        os_unfair_lock_lock(&st->_lock);
        st->_updatingHeading = YES;
        gen = ++st->_headingGen;
        os_unfair_lock_unlock(&st->_lock);
    }
    ps_cl_track_object(&s_cl_heading_managers, self, YES);
    id headingObj = ps_build_virtual_clheading(self, cfg.course, (cfg.enabled && cfg.course >= 0.0), NULL);
    if (headingObj != nil) {
        __weak id weakMgr = self;
        ps_cl_dispatch_on_manager_runloop(self, ^{
            id strongMgr = weakMgr;
            if (strongMgr == nil) return;
            PSVirtualLocationManagerState *curSt = ps_cl_manager_state(strongMgr, NO);
            if (curSt != nil) {
                os_unfair_lock_lock(&curSt->_lock);
                BOOL ok = (curSt->_updatingHeading && curSt->_headingGen == gen);
                os_unfair_lock_unlock(&curSt->_lock);
                if (!ok) return;
            }
            ps_cl_deliver_heading_to_manager(strongMgr, headingObj);
        });
    }
}

- (void) pm_ps_cl_stopUpdatingHeading {
    PSVirtualLocationManagerState *st = ps_cl_manager_state(self, NO);
    if (st != nil) {
        os_unfair_lock_lock(&st->_lock);
        st->_updatingHeading = NO;
        st->_headingGen++;
        os_unfair_lock_unlock(&st->_lock);
    }
    ps_cl_track_object(&s_cl_heading_managers, self, NO);
    [self pm_ps_cl_stopUpdatingHeading];
}

- (id) pm_ps_cl_heading {
    pt_virtual_loc_config_t cfg = ps_get_virtual_location_config();
    if (![PTSafeMode isActive] &&
        (cfg.enabled || (pt_is_bypass_enabled() &&
                         !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))))) {
        PSVirtualLocationManagerState *st = ps_cl_manager_state(self, NO);
        if (st != nil) {
            os_unfair_lock_lock(&st->_lock);
            id cached = st->_lastHeading;
            os_unfair_lock_unlock(&st->_lock);
            if (cached != nil) {
                return cached;
            }
        }
        return ps_build_virtual_clheading(self, cfg.course, (cfg.enabled && cfg.course >= 0.0), NULL);
    }
    return [self pm_ps_cl_heading];
}

- (void) pm_ps_cl_dismissHeadingCalibrationDisplay {
    if (![PTSafeMode isActive] && ps_get_virtual_location_config().enabled) {
        return;
    }
    [self pm_ps_cl_dismissHeadingCalibrationDisplay];
}

- (double) pm_ps_cl_heading_magneticHeading {
    PSVirtualHeadingPayload *p = objc_getAssociatedObject(self, &kPSCLHeadingPayloadKey);
    return p ? p.magneticHeading : [self pm_ps_cl_heading_magneticHeading];
}
- (double) pm_ps_cl_heading_trueHeading {
    PSVirtualHeadingPayload *p = objc_getAssociatedObject(self, &kPSCLHeadingPayloadKey);
    return p ? p.trueHeading : [self pm_ps_cl_heading_trueHeading];
}
- (double) pm_ps_cl_heading_headingAccuracy {
    PSVirtualHeadingPayload *p = objc_getAssociatedObject(self, &kPSCLHeadingPayloadKey);
    return p ? p.headingAccuracy : [self pm_ps_cl_heading_headingAccuracy];
}
- (double) pm_ps_cl_heading_x {
    PSVirtualHeadingPayload *p = objc_getAssociatedObject(self, &kPSCLHeadingPayloadKey);
    return p ? p.x : [self pm_ps_cl_heading_x];
}
- (double) pm_ps_cl_heading_y {
    PSVirtualHeadingPayload *p = objc_getAssociatedObject(self, &kPSCLHeadingPayloadKey);
    return p ? p.y : [self pm_ps_cl_heading_y];
}
- (double) pm_ps_cl_heading_z {
    PSVirtualHeadingPayload *p = objc_getAssociatedObject(self, &kPSCLHeadingPayloadKey);
    return p ? p.z : [self pm_ps_cl_heading_z];
}
- (id) pm_ps_cl_heading_timestamp {
    PSVirtualHeadingPayload *p = objc_getAssociatedObject(self, &kPSCLHeadingPayloadKey);
    return p ? p.timestamp : [self pm_ps_cl_heading_timestamp];
}
- (id) pm_ps_cl_heading_copyWithZone:(NSZone *)zone NS_RETURNS_RETAINED {
    PSVirtualHeadingPayload *p = objc_getAssociatedObject(self, &kPSCLHeadingPayloadKey);
    if (p != nil) {
        id copyObj = [[[self class] allocWithZone:zone] init];
        if (copyObj != nil) {
            objc_setAssociatedObject(copyObj, &kPSCLHeadingPayloadKey, p, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            return copyObj;
        }
    }
    return [self pm_ps_cl_heading_copyWithZone:zone];
}

- (NSString *) pm_ps_cl_heading_description {
    PSVirtualHeadingPayload *p = objc_getAssociatedObject(self, &kPSCLHeadingPayloadKey);
    if (p != nil) {
        return [NSString stringWithFormat:
                @"magneticHeading %.2f trueHeading %.2f accuracy %.2f x %+.3f y %+.3f z %+.3f @ %@",
                p.magneticHeading, p.trueHeading, p.headingAccuracy, p.x, p.y, p.z, p.timestamp];
    }
    return [self pm_ps_cl_heading_description];
}

- (NSString *) pm_ps_cl_heading_shortDescription {
    PSVirtualHeadingPayload *p = objc_getAssociatedObject(self, &kPSCLHeadingPayloadKey);
    if (p != nil) {
        return [NSString stringWithFormat:@"magHeading %.2f trueHeading %.2f", p.magneticHeading, p.trueHeading];
    }
    return [self pm_ps_cl_heading_shortDescription];
}

- (void) pm_ps_cl_heading_encodeWithCoder:(NSCoder *)coder {
    PSVirtualHeadingPayload *p = objc_getAssociatedObject(self, &kPSCLHeadingPayloadKey);
    if (p != nil) {
        [coder encodeDouble:p.magneticHeading forKey:@"kCLHeadingCodingKeyMagneticHeading"];
        [coder encodeDouble:p.trueHeading forKey:@"kCLHeadingCodingKeyTrueHeading"];
        [coder encodeDouble:p.headingAccuracy forKey:@"kCLHeadingCodingKeyAccuracy"];
        [coder encodeDouble:p.x forKey:@"kCLHeadingCodingKeyX"];
        [coder encodeDouble:p.y forKey:@"kCLHeadingCodingKeyY"];
        [coder encodeDouble:p.z forKey:@"kCLHeadingCodingKeyZ"];
        if (p.timestamp != nil) {
            [coder encodeObject:p.timestamp forKey:@"kCLHeadingCodingKeyTimestamp"];
        }
        return;
    }
    [self pm_ps_cl_heading_encodeWithCoder:coder];
}

// MARK: - CLMonitor (iOS 17+)

+ (void) pm_ps_cl_monitor_requestWithConfiguration:(id)config completion:(void (^)(id monitor))completion {
    dispatch_queue_t cfgQ = nil;
    void (^cfgHandler)(id, id) = nil;
    NSString *cfgName = nil;
    if (config != nil) {
        SEL nSel = sel_registerName("name");
        if ([config respondsToSelector:nSel]) {
            cfgName = ((NSString *(*)(id, SEL))objc_msgSend)(config, nSel);
        }
        SEL qSel = sel_registerName("queue");
        if ([config respondsToSelector:qSel]) {
            cfgQ = ((dispatch_queue_t (*)(id, SEL))objc_msgSend)(config, qSel);
        }
        SEL hSel = sel_registerName("eventHandler");
        if ([config respondsToSelector:hSel]) {
            typedef void (^pt_cl_mon_handler_t)(id, id);
            cfgHandler = ((pt_cl_mon_handler_t (*)(id, SEL))objc_msgSend)(config, hSel);
        }
    }
    id effectiveConfig = config;
    if (cfgName.length > 0 && cfgHandler != nil) {
        Class cfgCls = [config class];
        SEL facSel = sel_registerName("configurationWithName:queue:eventHandler:");
        if (cfgCls != Nil && [cfgCls respondsToSelector:facSel]) {
            void (^origCopy)(id, id) = [cfgHandler copy];
            void (^guardHandler)(id, id) = ^(id monitor, id event) {
                if (ps_get_virtual_location_config().enabled) {
                    return;
                }
                origCopy(monitor, event);
            };
            id rebuilt = ((id (*)(Class, SEL, NSString *, dispatch_queue_t, id))objc_msgSend)(
                cfgCls, facSel, cfgName, cfgQ, [guardHandler copy]);
            if (rebuilt != nil) {
                effectiveConfig = rebuilt;
            }
        }
    }
    void (^wrappedCompletion)(id) = completion ? [^(id monitor) {
        if (monitor != nil && (cfgHandler != nil || cfgQ != nil)) {
            PSVirtualMonitorState *mst = [[PSVirtualMonitorState alloc] init];
            mst->_queue = cfgQ ?: dispatch_get_main_queue();
            mst->_handler = [cfgHandler copy];
            objc_setAssociatedObject(monitor, &kPSCLMonitorStateKey, mst, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        completion(monitor);
    } copy] : nil;
    [self pm_ps_cl_monitor_requestWithConfiguration:effectiveConfig completion:wrappedCompletion];
}

static void ps_cl_monitor_evaluate_condition(id monitor, id condition, NSString *identifier, NSUInteger assumedState) {
    pt_virtual_loc_config_t cfg = ps_get_virtual_location_config();
    if (!cfg.enabled || monitor == nil || identifier == nil) {
        return;
    }
    PSVirtualMonitorState *mst = objc_getAssociatedObject(monitor, &kPSCLMonitorStateKey);
    if (mst == nil) {
        return;
    }
    if (condition != nil) {
        os_unfair_lock_lock(&mst->_lock);
        mst->_conditions[identifier] = @{
            @"condition": condition,
            @"assumedState": @(assumedState)
        };
        os_unfair_lock_unlock(&mst->_lock);
    }
    Class circCls = objc_getClass("CLCircularGeographicCondition");
    if (circCls == Nil || ![condition isKindOfClass:circCls]) {
        return;
    }
    SEL centerSel = sel_registerName("center");
    SEL radiusSel = sel_registerName("radius");
    if (![condition respondsToSelector:centerSel] || ![condition respondsToSelector:radiusSel]) {
        return;
    }
    pt_cl_coord2d_t center = ((pt_cl_coord2d_t (*)(id, SEL))objc_msgSend)(condition, centerSel);
    double radius = ((double (*)(id, SEL))objc_msgSend)(condition, radiusSel);
    pt_virtual_loc_sample_t sample = {0};
    if (!ps_loc_get_or_advance_sample(-1.0, &sample, NULL)) {
        return;
    }
    double dist = ps_cl_distance_meters(sample.latitude, sample.longitude, center.latitude, center.longitude);
    NSUInteger nextState = (dist <= radius) ? 1U : 2U; // 1 = Satisfied, 2 = Unsatisfied
    if (nextState == assumedState) {
        return;
    }
    Class evtCls = objc_getClass("CLMonitoringEvent");
    if (evtCls == Nil) {
        return;
    }
    SEL evtInitSel = sel_registerName("initWithIdentifier:refinement:state:date:diagnostics:");
    if (![evtCls instancesRespondToSelector:evtInitSel]) {
        return;
    }
    typedef id __attribute__((ns_returns_retained)) (*pt_evt_init_fn)(
        id __attribute__((ns_consumed)), SEL, NSString *, id, NSUInteger, NSDate *, NSUInteger);
    id allocEvt = [evtCls alloc];
    id evt = allocEvt ? ((pt_evt_init_fn)objc_msgSend)(allocEvt, evtInitSel, identifier, nil, nextState, [NSDate date], 0U) : nil;
    if (evt == nil) {
        return;
    }
    os_unfair_lock_lock(&mst->_lock);
    dispatch_queue_t q = mst->_queue ?: dispatch_get_main_queue();
    void (^h)(id, id) = mst->_handler;
    os_unfair_lock_unlock(&mst->_lock);
    if (h != nil) {
        __weak id weakMon = monitor;
        dispatch_async(q, ^{
            id strongMon = weakMon;
            if (strongMon != nil) {
                h(strongMon, evt);
            }
        });
    }
}

- (void) pm_ps_cl_monitor_addCondition:(id)condition identifier:(NSString *)identifier {
    [self pm_ps_cl_monitor_addCondition:condition identifier:identifier];
    ps_cl_monitor_evaluate_condition(self, condition, identifier, 0U);
}

- (void) pm_ps_cl_monitor_addCondition:(id)condition identifier:(NSString *)identifier assumedState:(NSUInteger)assumedState {
    [self pm_ps_cl_monitor_addCondition:condition identifier:identifier assumedState:assumedState];
    ps_cl_monitor_evaluate_condition(self, condition, identifier, assumedState);
}

- (void) pm_ps_cl_monitor_removeConditionWithIdentifier:(NSString *)identifier {
    PSVirtualMonitorState *mst = objc_getAssociatedObject(self, &kPSCLMonitorStateKey);
    if (mst != nil && identifier != nil) {
        os_unfair_lock_lock(&mst->_lock);
        [mst->_conditions removeObjectForKey:identifier];
        os_unfair_lock_unlock(&mst->_lock);
    }
    [self pm_ps_cl_monitor_removeConditionWithIdentifier:identifier];
}

- (BOOL) pm_ps_cl_isSimulatedBySoftware {
    pt_virtual_loc_config_t cfg = ps_get_virtual_location_config();
    if (cfg.enabled) {
        return NO;
    }
    return [self pm_ps_cl_isSimulatedBySoftware];
}

// MARK: - MKUserLocation

- (id) pm_ps_mk_userLocation_location {
    pt_virtual_loc_config_t cfg = ps_get_virtual_location_config();
    if (cfg.enabled) {
        id vloc = nil;
        if (ps_loc_get_or_advance_sample(-1.0, NULL, &vloc) && vloc != nil) {
            return vloc;
        }
    }
    return [self pm_ps_mk_userLocation_location];
}

// MARK: - CLLocationUpdater (iOS 17+ CLLocationUpdate)

static void ps_cl_attach_updater_state(id updater,
                                         const char *msgName,
                                         dispatch_queue_t queue,
                                         void (^handler)(id)) {
    if (updater != nil && objc_getAssociatedObject(updater, &kPSCLUpdaterStateKey) == nil) {
        PSVirtualLocationUpdaterState *st = [[PSVirtualLocationUpdaterState alloc] init];
        st->_queue = queue ?: dispatch_get_main_queue();
        st->_origHandler = [handler copy];
        st->_isHistorical = (msgName != NULL && strcasestr(msgName, "Historical") != NULL);
        objc_setAssociatedObject(updater, &kPSCLUpdaterStateKey, st, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

- (id) pm_ps_cl_updater_initWithRegName:(const char *)msgName
                         messagePayload:(id)payload
                        locationManager:(id)mgr
                                  queue:(dispatch_queue_t)queue
                                handler:(void (^)(id update))handler
                      connectionManager:(id)connMgr __attribute__((objc_method_family(init))) {
    PSCLUpdaterWeakBox *box = [[PSCLUpdaterWeakBox alloc] init];
    void (^wrapped)(id) = ps_cl_wrap_updater_handler(box, handler);
    self = [self pm_ps_cl_updater_initWithRegName:msgName
                                   messagePayload:payload
                                  locationManager:mgr
                                            queue:queue
                                          handler:(wrapped ?: handler)
                                connectionManager:connMgr];
    box.updater = self;
    ps_cl_attach_updater_state(self, msgName, queue, handler);
    return self;
}

- (id) pm_ps_cl_updater_initWithRegName:(const char *)msgName
                         messagePayload:(id)payload
                        locationManager:(id)mgr
                                  queue:(dispatch_queue_t)queue
                                handler:(void (^)(id update))handler __attribute__((objc_method_family(init))) {
    PSCLUpdaterWeakBox *box = [[PSCLUpdaterWeakBox alloc] init];
    void (^wrapped)(id) = ps_cl_wrap_updater_handler(box, handler);
    self = [self pm_ps_cl_updater_initWithRegName:msgName
                                   messagePayload:payload
                                  locationManager:mgr
                                            queue:queue
                                          handler:(wrapped ?: handler)];
    box.updater = self;
    ps_cl_attach_updater_state(self, msgName, queue, handler);
    return self;
}

- (void) pm_ps_cl_updater_setHandler:(void (^)(id update))handler {
    PSVirtualLocationUpdaterState *st = objc_getAssociatedObject(self, &kPSCLUpdaterStateKey);
    if (st != nil) {
        void (^newCopy)(id) = [handler copy];
        void (^oldHandler)(id) = nil;
        os_unfair_lock_lock(&st->_lock);
        oldHandler = st->_origHandler;
        st->_origHandler = newCopy;
        os_unfair_lock_unlock(&st->_lock);
        (void)oldHandler;
    }
    PSCLUpdaterWeakBox *box = [[PSCLUpdaterWeakBox alloc] init];
    box.updater = self;
    void (^wrapped)(id) = ps_cl_wrap_updater_handler(box, handler);
    [self pm_ps_cl_updater_setHandler:(wrapped ?: handler)];
}

- (void) pm_ps_cl_updater_resume {
    pt_virtual_loc_config_t cfg = ps_get_virtual_location_config();
    PSVirtualLocationUpdaterState *st = objc_getAssociatedObject(self, &kPSCLUpdaterStateKey);
    if (st != nil) {
        os_unfair_lock_lock(&st->_lock);
        st->_active = YES;
        st->_historicalDelivered = NO;
        st->_realRunning = !cfg.enabled;
        st->_gen++;
        os_unfair_lock_unlock(&st->_lock);
        ps_cl_track_object(&s_cl_active_updaters, self, YES);
    }
    if (cfg.enabled && st != nil) {
        id vloc = nil;
        if (ps_loc_get_or_advance_sample(-1.0, NULL, &vloc) && vloc != nil) {
            ps_cl_deliver_to_updater(self, vloc);
        }
        return;
    }
    [self pm_ps_cl_updater_resume];
}

- (void) pm_ps_cl_updater_pause {
    PSVirtualLocationUpdaterState *st = objc_getAssociatedObject(self, &kPSCLUpdaterStateKey);
    BOOL wasRealRunning = NO;
    if (st != nil) {
        os_unfair_lock_lock(&st->_lock);
        wasRealRunning = st->_realRunning;
        st->_active = NO;
        st->_realRunning = NO;
        st->_gen++;
        os_unfair_lock_unlock(&st->_lock);
        ps_cl_track_object(&s_cl_active_updaters, self, NO);
    }
    if (ps_get_virtual_location_config().enabled && !wasRealRunning) {
        return;
    }
    [self pm_ps_cl_updater_pause];
}

- (void) pm_ps_cl_updater_invalidate {
    PSVirtualLocationUpdaterState *st = objc_getAssociatedObject(self, &kPSCLUpdaterStateKey);
    if (st != nil) {
        void (^oldHandler)(id) = nil;
        os_unfair_lock_lock(&st->_lock);
        oldHandler = st->_origHandler;
        st->_active = NO;
        st->_realRunning = NO;
        st->_origHandler = nil;
        st->_gen++;
        os_unfair_lock_unlock(&st->_lock);
        (void)oldHandler;
        ps_cl_track_object(&s_cl_active_updaters, self, NO);
    }
    [self pm_ps_cl_updater_invalidate];
}

#define PT_CL_SUPPRESS_UPDATER_MSG(METHOD) \
- (void) METHOD:(id)msg { \
    if (ps_get_virtual_location_config().enabled) return; \
    [self METHOD:msg]; \
}

PT_CL_SUPPRESS_UPDATER_MSG(pm_ps_cl_updater_handleMessageLocation)
PT_CL_SUPPRESS_UPDATER_MSG(pm_ps_cl_updater_handleMessageDiagnostics)
PT_CL_SUPPRESS_UPDATER_MSG(pm_ps_cl_updater_handleMessageLocationUnavailable)
PT_CL_SUPPRESS_UPDATER_MSG(pm_ps_cl_updater_handleMessageHistoricalLocations)

// MARK: - CLUpdate

- (id) pm_ps_cl_update_location {
    pt_virtual_loc_config_t cfg = ps_get_virtual_location_config();
    if (cfg.enabled) {
        id orig = [self pm_ps_cl_update_location];
        if (orig != nil && objc_getAssociatedObject(orig, &kPSCLVirtualObjectTagKey) != nil) {
            return orig;
        }
        id overrideLoc = objc_getAssociatedObject(self, &kPSCLUpdateOverrideLocKey);
        if (overrideLoc != nil) {
            return overrideLoc;
        }
        id vloc = nil;
        if (ps_loc_get_or_advance_sample(-1.0, NULL, &vloc) && vloc != nil) {
            return vloc;
        }
        return orig;
    }
    return [self pm_ps_cl_update_location];
}

#define PT_CL_FALSE_WHEN_ENABLED(METHOD) \
- (BOOL) METHOD { \
    if (ps_get_virtual_location_config().enabled) return NO; \
    return [self METHOD]; \
}

PT_CL_FALSE_WHEN_ENABLED(pm_ps_cl_update_authorizationDenied)
PT_CL_FALSE_WHEN_ENABLED(pm_ps_cl_update_authorizationDeniedGlobally)
PT_CL_FALSE_WHEN_ENABLED(pm_ps_cl_update_authorizationRestricted)
PT_CL_FALSE_WHEN_ENABLED(pm_ps_cl_update_insufficientlyInUse)
PT_CL_FALSE_WHEN_ENABLED(pm_ps_cl_update_locationUnavailable)
PT_CL_FALSE_WHEN_ENABLED(pm_ps_cl_update_accuracyLimited)
PT_CL_FALSE_WHEN_ENABLED(pm_ps_cl_update_serviceSessionRequired)
PT_CL_FALSE_WHEN_ENABLED(pm_ps_cl_update_authorizationRequestInProgress)
PT_CL_FALSE_WHEN_ENABLED(pm_ps_cl_update_stationary)
PT_CL_FALSE_WHEN_ENABLED(pm_ps_cl_update_isStationary)
PT_CL_FALSE_WHEN_ENABLED(pm_ps_cl_svc_diag_authorizationDenied)
PT_CL_FALSE_WHEN_ENABLED(pm_ps_cl_svc_diag_authorizationDeniedGlobally)
PT_CL_FALSE_WHEN_ENABLED(pm_ps_cl_svc_diag_authorizationRestricted)
PT_CL_FALSE_WHEN_ENABLED(pm_ps_cl_svc_diag_insufficientlyInUse)
PT_CL_FALSE_WHEN_ENABLED(pm_ps_cl_svc_diag_serviceSessionRequired)
PT_CL_FALSE_WHEN_ENABLED(pm_ps_cl_svc_diag_fullAccuracyDenied)
PT_CL_FALSE_WHEN_ENABLED(pm_ps_cl_svc_diag_alwaysAuthorizationDenied)
PT_CL_FALSE_WHEN_ENABLED(pm_ps_cl_svc_diag_authorizationRequestInProgress)
PT_CL_FALSE_WHEN_ENABLED(pm_ps_cl_bg_diag_authorizationDenied)
PT_CL_FALSE_WHEN_ENABLED(pm_ps_cl_bg_diag_authorizationDeniedGlobally)
PT_CL_FALSE_WHEN_ENABLED(pm_ps_cl_bg_diag_authorizationRestricted)
PT_CL_FALSE_WHEN_ENABLED(pm_ps_cl_bg_diag_insufficientlyInUse)
PT_CL_FALSE_WHEN_ENABLED(pm_ps_cl_bg_diag_serviceSessionRequired)
PT_CL_FALSE_WHEN_ENABLED(pm_ps_cl_bg_diag_authorizationRequestInProgress)

@end

#undef PT_CL_SUPPRESS_UPDATER_MSG
#undef PT_CL_FALSE_WHEN_ENABLED

static _Atomic bool s_cl_mk_hooks_done = false;
static _Atomic bool s_cl_all_hooks_done = false;

__attribute__((visibility("hidden"))) void ps_install_corelocation_hooks_if_loaded(void) {
    if (atomic_load_explicit(&s_cl_all_hooks_done, memory_order_acquire) &&
        atomic_load_explicit(&s_cl_mk_hooks_done, memory_order_acquire)) {
        return;
    }
    if (!atomic_load_explicit(&s_cl_all_hooks_done, memory_order_acquire) &&
        objc_getClass("CLLocationManager") != Nil) {
        static dispatch_once_t clOnce;
        dispatch_once(&clOnce, ^{
            static const ps_swizzle_entry_t kMgrEntries[] = {
                { "init", "pm_ps_cl_mgr_init", NO },
                { "setDelegate:", "pm_ps_cl_setDelegate:", NO },
                { "locationServicesEnabled", "pm_ps_cl_locationServicesEnabled", YES },
                { "headingAvailable", "pm_ps_cl_headingAvailable", YES },
                { "headingAvailable", "pm_ps_cl_headingAvailable_inst", NO },
                { "significantLocationChangeMonitoringAvailable", "pm_ps_cl_significantLocationChangeMonitoringAvailable", YES },
                { "isRangingAvailable", "pm_ps_cl_isRangingAvailable", YES },
                { "isMonitoringAvailableForClass:", "pm_ps_cl_isMonitoringAvailableForClass:", YES },
                { "authorizationStatus", "pm_ps_cl_cls_authorizationStatus", YES },
                { "authorizationStatus", "pm_ps_cl_authorizationStatus", NO },
                { "accuracyAuthorization", "pm_ps_cl_accuracyAuthorization", NO },
                { "location", "pm_ps_cl_location", NO },
                { "requestWhenInUseAuthorization", "pm_ps_cl_requestWhenInUseAuthorization", NO },
                { "requestAlwaysAuthorization", "pm_ps_cl_requestAlwaysAuthorization", NO },
                { "startUpdatingLocation", "pm_ps_cl_startUpdatingLocation", NO },
                { "stopUpdatingLocation", "pm_ps_cl_stopUpdatingLocation", NO },
                { "startMonitoringSignificantLocationChanges", "pm_ps_cl_startMonitoringSignificantLocationChanges", NO },
                { "stopMonitoringSignificantLocationChanges", "pm_ps_cl_stopMonitoringSignificantLocationChanges", NO },
                { "requestLocation", "pm_ps_cl_requestLocation", NO },
                { "startUpdatingHeading", "pm_ps_cl_startUpdatingHeading", NO },
                { "stopUpdatingHeading", "pm_ps_cl_stopUpdatingHeading", NO },
                { "heading", "pm_ps_cl_heading", NO },
                { "dismissHeadingCalibrationDisplay", "pm_ps_cl_dismissHeadingCalibrationDisplay", NO },
            };
            static const ps_swizzle_entry_t kHeadingEntries[] = {
                { "magneticHeading", "pm_ps_cl_heading_magneticHeading", NO },
                { "trueHeading", "pm_ps_cl_heading_trueHeading", NO },
                { "headingAccuracy", "pm_ps_cl_heading_headingAccuracy", NO },
                { "x", "pm_ps_cl_heading_x", NO },
                { "y", "pm_ps_cl_heading_y", NO },
                { "z", "pm_ps_cl_heading_z", NO },
                { "timestamp", "pm_ps_cl_heading_timestamp", NO },
                { "copyWithZone:", "pm_ps_cl_heading_copyWithZone:", NO },
                { "description", "pm_ps_cl_heading_description", NO },
                { "shortDescription", "pm_ps_cl_heading_shortDescription", NO },
                { "encodeWithCoder:", "pm_ps_cl_heading_encodeWithCoder:", NO },
            };
            static const ps_swizzle_entry_t kSrcInfoEntries[] = {
                { "isSimulatedBySoftware", "pm_ps_cl_isSimulatedBySoftware", NO },
            };
            static const ps_swizzle_entry_t kUpdaterEntries[] = {
                { "initWithRegistrationMessageName:messagePayload:locationManager:queue:handler:connectionManager:",
                  "pm_ps_cl_updater_initWithRegName:messagePayload:locationManager:queue:handler:connectionManager:", NO },
                { "initWithRegistrationMessageName:messagePayload:locationManager:queue:handler:",
                  "pm_ps_cl_updater_initWithRegName:messagePayload:locationManager:queue:handler:", NO },
                { "setHandler:", "pm_ps_cl_updater_setHandler:", NO },
                { "resume", "pm_ps_cl_updater_resume", NO },
                { "pause", "pm_ps_cl_updater_pause", NO },
                { "invalidate", "pm_ps_cl_updater_invalidate", NO },
                { "handleMessageLocation:", "pm_ps_cl_updater_handleMessageLocation:", NO },
                { "handleMessageDiagnostics:", "pm_ps_cl_updater_handleMessageDiagnostics:", NO },
                { "handleMessageLocationUnavailable:", "pm_ps_cl_updater_handleMessageLocationUnavailable:", NO },
                { "handleMessageHistoricalLocations:", "pm_ps_cl_updater_handleMessageHistoricalLocations:", NO },
            };
            static const ps_swizzle_entry_t kUpdateEntries[] = {
                { "location", "pm_ps_cl_update_location", NO },
                { "stationary", "pm_ps_cl_update_stationary", NO },
                { "isStationary", "pm_ps_cl_update_isStationary", NO },
                { "authorizationDenied", "pm_ps_cl_update_authorizationDenied", NO },
                { "authorizationDeniedGlobally", "pm_ps_cl_update_authorizationDeniedGlobally", NO },
                { "authorizationRestricted", "pm_ps_cl_update_authorizationRestricted", NO },
                { "insufficientlyInUse", "pm_ps_cl_update_insufficientlyInUse", NO },
                { "locationUnavailable", "pm_ps_cl_update_locationUnavailable", NO },
                { "accuracyLimited", "pm_ps_cl_update_accuracyLimited", NO },
                { "serviceSessionRequired", "pm_ps_cl_update_serviceSessionRequired", NO },
                { "authorizationRequestInProgress", "pm_ps_cl_update_authorizationRequestInProgress", NO },
            };
            static const ps_swizzle_entry_t kSvcDiagEntries[] = {
                { "authorizationDenied", "pm_ps_cl_svc_diag_authorizationDenied", NO },
                { "authorizationDeniedGlobally", "pm_ps_cl_svc_diag_authorizationDeniedGlobally", NO },
                { "authorizationRestricted", "pm_ps_cl_svc_diag_authorizationRestricted", NO },
                { "insufficientlyInUse", "pm_ps_cl_svc_diag_insufficientlyInUse", NO },
                { "serviceSessionRequired", "pm_ps_cl_svc_diag_serviceSessionRequired", NO },
                { "fullAccuracyDenied", "pm_ps_cl_svc_diag_fullAccuracyDenied", NO },
                { "alwaysAuthorizationDenied", "pm_ps_cl_svc_diag_alwaysAuthorizationDenied", NO },
                { "authorizationRequestInProgress", "pm_ps_cl_svc_diag_authorizationRequestInProgress", NO },
            };
            static const ps_swizzle_entry_t kBgDiagEntries[] = {
                { "authorizationDenied", "pm_ps_cl_bg_diag_authorizationDenied", NO },
                { "authorizationDeniedGlobally", "pm_ps_cl_bg_diag_authorizationDeniedGlobally", NO },
                { "authorizationRestricted", "pm_ps_cl_bg_diag_authorizationRestricted", NO },
                { "insufficientlyInUse", "pm_ps_cl_bg_diag_insufficientlyInUse", NO },
                { "serviceSessionRequired", "pm_ps_cl_bg_diag_serviceSessionRequired", NO },
                { "authorizationRequestInProgress", "pm_ps_cl_bg_diag_authorizationRequestInProgress", NO },
            };
            static const ps_swizzle_entry_t kMonitorEntries[] = {
                { "requestMonitorWithConfiguration:completion:", "pm_ps_cl_monitor_requestWithConfiguration:completion:", YES },
                { "addConditionForMonitoring:identifier:", "pm_ps_cl_monitor_addCondition:identifier:", NO },
                { "addConditionForMonitoring:identifier:assumedState:", "pm_ps_cl_monitor_addCondition:identifier:assumedState:", NO },
                { "removeConditionFromMonitoringWithIdentifier:", "pm_ps_cl_monitor_removeConditionWithIdentifier:", NO },
            };
            (void)ps_swizzle_class_entries("CLLocationManager", kMgrEntries, sizeof(kMgrEntries) / sizeof(kMgrEntries[0]));
            (void)ps_swizzle_class_entries("CLHeading", kHeadingEntries, sizeof(kHeadingEntries) / sizeof(kHeadingEntries[0]));
            (void)ps_swizzle_class_entries("CLLocationSourceInformation", kSrcInfoEntries, sizeof(kSrcInfoEntries) / sizeof(kSrcInfoEntries[0]));
            (void)ps_swizzle_class_entries("CLLocationUpdater", kUpdaterEntries, sizeof(kUpdaterEntries) / sizeof(kUpdaterEntries[0]));
            (void)ps_swizzle_class_entries("CLUpdate", kUpdateEntries, sizeof(kUpdateEntries) / sizeof(kUpdateEntries[0]));
            (void)ps_swizzle_class_entries("CLServiceSessionDiagnostic", kSvcDiagEntries, sizeof(kSvcDiagEntries) / sizeof(kSvcDiagEntries[0]));
            (void)ps_swizzle_class_entries("CLBackgroundActivitySessionDiagnostic", kBgDiagEntries, sizeof(kBgDiagEntries) / sizeof(kBgDiagEntries[0]));
            (void)ps_swizzle_class_entries("CLMonitor", kMonitorEntries, sizeof(kMonitorEntries) / sizeof(kMonitorEntries[0]));
            atomic_store_explicit(&s_cl_all_hooks_done, true, memory_order_release);
        });
    }
    if (!atomic_load_explicit(&s_cl_mk_hooks_done, memory_order_acquire) &&
        objc_getClass("MKUserLocation") != Nil) {
        static dispatch_once_t mkOnce;
        dispatch_once(&mkOnce, ^{
            static const ps_swizzle_entry_t kMKEntries[] = {
                { "location", "pm_ps_mk_userLocation_location", NO },
            };
            (void)ps_swizzle_class_entries("MKUserLocation", kMKEntries, sizeof(kMKEntries) / sizeof(kMKEntries[0]));
            atomic_store_explicit(&s_cl_mk_hooks_done, true, memory_order_release);
        });
    }
}
