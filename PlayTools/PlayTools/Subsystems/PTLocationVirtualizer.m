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
static time_t s_loc_last_check = 0;
static time_t s_loc_last_mtime_sec = 0;
static long s_loc_last_mtime_nsec = 0;
static BOOL s_loc_last_exists = NO;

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
    time_t lastCheck = s_loc_last_check;
    os_unfair_lock_unlock(&s_loc_cfg_lock);

    // Reload every second (time_t 1s resolution) so live UI changes apply without relaunch.
    if (cached.generation > 0ULL && now == lastCheck) {
        return cached;
    }

    NSString *plistPath = ps_app_settings_plist_path();
    if (plistPath.length == 0) {
        return cached;
    }

    struct stat st;
    pt_enter_internal_scope();
    BOOL exists = (stat([plistPath fileSystemRepresentation], &st) == 0);
    pt_leave_internal_scope();

    os_unfair_lock_lock(&s_loc_cfg_lock);
    BOOL unchanged = (exists == s_loc_last_exists &&
                      (!exists || (st.st_mtimespec.tv_sec == s_loc_last_mtime_sec &&
                                   st.st_mtimespec.tv_nsec == s_loc_last_mtime_nsec)));
    if (unchanged && s_loc_cfg.generation > 0ULL) {
        s_loc_last_check = now;
        cached = s_loc_cfg;
        os_unfair_lock_unlock(&s_loc_cfg_lock);
        return cached;
    }
    os_unfair_lock_unlock(&s_loc_cfg_lock);

    NSDictionary *dict = nil;
    if (exists) {
        pt_enter_internal_scope();
        dict = [NSDictionary dictionaryWithContentsOfFile:plistPath];
        pt_leave_internal_scope();
    }
    pt_virtual_loc_config_t nextCfg = {0};
    nextCfg.speed = -1.0;
    nextCfg.course = -1.0;
    if ([dict isKindOfClass:[NSDictionary class]]) {
        id enabledVal = dict[@"virtualLocationEnabled"];
        nextCfg.enabled = [enabledVal respondsToSelector:@selector(boolValue)] ? [enabledVal boolValue] : NO;
        id latVal = dict[@"virtualLocationLatitude"];
        nextCfg.latitude = [latVal respondsToSelector:@selector(doubleValue)]
            ? ps_clamp_double([latVal doubleValue], -90.0, 90.0)
            : 37.334606;
        id lonVal = dict[@"virtualLocationLongitude"];
        nextCfg.longitude = [lonVal respondsToSelector:@selector(doubleValue)]
            ? ps_clamp_double([lonVal doubleValue], -180.0, 180.0)
            : -122.009102;
        id altVal = dict[@"virtualLocationAltitude"];
        nextCfg.altitude = [altVal respondsToSelector:@selector(doubleValue)] ? [altVal doubleValue] : 15.0;
        id accVal = dict[@"virtualLocationHorizontalAccuracy"];
        nextCfg.horizontalAccuracy = [accVal respondsToSelector:@selector(doubleValue)]
            ? fmax(1.0, [accVal doubleValue])
            : 6.5;
        id speedVal = dict[@"virtualLocationSpeed"];
        nextCfg.speed = [speedVal respondsToSelector:@selector(doubleValue)] ? [speedVal doubleValue] : -1.0;
        id courseVal = dict[@"virtualLocationCourse"];
        nextCfg.course = [courseVal respondsToSelector:@selector(doubleValue)] ? [courseVal doubleValue] : -1.0;
        id jitterVal = dict[@"virtualLocationJitterMeters"];
        nextCfg.jitterMeters = [jitterVal respondsToSelector:@selector(doubleValue)]
            ? ps_clamp_double([jitterVal doubleValue], 0.0, 50.0)
            : 2.5;
    }

    os_unfair_lock_lock(&s_loc_cfg_lock);
    s_loc_last_exists = exists;
    if (exists) {
        s_loc_last_mtime_sec = st.st_mtimespec.tv_sec;
        s_loc_last_mtime_nsec = st.st_mtimespec.tv_nsec;
    } else {
        s_loc_last_mtime_sec = 0;
        s_loc_last_mtime_nsec = 0;
    }
    s_loc_last_check = now;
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
@interface PSVirtualLocationUpdaterState : NSObject {
@public
    os_unfair_lock _lock;
    dispatch_queue_t _queue;
    void (^_origHandler)(id update);
    BOOL _isHistorical;
    BOOL _active;
    BOOL _realRunning;
    BOOL _historicalDelivered;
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
static NSHashTable *s_cl_active_updaters = nil;
static dispatch_source_t s_cl_timer = nil;
static BOOL s_cl_prev_enabled = NO;
static uint64_t s_cl_prev_gen = 0ULL;

static double ps_cl_manager_desired_accuracy(id manager) {
    if (manager == nil) {
        return -1.0;
    }
    SEL accSel = sel_registerName("desiredAccuracy");
    if ([manager respondsToSelector:accSel]) {
        return ((double (*)(id, SEL))objc_msgSend)(manager, accSel);
    }
    return -1.0;
}

static double ps_cl_manager_distance_filter(id manager) {
    if (manager == nil) {
        return -1.0;
    }
    SEL dfSel = sel_registerName("distanceFilter");
    if ([manager respondsToSelector:dfSel]) {
        return ((double (*)(id, SEL))objc_msgSend)(manager, dfSel);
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
        double distFilter = ps_cl_manager_distance_filter(manager);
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
    BOOL sendHistoricalEnd = NO;
    if (state->_isHistorical) {
        state->_historicalDelivered = YES;
        sendHistoricalEnd = YES;
    }
    os_unfair_lock_unlock(&state->_lock);
    dispatch_async(q, ^{
        handler(upd);
        if (sendHistoricalEnd) {
            handler(nil);
        }
    });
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
                NSArray *updaters = [s_cl_active_updaters allObjects];
                BOOL wasEnabled = s_cl_prev_enabled;
                uint64_t prevGen = s_cl_prev_gen;
                s_cl_prev_enabled = cfg.enabled;
                s_cl_prev_gen = cfg.generation;
                os_unfair_lock_unlock(&s_cl_managers_lock);

                if (managers.count == 0 && updaters.count == 0) {
                    return;
                }
                if (cfg.enabled) {
                    pt_virtual_loc_sample_t sample = {0};
                    id baseLoc = nil;
                    if (!ps_loc_get_or_advance_sample(-1.0, &sample, &baseLoc) || baseLoc == nil) {
                        return;
                    }
                    if (!wasEnabled && updaters.count > 0) {
                        SEL pauseOrigSel = sel_registerName("pm_ps_cl_updater_pause");
                        for (id upd in updaters) {
                            PSVirtualLocationUpdaterState *st = objc_getAssociatedObject(upd, &kPSCLUpdaterStateKey);
                            if (st == nil) {
                                continue;
                            }
                            os_unfair_lock_lock(&st->_lock);
                            BOOL wasReal = st->_realRunning;
                            dispatch_queue_t uq = nil;
                            if (wasReal) {
                                st->_realRunning = NO;
                                uq = st->_queue ?: dispatch_get_main_queue();
                            }
                            os_unfair_lock_unlock(&st->_lock);
                            if (wasReal && [upd respondsToSelector:pauseOrigSel]) {
                                dispatch_async(uq, ^{
                                    ((void (*)(id, SEL))objc_msgSend)(upd, pauseOrigSel);
                                });
                            }
                        }
                    }
                    for (id upd in updaters) {
                        ps_cl_deliver_to_updater(upd, baseLoc);
                    }
                    if (managers.count > 0) {
                        dispatch_async(dispatch_get_main_queue(), ^{
                            SEL stopSel = sel_registerName("pm_ps_cl_stopUpdatingLocation");
                            for (id mgr in managers) {
                                if (!wasEnabled && [mgr respondsToSelector:stopSel]) {
                                    ((void (*)(id, SEL))objc_msgSend)(mgr, stopSel);
                                }
                                double desired = ps_cl_manager_desired_accuracy(mgr);
                                pt_virtual_loc_sample_t mgrSample = sample;
                                id mgrLoc = baseLoc;
                                if (desired >= 100.0) {
                                    (void)ps_loc_get_or_advance_sample(desired, &mgrSample, &mgrLoc);
                                }
                                ps_cl_deliver_location_to_manager(
                                    mgr, mgrLoc, mgrSample.latitude, mgrSample.longitude, mgrSample.anchorGen, YES
                                );
                            }
                        });
                    }
                } else if (wasEnabled || prevGen != cfg.generation) {
                    if (wasEnabled) {
                        if (managers.count > 0) {
                            dispatch_async(dispatch_get_main_queue(), ^{
                                SEL startSel = sel_registerName("pm_ps_cl_startUpdatingLocation");
                                for (id mgr in managers) {
                                    if ([mgr respondsToSelector:startSel]) {
                                        ((void (*)(id, SEL))objc_msgSend)(mgr, startSel);
                                    }
                                }
                            });
                        }
                        if (updaters.count > 0) {
                            SEL resumeOrigSel = sel_registerName("pm_ps_cl_updater_resume");
                            for (id upd in updaters) {
                                PSVirtualLocationUpdaterState *st = objc_getAssociatedObject(upd, &kPSCLUpdaterStateKey);
                                if (st == nil) {
                                    continue;
                                }
                                os_unfair_lock_lock(&st->_lock);
                                BOOL shouldResume = (st->_active && !st->_realRunning);
                                dispatch_queue_t uq = nil;
                                if (shouldResume && [upd respondsToSelector:resumeOrigSel]) {
                                    st->_realRunning = YES;
                                    uq = st->_queue ?: dispatch_get_main_queue();
                                } else {
                                    shouldResume = NO;
                                }
                                os_unfair_lock_unlock(&st->_lock);
                                if (shouldResume) {
                                    dispatch_async(uq, ^{
                                        ((void (*)(id, SEL))objc_msgSend)(upd, resumeOrigSel);
                                    });
                                }
                            }
                        }
                    }
                }
            });
            dispatch_resume(timer);
            s_cl_timer = timer;
        }
    }
    os_unfair_lock_unlock(&s_cl_managers_lock);
}

static void ps_cl_register_updating_manager(id manager) {
    if (manager == nil) {
        return;
    }
    os_unfair_lock_lock(&s_cl_managers_lock);
    if (s_cl_updating_managers == nil) {
        s_cl_updating_managers = [NSHashTable weakObjectsHashTable];
    }
    [s_cl_updating_managers addObject:manager];
    os_unfair_lock_unlock(&s_cl_managers_lock);
    ps_cl_ensure_timer_running();
}

static void ps_cl_unregister_updating_manager(id manager) {
    if (manager == nil) {
        return;
    }
    os_unfair_lock_lock(&s_cl_managers_lock);
    [s_cl_updating_managers removeObject:manager];
    os_unfair_lock_unlock(&s_cl_managers_lock);
}

static void ps_cl_register_updater(id updater) {
    if (updater == nil) {
        return;
    }
    os_unfair_lock_lock(&s_cl_managers_lock);
    if (s_cl_active_updaters == nil) {
        s_cl_active_updaters = [NSHashTable weakObjectsHashTable];
    }
    [s_cl_active_updaters addObject:updater];
    os_unfair_lock_unlock(&s_cl_managers_lock);
    ps_cl_ensure_timer_running();
}

static void ps_cl_unregister_updater(id updater) {
    if (updater == nil) {
        return;
    }
    os_unfair_lock_lock(&s_cl_managers_lock);
    [s_cl_active_updaters removeObject:updater];
    os_unfair_lock_unlock(&s_cl_managers_lock);
}

static void ps_cl_notify_authorization(id manager) {
    if (manager == nil) {
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        SEL delSel = sel_registerName("delegate");
        if (![manager respondsToSelector:delSel]) {
            return;
        }
        id delegate = ((id (*)(id, SEL))objc_msgSend)(manager, delSel);
        if (delegate == nil) {
            return;
        }
        SEL modernSel = sel_registerName("locationManagerDidChangeAuthorization:");
        SEL legacySel = sel_registerName("locationManager:didChangeAuthorizationStatus:");
        if ([delegate respondsToSelector:modernSel]) {
            ((void (*)(id, SEL, id))objc_msgSend)(delegate, modernSel, manager);
        } else if ([delegate respondsToSelector:legacySel]) {
            ((void (*)(id, SEL, id, int))objc_msgSend)(delegate, legacySel, manager, 4);
        }
    });
}

static void (^ps_cl_wrap_updater_handler(id updater, void (^origHandler)(id)))(id) {
    if (origHandler == nil) {
        return nil;
    }
    __weak id weakUpdater = updater;
    void (^origCopy)(id) = [origHandler copy];
    return [^(id update) {
        pt_virtual_loc_config_t cfg = ps_get_virtual_location_config();
        if (cfg.enabled) {
            id loc = nil;
            pt_virtual_loc_sample_t sample = {0};
            if (ps_loc_get_or_advance_sample(-1.0, &sample, &loc) && loc != nil) {
                id strongUpdater = weakUpdater;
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
- (id) pm_ps_cl_loc_initWithCoder:(NSCoder *)coder __attribute__((objc_method_family(init)));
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

+ (BOOL) pm_ps_cl_locationServicesEnabled {
    pt_virtual_loc_config_t cfg = ps_get_virtual_location_config();
    if (cfg.enabled) {
        return YES;
    }
    return [self pm_ps_cl_locationServicesEnabled];
}

+ (int) pm_ps_cl_cls_authorizationStatus {
    int orig = [self pm_ps_cl_cls_authorizationStatus];
    pt_virtual_loc_config_t cfg = ps_get_virtual_location_config();
    if (cfg.enabled && orig != 3) {
        return 4;
    }
    return orig;
}

- (int) pm_ps_cl_authorizationStatus {
    int orig = [self pm_ps_cl_authorizationStatus];
    pt_virtual_loc_config_t cfg = ps_get_virtual_location_config();
    if (cfg.enabled && orig != 3) {
        return 4;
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
    double desired = ps_cl_manager_desired_accuracy(self);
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
        ps_cl_notify_authorization(self);
        return;
    }
    [self pm_ps_cl_requestAlwaysAuthorization];
}

- (void) pm_ps_cl_startUpdatingLocation {
    ps_cl_register_updating_manager(self);
    double desired = ps_cl_manager_desired_accuracy(self);
    pt_virtual_loc_sample_t sample = {0};
    id vloc = nil;
    if (ps_loc_get_or_advance_sample(desired, &sample, &vloc) && vloc != nil) {
        dispatch_async(dispatch_get_main_queue(), ^{
            ps_cl_deliver_location_to_manager(self, vloc, sample.latitude, sample.longitude, sample.anchorGen, NO);
        });
        return;
    }
    [self pm_ps_cl_startUpdatingLocation];
}

- (void) pm_ps_cl_stopUpdatingLocation {
    ps_cl_unregister_updating_manager(self);
    [self pm_ps_cl_stopUpdatingLocation];
}

- (void) pm_ps_cl_startMonitoringSignificantLocationChanges {
    ps_cl_register_updating_manager(self);
    double desired = ps_cl_manager_desired_accuracy(self);
    pt_virtual_loc_sample_t sample = {0};
    id vloc = nil;
    if (ps_loc_get_or_advance_sample(desired, &sample, &vloc) && vloc != nil) {
        dispatch_async(dispatch_get_main_queue(), ^{
            ps_cl_deliver_location_to_manager(self, vloc, sample.latitude, sample.longitude, sample.anchorGen, NO);
        });
        return;
    }
    [self pm_ps_cl_startMonitoringSignificantLocationChanges];
}

- (void) pm_ps_cl_stopMonitoringSignificantLocationChanges {
    ps_cl_unregister_updating_manager(self);
    [self pm_ps_cl_stopMonitoringSignificantLocationChanges];
}

- (void) pm_ps_cl_requestLocation {
    double desired = ps_cl_manager_desired_accuracy(self);
    pt_virtual_loc_sample_t sample = {0};
    id vloc = nil;
    if (ps_loc_get_or_advance_sample(desired, &sample, &vloc) && vloc != nil) {
        dispatch_async(dispatch_get_main_queue(), ^{
            ps_cl_deliver_location_to_manager(self, vloc, sample.latitude, sample.longitude, sample.anchorGen, NO);
        });
        return;
    }
    [self pm_ps_cl_requestLocation];
}

- (BOOL) pm_ps_cl_isSimulatedBySoftware {
    pt_virtual_loc_config_t cfg = ps_get_virtual_location_config();
    if (cfg.enabled) {
        return NO;
    }
    return [self pm_ps_cl_isSimulatedBySoftware];
}

// MARK: - CLLocation XPC Backstop & MKUserLocation

- (id) pm_ps_cl_loc_initWithCoder:(NSCoder *)coder __attribute__((objc_method_family(init))) {
    self = [self pm_ps_cl_loc_initWithCoder:coder];
    if (self != nil && coder != nil) {
        pt_virtual_loc_config_t cfg = ps_get_virtual_location_config();
        if (cfg.enabled) {
            Class xpcCoderCls = objc_getClass("NSXPCCoder");
            if (xpcCoderCls != Nil && [coder isKindOfClass:xpcCoderCls]) {
                id vloc = nil;
                if (ps_loc_get_or_advance_sample(-1.0, NULL, &vloc) && vloc != nil) {
                    self = vloc;
                }
            }
        }
    }
    return self;
}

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

- (id) pm_ps_cl_updater_initWithRegName:(const char *)msgName
                         messagePayload:(id)payload
                        locationManager:(id)mgr
                                  queue:(dispatch_queue_t)queue
                                handler:(void (^)(id update))handler
                      connectionManager:(id)connMgr __attribute__((objc_method_family(init))) {
    BOOL isHist = (msgName != NULL && strcasestr(msgName, "Historical") != NULL);
    void (^wrapped)(id) = ps_cl_wrap_updater_handler(self, handler);
    self = [self pm_ps_cl_updater_initWithRegName:msgName
                                   messagePayload:payload
                                  locationManager:mgr
                                            queue:queue
                                          handler:(wrapped ?: handler)
                                connectionManager:connMgr];
    if (self != nil && objc_getAssociatedObject(self, &kPSCLUpdaterStateKey) == nil) {
        PSVirtualLocationUpdaterState *st = [[PSVirtualLocationUpdaterState alloc] init];
        st->_queue = queue ?: dispatch_get_main_queue();
        st->_origHandler = [handler copy];
        st->_isHistorical = isHist;
        objc_setAssociatedObject(self, &kPSCLUpdaterStateKey, st, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return self;
}

- (id) pm_ps_cl_updater_initWithRegName:(const char *)msgName
                         messagePayload:(id)payload
                        locationManager:(id)mgr
                                  queue:(dispatch_queue_t)queue
                                handler:(void (^)(id update))handler __attribute__((objc_method_family(init))) {
    BOOL isHist = (msgName != NULL && strcasestr(msgName, "Historical") != NULL);
    void (^wrapped)(id) = ps_cl_wrap_updater_handler(self, handler);
    self = [self pm_ps_cl_updater_initWithRegName:msgName
                                   messagePayload:payload
                                  locationManager:mgr
                                            queue:queue
                                          handler:(wrapped ?: handler)];
    if (self != nil && objc_getAssociatedObject(self, &kPSCLUpdaterStateKey) == nil) {
        PSVirtualLocationUpdaterState *st = [[PSVirtualLocationUpdaterState alloc] init];
        st->_queue = queue ?: dispatch_get_main_queue();
        st->_origHandler = [handler copy];
        st->_isHistorical = isHist;
        objc_setAssociatedObject(self, &kPSCLUpdaterStateKey, st, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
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
    void (^wrapped)(id) = ps_cl_wrap_updater_handler(self, handler);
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
        os_unfair_lock_unlock(&st->_lock);
        ps_cl_register_updater(self);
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
        os_unfair_lock_unlock(&st->_lock);
        ps_cl_unregister_updater(self);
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
        os_unfair_lock_unlock(&st->_lock);
        (void)oldHandler;
        ps_cl_unregister_updater(self);
    }
    [self pm_ps_cl_updater_invalidate];
}

- (void) pm_ps_cl_updater_handleMessageLocation:(id)msg {
    if (ps_get_virtual_location_config().enabled) {
        return;
    }
    [self pm_ps_cl_updater_handleMessageLocation:msg];
}

- (void) pm_ps_cl_updater_handleMessageDiagnostics:(id)msg {
    if (ps_get_virtual_location_config().enabled) {
        return;
    }
    [self pm_ps_cl_updater_handleMessageDiagnostics:msg];
}

- (void) pm_ps_cl_updater_handleMessageLocationUnavailable:(id)msg {
    if (ps_get_virtual_location_config().enabled) {
        return;
    }
    [self pm_ps_cl_updater_handleMessageLocationUnavailable:msg];
}

- (void) pm_ps_cl_updater_handleMessageHistoricalLocations:(id)msg {
    if (ps_get_virtual_location_config().enabled) {
        return;
    }
    [self pm_ps_cl_updater_handleMessageHistoricalLocations:msg];
}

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

- (BOOL) pm_ps_cl_update_authorizationDenied {
    if (ps_get_virtual_location_config().enabled) return NO;
    return [self pm_ps_cl_update_authorizationDenied];
}

- (BOOL) pm_ps_cl_update_authorizationDeniedGlobally {
    if (ps_get_virtual_location_config().enabled) return NO;
    return [self pm_ps_cl_update_authorizationDeniedGlobally];
}

- (BOOL) pm_ps_cl_update_authorizationRestricted {
    if (ps_get_virtual_location_config().enabled) return NO;
    return [self pm_ps_cl_update_authorizationRestricted];
}

- (BOOL) pm_ps_cl_update_insufficientlyInUse {
    if (ps_get_virtual_location_config().enabled) return NO;
    return [self pm_ps_cl_update_insufficientlyInUse];
}

- (BOOL) pm_ps_cl_update_locationUnavailable {
    if (ps_get_virtual_location_config().enabled) return NO;
    return [self pm_ps_cl_update_locationUnavailable];
}

- (BOOL) pm_ps_cl_update_accuracyLimited {
    if (ps_get_virtual_location_config().enabled) return NO;
    return [self pm_ps_cl_update_accuracyLimited];
}

- (BOOL) pm_ps_cl_update_serviceSessionRequired {
    if (ps_get_virtual_location_config().enabled) return NO;
    return [self pm_ps_cl_update_serviceSessionRequired];
}

- (BOOL) pm_ps_cl_update_authorizationRequestInProgress {
    if (ps_get_virtual_location_config().enabled) return NO;
    return [self pm_ps_cl_update_authorizationRequestInProgress];
}

@end

static os_unfair_lock s_cl_hooks_lock = OS_UNFAIR_LOCK_INIT;
static BOOL s_cl_mgr_hooks_done = NO;
static BOOL s_cl_srcinfo_hooks_done = NO;
static BOOL s_cl_loc_coder_hooks_done = NO;
static BOOL s_cl_updater_hooks_done = NO;
static BOOL s_cl_update_hooks_done = NO;
static BOOL s_cl_mk_hooks_done = NO;
static _Atomic bool s_cl_all_hooks_done = false;

__attribute__((visibility("hidden"))) void ps_install_corelocation_hooks_if_loaded(void) {
    if (atomic_load_explicit(&s_cl_all_hooks_done, memory_order_acquire) && s_cl_mk_hooks_done) {
        return;
    }
    os_unfair_lock_lock(&s_cl_hooks_lock);
    if (!s_cl_mgr_hooks_done) {
        Class clMgr = objc_getClass("CLLocationManager");
        if (clMgr != Nil) {
            SEL locSvcSel = sel_registerName("locationServicesEnabled");
            if (class_getClassMethod(clMgr, locSvcSel) != NULL) {
                ps_swizzle_class_method(clMgr, locSvcSel, @selector(pm_ps_cl_locationServicesEnabled));
            }
            SEL clsAuthSel = sel_registerName("authorizationStatus");
            if (class_getClassMethod(clMgr, clsAuthSel) != NULL) {
                ps_swizzle_class_method(clMgr, clsAuthSel, @selector(pm_ps_cl_cls_authorizationStatus));
            }
            SEL mgrSwizzles[][2] = {
                { sel_registerName("authorizationStatus"), @selector(pm_ps_cl_authorizationStatus) },
                { sel_registerName("accuracyAuthorization"), @selector(pm_ps_cl_accuracyAuthorization) },
                { sel_registerName("location"), @selector(pm_ps_cl_location) },
                { sel_registerName("requestWhenInUseAuthorization"), @selector(pm_ps_cl_requestWhenInUseAuthorization) },
                { sel_registerName("requestAlwaysAuthorization"), @selector(pm_ps_cl_requestAlwaysAuthorization) },
                { sel_registerName("startUpdatingLocation"), @selector(pm_ps_cl_startUpdatingLocation) },
                { sel_registerName("stopUpdatingLocation"), @selector(pm_ps_cl_stopUpdatingLocation) },
                { sel_registerName("startMonitoringSignificantLocationChanges"),
                  @selector(pm_ps_cl_startMonitoringSignificantLocationChanges) },
                { sel_registerName("stopMonitoringSignificantLocationChanges"),
                  @selector(pm_ps_cl_stopMonitoringSignificantLocationChanges) },
                { sel_registerName("requestLocation"), @selector(pm_ps_cl_requestLocation) }
            };
            for (size_t i = 0; i < sizeof(mgrSwizzles) / sizeof(mgrSwizzles[0]); i++) {
                if (class_getInstanceMethod(clMgr, mgrSwizzles[i][0]) != NULL) {
                    ps_swizzle_instance_method(clMgr, mgrSwizzles[i][0], mgrSwizzles[i][1]);
                }
            }
            s_cl_mgr_hooks_done = YES;
        }
    }
    if (!s_cl_srcinfo_hooks_done) {
        Class srcInfoCls = objc_getClass("CLLocationSourceInformation");
        if (srcInfoCls != Nil) {
            SEL simSel = sel_registerName("isSimulatedBySoftware");
            if (class_getInstanceMethod(srcInfoCls, simSel) != NULL) {
                ps_swizzle_instance_method(srcInfoCls, simSel, @selector(pm_ps_cl_isSimulatedBySoftware));
            }
            s_cl_srcinfo_hooks_done = YES;
        }
    }
    if (!s_cl_loc_coder_hooks_done) {
        Class locCls = objc_getClass("CLLocation");
        if (locCls != Nil) {
            SEL initCoderSel = sel_registerName("initWithCoder:");
            if (class_getInstanceMethod(locCls, initCoderSel) != NULL) {
                ps_swizzle_instance_method(locCls, initCoderSel, @selector(pm_ps_cl_loc_initWithCoder:));
            }
            s_cl_loc_coder_hooks_done = YES;
        }
    }
    if (!s_cl_updater_hooks_done) {
        Class updaterCls = objc_getClass("CLLocationUpdater");
        if (updaterCls != Nil) {
            SEL updSwizzles[][2] = {
                { sel_registerName("initWithRegistrationMessageName:messagePayload:locationManager:queue:handler:connectionManager:"),
                  @selector(pm_ps_cl_updater_initWithRegName:messagePayload:locationManager:queue:handler:connectionManager:) },
                { sel_registerName("initWithRegistrationMessageName:messagePayload:locationManager:queue:handler:"),
                  @selector(pm_ps_cl_updater_initWithRegName:messagePayload:locationManager:queue:handler:) },
                { sel_registerName("setHandler:"), @selector(pm_ps_cl_updater_setHandler:) },
                { sel_registerName("resume"), @selector(pm_ps_cl_updater_resume) },
                { sel_registerName("pause"), @selector(pm_ps_cl_updater_pause) },
                { sel_registerName("invalidate"), @selector(pm_ps_cl_updater_invalidate) },
                { sel_registerName("handleMessageLocation:"), @selector(pm_ps_cl_updater_handleMessageLocation:) },
                { sel_registerName("handleMessageDiagnostics:"), @selector(pm_ps_cl_updater_handleMessageDiagnostics:) },
                { sel_registerName("handleMessageLocationUnavailable:"),
                  @selector(pm_ps_cl_updater_handleMessageLocationUnavailable:) },
                { sel_registerName("handleMessageHistoricalLocations:"),
                  @selector(pm_ps_cl_updater_handleMessageHistoricalLocations:) }
            };
            for (size_t i = 0; i < sizeof(updSwizzles) / sizeof(updSwizzles[0]); i++) {
                if (class_getInstanceMethod(updaterCls, updSwizzles[i][0]) != NULL) {
                    ps_swizzle_instance_method(updaterCls, updSwizzles[i][0], updSwizzles[i][1]);
                }
            }
            s_cl_updater_hooks_done = YES;
        }
    }
    if (!s_cl_update_hooks_done) {
        Class updCls = objc_getClass("CLUpdate");
        if (updCls != Nil) {
            SEL clUpdateSwizzles[][2] = {
                { sel_registerName("location"), @selector(pm_ps_cl_update_location) },
                { sel_registerName("authorizationDenied"), @selector(pm_ps_cl_update_authorizationDenied) },
                { sel_registerName("authorizationDeniedGlobally"), @selector(pm_ps_cl_update_authorizationDeniedGlobally) },
                { sel_registerName("authorizationRestricted"), @selector(pm_ps_cl_update_authorizationRestricted) },
                { sel_registerName("insufficientlyInUse"), @selector(pm_ps_cl_update_insufficientlyInUse) },
                { sel_registerName("locationUnavailable"), @selector(pm_ps_cl_update_locationUnavailable) },
                { sel_registerName("accuracyLimited"), @selector(pm_ps_cl_update_accuracyLimited) },
                { sel_registerName("serviceSessionRequired"), @selector(pm_ps_cl_update_serviceSessionRequired) },
                { sel_registerName("authorizationRequestInProgress"),
                  @selector(pm_ps_cl_update_authorizationRequestInProgress) }
            };
            for (size_t i = 0; i < sizeof(clUpdateSwizzles) / sizeof(clUpdateSwizzles[0]); i++) {
                if (class_getInstanceMethod(updCls, clUpdateSwizzles[i][0]) != NULL) {
                    ps_swizzle_instance_method(updCls, clUpdateSwizzles[i][0], clUpdateSwizzles[i][1]);
                }
            }
            s_cl_update_hooks_done = YES;
        }
    }
    if (!s_cl_mk_hooks_done) {
        Class mkUserLocCls = objc_getClass("MKUserLocation");
        if (mkUserLocCls != Nil) {
            SEL mkLocSel = sel_registerName("location");
            if (class_getInstanceMethod(mkUserLocCls, mkLocSel) != NULL) {
                ps_swizzle_instance_method(mkUserLocCls, mkLocSel, @selector(pm_ps_mk_userLocation_location));
            }
            s_cl_mk_hooks_done = YES;
        }
    }
    BOOL coreDone = (s_cl_mgr_hooks_done &&
                     s_cl_srcinfo_hooks_done &&
                     s_cl_loc_coder_hooks_done &&
                     s_cl_updater_hooks_done &&
                     s_cl_update_hooks_done);
    os_unfair_lock_unlock(&s_cl_hooks_lock);
    if (coreDone) {
        atomic_store_explicit(&s_cl_all_hooks_done, true, memory_order_release);
    }
}
