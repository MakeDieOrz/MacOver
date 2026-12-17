//
//  PTCoreMotionVirtualizer.m
//  PlayTools
//
//  CoreMotion sensor virtualization & sample payload spoofing.
//

#import "PSInternal.h"
#import <CoreMotion/CoreMotion.h>
#include <math.h>

typedef NS_ENUM(NSUInteger, ps_cm_channel_t) {
    PS_CM_CH_ACCEL = 0,
    PS_CM_CH_GYRO = 1,
    PS_CM_CH_MAG = 2,
    PS_CM_CH_DM = 3,
    PS_CM_CH_COUNT = 4
};

__attribute__((visibility("hidden")))
@interface PSVirtualMotionChannel : NSObject {
@public
    BOOL _active;
    uint64_t _gen;
    double _lastMonoSec;
    id _lastSample;
    dispatch_source_t _timer;
}
- (void)cancelTimer;
- (void)stopAndReset;
@end

@implementation PSVirtualMotionChannel
- (void)cancelTimer {
    if (_timer != nil) {
        dispatch_source_cancel(_timer);
        _timer = nil;
    }
}
- (void)stopAndReset {
    _active = NO;
    _gen++;
    _lastMonoSec = 0.0;
    _lastSample = nil;
    [self cancelTimer];
}
- (void)dealloc {
    [self cancelTimer];
}
@end

__attribute__((visibility("hidden")))
@interface PSVirtualMotionState : NSObject
@property (nonatomic, strong) NSArray<PSVirtualMotionChannel *> *channels;
@property (nonatomic, assign) BOOL hasExplicitMagUpdateInterval;
@property (nonatomic, assign) NSTimeInterval explicitMagUpdateInterval;
@property (nonatomic, assign) CMAttitudeReferenceFrame dmReferenceFrame;
@property (nonatomic, assign) CMQuaternion simQuat;
@property (nonatomic, assign) BOOL hasSimQuat;
@property (nonatomic, assign) double simLastTs;
@property (nonatomic, assign) uint64_t rngState;
@property (nonatomic, assign) CMRotationRate simOmega;
@property (nonatomic, assign) CMAcceleration simUserAccel;
- (PSVirtualMotionChannel *)channel:(ps_cm_channel_t)ch;
@end

@implementation PSVirtualMotionState
- (instancetype)init {
    self = [super init];
    if (self != nil) {
        uint64_t seed = 0;
        arc4random_buf(&seed, sizeof(seed));
        _rngState = (seed != 0) ? seed : 0xA0761D6478BD642FULL;
        _channels = @[
            [[PSVirtualMotionChannel alloc] init],
            [[PSVirtualMotionChannel alloc] init],
            [[PSVirtualMotionChannel alloc] init],
            [[PSVirtualMotionChannel alloc] init],
        ];
    }
    return self;
}
- (PSVirtualMotionChannel *)channel:(ps_cm_channel_t)ch {
    return (ch < PS_CM_CH_COUNT) ? _channels[ch] : _channels[0];
}
@end

__attribute__((visibility("hidden")))
@interface PSVirtualAltimeterState : NSObject
@property (nonatomic, assign) BOOL active;
@property (nonatomic, assign) BOOL emittedFirstSample;
@property (nonatomic, assign) uint64_t generation;
@property (nonatomic, strong) dispatch_source_t timer;
@end

@implementation PSVirtualAltimeterState
- (void)dealloc {
    if (_timer) { dispatch_source_cancel(_timer); _timer = nil; }
}
@end

__attribute__((visibility("hidden")))
@interface PSVirtualPedometerState : NSObject
@property (nonatomic, assign) BOOL active;
@property (nonatomic, assign) uint64_t generation;
@property (nonatomic, strong) NSDate *startDate;
@property (nonatomic, strong) dispatch_source_t timer;
@end

@implementation PSVirtualPedometerState
- (void)dealloc {
    if (_timer) { dispatch_source_cancel(_timer); _timer = nil; }
}
@end

static const char kPSMotionStateAssocKey = 0;
static const char kPSAltimeterStateAssocKey = 0;
static const char kPSPedometerStateAssocKey = 0;
static const char kPSMotionSamplePayloadKey = 0;
static const char kPSMotionSampleRefFrameKey = 0;
static const char kPSAttitudePayloadKey = 0;
static const char kPSRealAlignedTimestampKey = 0;
static const char kPSRealAlignedContinuousTimestampKey = 0;
static const char kPSRealDMMagneticFieldKey = 0;
static const char kPSPedometerPayloadKey = 0;
static _Atomic uint64_t s_ps_motion_tick = 1ULL;

static os_unfair_lock s_ps_cm_clock_lock = OS_UNFAIR_LOCK_INIT;
static BOOL s_ps_cm_has_real_ts_offset = NO;
static double s_ps_cm_real_ts_offset = 0.0;
static BOOL s_ps_cm_has_real_cont_ts_offset = NO;
static double s_ps_cm_real_cont_ts_offset = 0.0;
static double s_ps_cm_last_virtual_ts = 0.0;

typedef enum {
    PT_CM_SLOT_TIMESTAMP = 0,
    PT_CM_SLOT_CONT_TS,
    PT_CM_SLOT_COPY,
    PT_CM_SLOT_ENCODE,
    PT_CM_SLOT_DESC,
    PT_CM_SLOT_ISEQUAL,
    PT_CM_SLOT_ACCEL,
    PT_CM_SLOT_ROT,
    PT_CM_SLOT_MAG,
    PT_CM_SLOT_ATT_ROLL,
    PT_CM_SLOT_ATT_PITCH,
    PT_CM_SLOT_ATT_YAW,
    PT_CM_SLOT_ATT_QUAT,
    PT_CM_SLOT_ATT_MAT,
    PT_CM_SLOT_ATT_MUL,
    PT_CM_SLOT_DM_ATTITUDE,
    PT_CM_SLOT_DM_GRAVITY,
    PT_CM_SLOT_DM_USER_ACCEL,
    PT_CM_SLOT_DM_MAG,
    PT_CM_SLOT_DM_HEADING,
    PT_CM_SLOT_DM_HEADING_ACC,
    PT_CM_SLOT_DM_SENSOR_LOC,
    PT_CM_SLOT_DM_IS_INIT,
    PT_CM_SLOT_ALT_REL,
    PT_CM_SLOT_ALT_PRESS,
    PT_CM_SLOT_PED_START_DATE,
    PT_CM_SLOT_PED_END_DATE,
    PT_CM_SLOT_PED_STEPS,
    PT_CM_SLOT_PED_DIST,
    PT_CM_SLOT_PED_FLOORS_ASC,
    PT_CM_SLOT_PED_FLOORS_DESC,
    PT_CM_SLOT_PED_CUR_PACE,
    PT_CM_SLOT_PED_CUR_CADENCE,
    PT_CM_SLOT_PED_AVG_PACE,
    PT_CM_IMP_SLOT_COUNT
} pt_cm_imp_slot_t;

static os_unfair_lock s_cm_swizzle_lock = OS_UNFAIR_LOCK_INIT;
static CFMutableDictionaryRef s_cm_orig_imps[PT_CM_IMP_SLOT_COUNT] = { NULL };

__attribute__((visibility("hidden")))
@interface PSVirtualAttitudePayload : NSObject {
@public
    os_unfair_lock _lock;
    double _roll;
    double _pitch;
    double _yaw;
    CMQuaternion _quaternion;
    CMRotationMatrix _rotationMatrix;
}
@end

@implementation PSVirtualAttitudePayload
- (instancetype)init {
    self = [super init];
    if (self != nil) {
        _lock = OS_UNFAIR_LOCK_INIT;
    }
    return self;
}
@end

__attribute__((visibility("hidden")))
@interface PSVirtualMotionSamplePayload : NSObject {
@public
    os_unfair_lock _lock;
    BOOL _hasTimestamp;
    NSTimeInterval _timestamp;
    CMAcceleration _acceleration;
    CMRotationRate _rotationRate;
    CMMagneticField _magneticField;
    CMAcceleration _gravity;
    CMAcceleration _userAcceleration;
    CMCalibratedMagneticField _calibratedMagneticField;
    double _heading;
    double _headingAccuracy;
    CMAttitude *_attitude;
    NSNumber *_relativeAltitude;
    NSNumber *_pressure;
}
@end

@implementation PSVirtualMotionSamplePayload
- (instancetype)init {
    self = [super init];
    if (self != nil) {
        _lock = OS_UNFAIR_LOCK_INIT;
        _heading = -1.0;
        _headingAccuracy = -1.0;
    }
    return self;
}
@end

__attribute__((visibility("hidden")))
@interface PSVirtualPedometerPayload : NSObject {
@public
    NSDate *_startDate;
    NSDate *_endDate;
    NSNumber *_numberOfSteps;
    NSNumber *_distance;
    NSNumber *_floorsAscended;
    NSNumber *_floorsDescended;
    NSNumber *_currentPace;
    NSNumber *_currentCadence;
    NSNumber *_averageActivePace;
}
@end

@implementation PSVirtualPedometerPayload
@end

static id ps_cm_assoc_state(id obj, const void *key, Class stateCls, BOOL createIfMissing) {
    if (obj == nil) {
        return nil;
    }
    @synchronized (obj) {
        id st = objc_getAssociatedObject(obj, key);
        if (st == nil && createIfMissing) {
            st = [[stateCls alloc] init];
            objc_setAssociatedObject(obj, key, st, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        return st;
    }
}

static inline PSVirtualPedometerState *ps_pedometer_state(id ped, BOOL createIfMissing) {
    return ps_cm_assoc_state(ped, &kPSPedometerStateAssocKey, [PSVirtualPedometerState class], createIfMissing);
}

static PSVirtualPedometerPayload *ps_pedometer_payload(id data) {
    return (data != nil) ? objc_getAssociatedObject(data, &kPSPedometerPayloadKey) : nil;
}

static BOOL ps_cm_ref_frame_has_north(CMAttitudeReferenceFrame frame) {
    return (frame & (CMAttitudeReferenceFrameXMagneticNorthZVertical |
                     CMAttitudeReferenceFrameXTrueNorthZVertical)) != 0;
}

static BOOL ps_cm_ref_frame_has_calibrated_mag(CMAttitudeReferenceFrame frame) {
    return (frame & (CMAttitudeReferenceFrameXArbitraryCorrectedZVertical |
                     CMAttitudeReferenceFrameXMagneticNorthZVertical |
                     CMAttitudeReferenceFrameXTrueNorthZVertical)) != 0;
}

static inline PSVirtualMotionState *ps_motion_state(id mgr, BOOL createIfMissing) {
    return ps_cm_assoc_state(mgr, &kPSMotionStateAssocKey, [PSVirtualMotionState class], createIfMissing);
}

static inline PSVirtualAltimeterState *ps_altimeter_state(id alt, BOOL createIfMissing) {
    return ps_cm_assoc_state(alt, &kPSAltimeterStateAssocKey, [PSVirtualAltimeterState class], createIfMissing);
}

typedef struct {
    CMQuaternion baseQuat;
    CMMagneticField worldMag;
    double baseHeadingDeg;
    double baseHeadingAccuracy;
    double basePressureKPa;
} PSCMLaunchBaseline;

static inline uint64_t ps_cm_splitmix64(uint64_t *state) {
    uint64_t z = (*state += 0x9E3779B97F4A7C15ULL);
    z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ULL;
    z = (z ^ (z >> 27)) * 0x94D049BB133111EBULL;
    return z ^ (z >> 31);
}

static inline double ps_cm_rng_uniform01(uint64_t *state) {
    uint64_t r = ps_cm_splitmix64(state) >> 11;
    return ((double)r + 0.5) * (1.0 / 9007199254740992.0);
}

static inline double ps_cm_rng_gaussian(uint64_t *state, double sigma) {
    double u1 = ps_cm_rng_uniform01(state);
    double u2 = ps_cm_rng_uniform01(state);
    if (u1 < 1e-12) {
        u1 = 1e-12;
    }
    double mag = sqrt(-2.0 * log(u1));
    return mag * cos(2.0 * M_PI * u2) * sigma;
}

static const PSCMLaunchBaseline *ps_cm_launch_baseline(void) {
    static PSCMLaunchBaseline s_base;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        uint64_t seed = 0;
        arc4random_buf(&seed, sizeof(seed));
        if (seed == 0) {
            seed = 0x2545F4914F6CDD1DULL;
        }
        // Per-launch randomized slight resting tilt (~+/- 3.5 deg) and azimuth
        double roll = (ps_cm_rng_uniform01(&seed) - 0.5) * 0.12;
        double pitch = (ps_cm_rng_uniform01(&seed) - 0.5) * 0.12;
        double yaw = (ps_cm_rng_uniform01(&seed) - 0.5) * (2.0 * M_PI);
        double cr = cos(roll * 0.5), sr = sin(roll * 0.5);
        double cp = cos(pitch * 0.5), sp = sin(pitch * 0.5);
        double cy = cos(yaw * 0.5), sy = sin(yaw * 0.5);
        CMQuaternion q = {
            .w = cr * cp * cy + sr * sp * sy,
            .x = sr * cp * cy - cr * sp * sy,
            .y = cr * sp * cy + sr * cp * sy,
            .z = cr * cp * sy - sr * sp * cy
        };
        double norm = sqrt(q.x * q.x + q.y * q.y + q.z * q.z + q.w * q.w);
        if (isfinite(norm) && norm > 1e-12) {
            q.x /= norm; q.y /= norm; q.z /= norm; q.w /= norm;
        } else {
            q = (CMQuaternion){ .x = 0.0, .y = 0.0, .z = 0.0, .w = 1.0 };
        }
        s_base.baseQuat = q;
        s_base.baseHeadingDeg = ps_cm_rng_uniform01(&seed) * 360.0;
        s_base.baseHeadingAccuracy = 10.0 + ps_cm_rng_uniform01(&seed) * 12.0;
        double horizMag = 18.0 + ps_cm_rng_uniform01(&seed) * 8.0;
        double vertMag = -47.0 + ps_cm_rng_uniform01(&seed) * 10.0;
        double magAz = ps_cm_rng_uniform01(&seed) * (2.0 * M_PI);
        s_base.worldMag = (CMMagneticField){
            .x = horizMag * cos(magAz),
            .y = horizMag * sin(magAz),
            .z = vertMag
        };
        s_base.basePressureKPa = 100.6 + ps_cm_rng_uniform01(&seed) * 1.5;
    });
    return &s_base;
}

static PSVirtualMotionState *ps_shared_default_motion_state(void) {
    static PSVirtualMotionState *s_defaultState = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        s_defaultState = [[PSVirtualMotionState alloc] init];
    });
    return s_defaultState;
}

static inline double ps_motion_micro_jitter(uint64_t seed, double scale) {
    uint64_t st = seed ^ 0x9E3779B97F4A7C15ULL;
    return ps_cm_rng_gaussian(&st, scale * 0.5);
}

static PSVirtualMotionSamplePayload *ps_motion_sample_payload(id sample, BOOL createIfMissing);
static PSVirtualAttitudePayload *ps_attitude_payload(id att, BOOL createIfMissing);

static BOOL ps_is_virtual_motion_sample(id sample) {
    if (sample == nil) {
        return NO;
    }
    return (ps_motion_sample_payload(sample, NO) != nil) || (ps_attitude_payload(sample, NO) != nil);
}

static NSTimeInterval ps_cm_next_virtual_timestamp_locked(double up) {
    static const double kMaxLeadSeconds = 0.01;
    double ts = (isfinite(up) && up >= 0.0) ? up : 0.0;
    if (ts <= s_ps_cm_last_virtual_ts) {
        double nudged = s_ps_cm_last_virtual_ts + 0.0001;
        double ceiling = ts + kMaxLeadSeconds;
        ts = (nudged <= ceiling) ? nudged : ceiling;
        if (ts < s_ps_cm_last_virtual_ts) {
            ts = s_ps_cm_last_virtual_ts;
        }
    }
    s_ps_cm_last_virtual_ts = ts;
    return ts;
}

static NSTimeInterval ps_cm_next_virtual_timestamp(void) {
    double up = [[NSProcessInfo processInfo] systemUptime];
    if (!isfinite(up) || up < 0.0) {
        up = 0.0;
    }
    os_unfair_lock_lock(&s_ps_cm_clock_lock);
    double ts = ps_cm_next_virtual_timestamp_locked(up);
    os_unfair_lock_unlock(&s_ps_cm_clock_lock);
    return ts;
}

static NSTimeInterval ps_cm_aligned_real_timestamp(id sample, double rawTs, BOOL isContinuous) {
    if (sample == nil) {
        return ps_cm_next_virtual_timestamp();
    }
    const void *assocKey = isContinuous ? &kPSRealAlignedContinuousTimestampKey : &kPSRealAlignedTimestampKey;
    @synchronized (sample) {
        NSNumber *cached = objc_getAssociatedObject(sample, assocKey);
        if (cached != nil) {
            return [cached doubleValue];
        }
        double up = [[NSProcessInfo processInfo] systemUptime];
        if (!isfinite(up) || up < 0.0) {
            up = 0.0;
        }
        double aligned;
        os_unfair_lock_lock(&s_ps_cm_clock_lock);
        if (!isfinite(rawTs) || rawTs <= 0.0) {
            aligned = ps_cm_next_virtual_timestamp_locked(up);
        } else {
            BOOL *hasOffsetPtr = isContinuous ? &s_ps_cm_has_real_cont_ts_offset : &s_ps_cm_has_real_ts_offset;
            double *offsetPtr = isContinuous ? &s_ps_cm_real_cont_ts_offset : &s_ps_cm_real_ts_offset;
            double candidate = *hasOffsetPtr ? (rawTs + *offsetPtr) : rawTs;
            if (!isfinite(candidate) || candidate > up + 0.01 || candidate < 0.0 || (up - candidate) > 60.0) {
                *offsetPtr = up - rawTs;
                *hasOffsetPtr = YES;
                candidate = up;
            }
            aligned = candidate;
            if (!isContinuous && aligned > s_ps_cm_last_virtual_ts) {
                s_ps_cm_last_virtual_ts = aligned;
            }
        }
        os_unfair_lock_unlock(&s_ps_cm_clock_lock);
        objc_setAssociatedObject(sample,
                                 assocKey,
                                 @(aligned),
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return aligned;
    }
}

static void ps_cm_observe_real_sample(id sample) {
    if (sample == nil || ps_is_virtual_motion_sample(sample)) {
        return;
    }
    if ([sample respondsToSelector:@selector(timestamp)]) {
        double rawTs = ((double (*)(id, SEL))objc_msgSend)(sample, @selector(timestamp));
        (void)ps_cm_aligned_real_timestamp(sample, rawTs, NO);
    }
    SEL contTsSel = NSSelectorFromString(@"continuousTimestamp");
    if ([sample respondsToSelector:contTsSel]) {
        double rawContTs = ((double (*)(id, SEL))objc_msgSend)(sample, contTsSel);
        (void)ps_cm_aligned_real_timestamp(sample, rawContTs, YES);
    }
}

static CMRotationMatrix ps_cm_rotmat_from_quat(CMQuaternion q) {
    double xx = q.x * q.x, yy = q.y * q.y, zz = q.z * q.z;
    double xy = q.x * q.y, xz = q.x * q.z, yz = q.y * q.z;
    double xw = q.x * q.w, yw = q.y * q.w, zw = q.z * q.w;
    return (CMRotationMatrix){
        .m11 = 1.0 - 2.0 * (yy + zz), .m12 = 2.0 * (xy - zw), .m13 = 2.0 * (xz + yw),
        .m21 = 2.0 * (xy + zw),       .m22 = 1.0 - 2.0 * (xx + zz), .m23 = 2.0 * (yz - xw),
        .m31 = 2.0 * (xz - yw),       .m32 = 2.0 * (yz + xw),       .m33 = 1.0 - 2.0 * (xx + yy)
    };
}

static void ps_attitude_update_from_quaternion_locked(PSVirtualAttitudePayload *att, CMQuaternion q) {
    double normSq = q.x * q.x + q.y * q.y + q.z * q.z + q.w * q.w;
    if (!isfinite(normSq) || normSq <= 1e-18) {
        q = (CMQuaternion){ .x = 0.00425, .y = 0.0006, .z = 0.0, .w = 0.99999079 };
        normSq = q.x * q.x + q.y * q.y + q.z * q.z + q.w * q.w;
    }
    double invNorm = 1.0 / sqrt(normSq);
    q.x *= invNorm;
    q.y *= invNorm;
    q.z *= invNorm;
    q.w *= invNorm;
    att->_quaternion = q;

    CMRotationMatrix m = ps_cm_rotmat_from_quat(q);
    att->_rotationMatrix = m;
    double clampedSinPitch = fmax(-1.0, fmin(1.0, m.m32));
    att->_pitch = asin(clampedSinPitch);
    att->_roll = atan2(-m.m31, m.m33);
    att->_yaw = atan2(-m.m12, m.m22);
}

static PSVirtualAttitudePayload *ps_make_initialized_attitude_payload(CMQuaternion q) {
    PSVirtualAttitudePayload *payload = [[PSVirtualAttitudePayload alloc] init];
    ps_attitude_update_from_quaternion_locked(payload, q);
    return payload;
}

static PSVirtualAttitudePayload *ps_attitude_payload(id att, BOOL createIfMissing) {
    if (att == nil) {
        return nil;
    }
    @synchronized (att) {
        PSVirtualAttitudePayload *payload = objc_getAssociatedObject(att, &kPSAttitudePayloadKey);
        if (payload == nil && createIfMissing) {
            payload = ps_make_initialized_attitude_payload((CMQuaternion){
                .x = 0.00425, .y = 0.0006, .z = 0.0, .w = 0.99999079
            });
            objc_setAssociatedObject(att, &kPSAttitudePayloadKey, payload, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        return payload;
    }
}

static CMAttitude *ps_make_virtual_attitude_with_quaternion(CMQuaternion q) {
    Class attCls = objc_getClass("CMAttitude");
    if (attCls == Nil) {
        return nil;
    }
    CMAttitude *att = [[attCls alloc] init];
    if (att != nil) {
        PSVirtualAttitudePayload *payload = ps_make_initialized_attitude_payload(q);
        objc_setAssociatedObject(att, &kPSAttitudePayloadKey, payload, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return att;
}

static PSVirtualMotionSamplePayload *ps_make_initialized_motion_payload_for_state(
    BOOL includeAttitude,
    PSVirtualMotionState *state) {
    PSVirtualMotionSamplePayload *payload = [[PSVirtualMotionSamplePayload alloc] init];
    (void)atomic_fetch_add_explicit(&s_ps_motion_tick, 1ULL, memory_order_relaxed);
    const PSCMLaunchBaseline *base = ps_cm_launch_baseline();
    PSVirtualMotionState *effState = state ?: ps_shared_default_motion_state();
    payload->_timestamp = ps_cm_next_virtual_timestamp();
    payload->_hasTimestamp = YES;

    CMQuaternion q;
    CMRotationRate omega;
    CMAcceleration userAcc;
    double accelNoiseX, accelNoiseY, accelNoiseZ;
    double gyroNoiseX, gyroNoiseY, gyroNoiseZ;
    double magNoiseX, magNoiseY, magNoiseZ;
    CMAttitudeReferenceFrame refFrame = CMAttitudeReferenceFrameXArbitraryZVertical;

    @synchronized (effState) {
        if (state != nil && state.dmReferenceFrame != 0) {
            refFrame = state.dmReferenceFrame;
        }
        uint64_t rng = effState.rngState;
        if (!effState.hasSimQuat) {
            effState.simQuat = base->baseQuat;
            effState.simOmega = (CMRotationRate){
                .x = ps_cm_rng_gaussian(&rng, 0.0004),
                .y = ps_cm_rng_gaussian(&rng, 0.0004),
                .z = ps_cm_rng_gaussian(&rng, 0.0004)
            };
            effState.simUserAccel = (CMAcceleration){
                .x = ps_cm_rng_gaussian(&rng, 0.0003),
                .y = ps_cm_rng_gaussian(&rng, 0.0003),
                .z = ps_cm_rng_gaussian(&rng, 0.0003)
            };
            effState.hasSimQuat = YES;
            effState.simLastTs = payload->_timestamp;
        } else {
            double dt = payload->_timestamp - effState.simLastTs;
            effState.simLastTs = payload->_timestamp;
            if (dt > 0.0) {
                if (dt > 0.2) {
                    dt = 0.2;
                }
                // Gentle restoring torque toward per-launch resting pose so micro-tremor never diverges
                CMQuaternion qCur = effState.simQuat;
                CMQuaternion qBase = base->baseQuat;
                CMQuaternion qErr = {
                    .w =  qCur.w * qBase.w + qCur.x * qBase.x + qCur.y * qBase.y + qCur.z * qBase.z,
                    .x =  qCur.w * qBase.x - qCur.x * qBase.w - qCur.y * qBase.z + qCur.z * qBase.y,
                    .y =  qCur.w * qBase.y + qCur.x * qBase.z - qCur.y * qBase.w - qCur.z * qBase.x,
                    .z =  qCur.w * qBase.z - qCur.x * qBase.y + qCur.y * qBase.x - qCur.z * qBase.w
                };
                if (qErr.w < 0.0) {
                    qErr.x = -qErr.x; qErr.y = -qErr.y; qErr.z = -qErr.z; qErr.w = -qErr.w;
                }
                double alphaW = exp(-dt / 0.22);
                double sigmaW = 0.0009 * sqrt(fmax(0.0, 1.0 - alphaW * alphaW));
                double restore = 0.8 * (1.0 - alphaW);
                CMRotationRate wPrev = effState.simOmega;
                CMRotationRate wNext = {
                    .x = alphaW * wPrev.x + restore * (2.0 * qErr.x) + ps_cm_rng_gaussian(&rng, sigmaW),
                    .y = alphaW * wPrev.y + restore * (2.0 * qErr.y) + ps_cm_rng_gaussian(&rng, sigmaW),
                    .z = alphaW * wPrev.z + restore * (2.0 * qErr.z) + ps_cm_rng_gaussian(&rng, sigmaW)
                };
                effState.simOmega = wNext;

                double alphaA = exp(-dt / 0.16);
                double sigmaA = 0.00055 * sqrt(fmax(0.0, 1.0 - alphaA * alphaA));
                CMAcceleration aPrev = effState.simUserAccel;
                effState.simUserAccel = (CMAcceleration){
                    .x = alphaA * aPrev.x + ps_cm_rng_gaussian(&rng, sigmaA),
                    .y = alphaA * aPrev.y + ps_cm_rng_gaussian(&rng, sigmaA),
                    .z = alphaA * aPrev.z + ps_cm_rng_gaussian(&rng, sigmaA)
                };

                double omegaMag = sqrt(wNext.x * wNext.x + wNext.y * wNext.y + wNext.z * wNext.z);
                double theta = omegaMag * dt;
                CMQuaternion dq;
                if (theta > 1e-8 && omegaMag > 0.0) {
                    double s = sin(0.5 * theta) / omegaMag;
                    dq = (CMQuaternion){ .x = wNext.x * s, .y = wNext.y * s, .z = wNext.z * s, .w = cos(0.5 * theta) };
                } else {
                    dq = (CMQuaternion){ .x = 0.5 * wNext.x * dt, .y = 0.5 * wNext.y * dt, .z = 0.5 * wNext.z * dt, .w = 1.0 };
                }
                CMQuaternion q1 = {
                    .w = qCur.w * dq.w - qCur.x * dq.x - qCur.y * dq.y - qCur.z * dq.z,
                    .x = qCur.w * dq.x + qCur.x * dq.w + qCur.y * dq.z - qCur.z * dq.y,
                    .y = qCur.w * dq.y - qCur.x * dq.z + qCur.y * dq.w + qCur.z * dq.x,
                    .z = qCur.w * dq.z + qCur.x * dq.y - qCur.y * dq.x + qCur.z * dq.w
                };
                double norm = sqrt(q1.x * q1.x + q1.y * q1.y + q1.z * q1.z + q1.w * q1.w);
                if (isfinite(norm) && norm > 1e-12) {
                    double inv = 1.0 / norm;
                    q1.x *= inv; q1.y *= inv; q1.z *= inv; q1.w *= inv;
                    effState.simQuat = q1;
                }
            }
        }
        q = effState.simQuat;
        omega = effState.simOmega;
        userAcc = effState.simUserAccel;
        accelNoiseX = ps_cm_rng_gaussian(&rng, 0.00028);
        accelNoiseY = ps_cm_rng_gaussian(&rng, 0.00028);
        accelNoiseZ = ps_cm_rng_gaussian(&rng, 0.00028);
        gyroNoiseX = ps_cm_rng_gaussian(&rng, 0.00022);
        gyroNoiseY = ps_cm_rng_gaussian(&rng, 0.00022);
        gyroNoiseZ = ps_cm_rng_gaussian(&rng, 0.00022);
        magNoiseX = ps_cm_rng_gaussian(&rng, 0.035);
        magNoiseY = ps_cm_rng_gaussian(&rng, 0.035);
        magNoiseZ = ps_cm_rng_gaussian(&rng, 0.035);
        effState.rngState = rng;
    }

    // Derive body-frame gravity, magnetic field, and Euler yaw from the coupled quaternion
    CMRotationMatrix rot = ps_cm_rotmat_from_quat(q);
    double m11 = rot.m11, m12 = rot.m12, m13 = rot.m13;
    double m21 = rot.m21, m22 = rot.m22, m23 = rot.m23;
    double m31 = rot.m31, m32 = rot.m32, m33 = rot.m33;

    payload->_gravity = (CMAcceleration){ .x = -m31, .y = -m32, .z = -m33 };
    payload->_userAcceleration = userAcc;
    payload->_acceleration = (CMAcceleration){
        .x = payload->_gravity.x + userAcc.x + accelNoiseX,
        .y = payload->_gravity.y + userAcc.y + accelNoiseY,
        .z = payload->_gravity.z + userAcc.z + accelNoiseZ
    };
    payload->_rotationRate = (CMRotationRate){
        .x = omega.x + gyroNoiseX,
        .y = omega.y + gyroNoiseY,
        .z = omega.z + gyroNoiseZ
    };
    // Rotate world-frame magnetic field into the same body frame as gravity (R^T * worldMag)
    CMMagneticField wm = base->worldMag;
    payload->_magneticField = (CMMagneticField){
        .x = m11 * wm.x + m21 * wm.y + m31 * wm.z + magNoiseX,
        .y = m12 * wm.x + m22 * wm.y + m32 * wm.z + magNoiseY,
        .z = m13 * wm.x + m23 * wm.y + m33 * wm.z + magNoiseZ
    };

    BOOL hasCalibratedMag = ps_cm_ref_frame_has_calibrated_mag(refFrame);
    BOOL hasNorth = ps_cm_ref_frame_has_north(refFrame);
    if (hasCalibratedMag) {
        payload->_calibratedMagneticField = (CMCalibratedMagneticField){
            .field = payload->_magneticField,
            .accuracy = CMMagneticFieldCalibrationAccuracyHigh
        };
    } else {
        payload->_calibratedMagneticField = (CMCalibratedMagneticField){
            .field = { .x = 0.0, .y = 0.0, .z = 0.0 },
            .accuracy = CMMagneticFieldCalibrationAccuracyUncalibrated
        };
    }
    if (hasNorth) {
        double yawRad = atan2(-m12, m22);
        double deg = fmod(base->baseHeadingDeg - yawRad * (180.0 / M_PI), 360.0);
        if (deg < 0.0) {
            deg += 360.0;
        }
        payload->_heading = deg;
        payload->_headingAccuracy = base->baseHeadingAccuracy;
    } else {
        payload->_heading = -1.0;
        payload->_headingAccuracy = -1.0;
    }
    if (includeAttitude) {
        payload->_attitude = ps_make_virtual_attitude_with_quaternion(q);
    }
    payload->_relativeAltitude = @(0.0);
    payload->_pressure = @(base->basePressureKPa);
    return payload;
}

static PSVirtualMotionSamplePayload *ps_make_initialized_motion_payload(BOOL includeAttitude) {
    return ps_make_initialized_motion_payload_for_state(includeAttitude, nil);
}

static PSVirtualMotionSamplePayload *ps_motion_sample_payload(id sample, BOOL createIfMissing) {
    if (sample == nil) {
        return nil;
    }
    @synchronized (sample) {
        PSVirtualMotionSamplePayload *payload = objc_getAssociatedObject(sample, &kPSMotionSamplePayloadKey);
        if (payload == nil && createIfMissing) {
            Class dmCls = objc_getClass("CMDeviceMotion");
            BOOL needAtt = (dmCls != Nil && [sample isKindOfClass:dmCls]);
            payload = ps_make_initialized_motion_payload_for_state(needAtt, nil);
            objc_setAssociatedObject(sample, &kPSMotionSamplePayloadKey, payload, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        return payload;
    }
}

static id ps_make_virtual_sample_instance_with_state(Class cls, PSVirtualMotionState *state) {
    if (cls == Nil) {
        return nil;
    }
    id instance = [[cls alloc] init];
    if (instance != nil) {
        Class dmCls = objc_getClass("CMDeviceMotion");
        BOOL needAtt = (dmCls != Nil && [cls isSubclassOfClass:dmCls]);
        PSVirtualMotionSamplePayload *payload = ps_make_initialized_motion_payload_for_state(needAtt, state);
        objc_setAssociatedObject(instance, &kPSMotionSamplePayloadKey, payload, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (needAtt) {
            CMAttitudeReferenceFrame refFrame = (state != nil && state.dmReferenceFrame != 0)
                ? state.dmReferenceFrame
                : CMAttitudeReferenceFrameXArbitraryZVertical;
            objc_setAssociatedObject(instance, &kPSMotionSampleRefFrameKey, @(refFrame), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    }
    return instance;
}

static CMAltitudeData *ps_make_virtual_altitude_sample(BOOL isFirstSample) {
    Class altDataCls = objc_getClass("CMAltitudeData");
    if (altDataCls == Nil) {
        return nil;
    }
    CMAltitudeData *instance = [[altDataCls alloc] init];
    if (instance != nil) {
        PSVirtualMotionSamplePayload *payload = ps_make_initialized_motion_payload(NO);
        const PSCMLaunchBaseline *base = ps_cm_launch_baseline();
        uint64_t t = atomic_fetch_add_explicit(&s_ps_motion_tick, 1ULL, memory_order_relaxed);
        double relAlt = isFirstSample ? 0.0 : ps_motion_micro_jitter(t ^ 0xDDULL, 0.02);
        double press = base->basePressureKPa + (isFirstSample ? 0.0 : ps_motion_micro_jitter(t ^ 0xEEULL, 0.002));
        payload->_relativeAltitude = @(relAlt);
        payload->_pressure = @(press);
        objc_setAssociatedObject(instance, &kPSMotionSamplePayloadKey, payload, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return instance;
}

static NSTimeInterval ps_effective_mag_update_interval(id mgr) {
    PSVirtualMotionState *st = ps_motion_state(mgr, NO);
    if (st != nil) {
        @synchronized (st) {
            if (st.hasExplicitMagUpdateInterval) {
                return st.explicitMagUpdateInterval;
            }
        }
    }
    return 0.01;
}

static dispatch_source_t ps_create_suspended_motion_timer(id owner,
                                                          NSTimeInterval interval,
                                                          NSOperationQueue *queue,
                                                          void (^emitBlock)(id strongOwner)) {
    if (owner == nil || emitBlock == nil) {
        return nil;
    }
    double sec = (isfinite(interval) && interval >= 0.01) ? interval : 0.01;
    NSOperationQueue *targetQueue = queue ?: [NSOperationQueue mainQueue];
    __weak id weakOwner = owner;
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                                     dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
    if (timer == nil) {
        return nil;
    }
    __weak dispatch_source_t weakTimer = timer;
    uint64_t ns = (uint64_t)(sec * (double)NSEC_PER_SEC);
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 0), ns, ns / 5ULL);
    dispatch_source_set_event_handler(timer, ^{
        id strongOwner = weakOwner;
        if (strongOwner == nil) {
            dispatch_source_t t = weakTimer;
            if (t != nil) {
                dispatch_source_cancel(t);
            }
            return;
        }
        [targetQueue addOperationWithBlock:^{
            id innerOwner = weakOwner;
            if (innerOwner != nil) {
                emitBlock(innerOwner);
            }
        }];
    });
    return timer;
}

static inline void ps_swizzle_cm_sel_if_defined(CFMutableDictionaryRef *dictPtr,
                                                Class cls,
                                                SEL origSel,
                                                SEL hookSel) {
    if (cls != Nil && origSel != NULL && hookSel != NULL &&
        ps_class_defines_instance_method(cls, origSel)) {
        ps_swizzle_class_sel_storing_imp(&s_cm_swizzle_lock, dictPtr, cls, origSel, hookSel);
    }
}

typedef id (*ps_cm_copy_zone_imp_t)(id, SEL, NSZone *) NS_RETURNS_RETAINED;

__attribute__((visibility("hidden")))
@interface PSVirtualAttitudeCoder : NSCoder {
@public
    CMQuaternion _q;
}
- (instancetype)initWithQuaternion:(CMQuaternion)q;
@end

@implementation PSVirtualAttitudeCoder
- (instancetype)initWithQuaternion:(CMQuaternion)q {
    self = [super init];
    if (self != nil) {
        _q = q;
    }
    return self;
}
- (BOOL)allowsKeyedCoding {
    return YES;
}
- (BOOL)requiresSecureCoding {
    return YES;
}
- (BOOL)containsValueForKey:(NSString *)key {
    return [key isEqualToString:@"kCMAttitudeCodingKeyQW"] ||
           [key isEqualToString:@"kCMAttitudeCodingKeyQX"] ||
           [key isEqualToString:@"kCMAttitudeCodingKeyQY"] ||
           [key isEqualToString:@"kCMAttitudeCodingKeyQZ"];
}
- (double)decodeDoubleForKey:(NSString *)key {
    if ([key isEqualToString:@"kCMAttitudeCodingKeyQW"]) return _q.w;
    if ([key isEqualToString:@"kCMAttitudeCodingKeyQX"]) return _q.x;
    if ([key isEqualToString:@"kCMAttitudeCodingKeyQY"]) return _q.y;
    if ([key isEqualToString:@"kCMAttitudeCodingKeyQZ"]) return _q.z;
    return 0.0;
}
@end

static NSInteger ps_cm_calibration_level_for_accuracy(CMMagneticFieldCalibrationAccuracy accuracy) {
    switch (accuracy) {
        case CMMagneticFieldCalibrationAccuracyHigh:
            return 6;
        case CMMagneticFieldCalibrationAccuracyMedium:
            return 4;
        case CMMagneticFieldCalibrationAccuracyLow:
            return 2;
        case CMMagneticFieldCalibrationAccuracyUncalibrated:
        default:
            return 0;
    }
}

static NSTimeInterval ps_cm_effective_sample_timestamp(id sample) {
    PSVirtualMotionSamplePayload *payload = ps_motion_sample_payload(sample, NO);
    if (payload != nil) {
        os_unfair_lock_lock(&payload->_lock);
        if (!payload->_hasTimestamp) {
            payload->_timestamp = ps_cm_next_virtual_timestamp();
            payload->_hasTimestamp = YES;
        }
        NSTimeInterval ts = payload->_timestamp;
        os_unfair_lock_unlock(&payload->_lock);
        return ts;
    }
    NSNumber *cached = objc_getAssociatedObject(sample, &kPSRealAlignedTimestampKey);
    if (cached != nil) {
        return [cached doubleValue];
    }
    return [sample respondsToSelector:@selector(timestamp)]
        ? ((double (*)(id, SEL))objc_msgSend)(sample, @selector(timestamp))
        : 0.0;
}

static BOOL ps_cm_vec3_close(double ax, double ay, double az,
                             double bx, double by, double bz,
                             double tol) {
    return (fabs(ax - bx) < tol && fabs(ay - by) < tol && fabs(az - bz) < tol);
}

static double ps_cm_sample_timestamp_value(id sample) {
    PSVirtualMotionSamplePayload *payload = ps_motion_sample_payload(sample, NO);
    if (payload == nil) {
        return 0.0;
    }
    os_unfair_lock_lock(&payload->_lock);
    if (!payload->_hasTimestamp) {
        payload->_timestamp = ps_cm_next_virtual_timestamp();
        payload->_hasTimestamp = YES;
    }
    double ts = payload->_timestamp;
    os_unfair_lock_unlock(&payload->_lock);
    return ts;
}

static BOOL ps_cm_equal_timestamps(id a, id b) {
    return fabs(ps_cm_effective_sample_timestamp(a) - ps_cm_effective_sample_timestamp(b)) < 1e-9;
}

#define PS_CM_CALL_ORIG_0(slot, retType, selExpr, fallbackVal) \
    { \
        BOOL pushed = NO; \
        IMP origIMP = ps_lookup_orig_imp_and_push(&s_cm_swizzle_lock, s_cm_orig_imps[(slot)], self, &pushed); \
        if (origIMP != NULL) { \
            @try { \
                return ((retType (*)(id, SEL))origIMP)(self, (selExpr)); \
            } @finally { \
                ps_pop_orig_imp_frame(pushed); \
            } \
        } \
        return (fallbackVal); \
    }

static NSTimeInterval ps_cm_read_timestamp(id self,
                                           pt_cm_imp_slot_t slot,
                                           SEL origSel,
                                           BOOL isContinuous,
                                           const void *caller) {
    if (ps_motion_sample_payload(self, NO) != nil) {
        return ps_cm_sample_timestamp_value(self);
    }
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_cm_swizzle_lock, s_cm_orig_imps[slot], self, &pushed);
    NSTimeInterval orig = 0.0;
    if (origIMP != NULL) {
        @try {
            orig = ((NSTimeInterval (*)(id, SEL))origIMP)(self, origSel);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    if (pt_is_bypass_enabled() && !ps_is_effective_system_or_playtools_caller(caller)) {
        return ps_cm_aligned_real_timestamp(self, orig, isContinuous);
    }
    return orig;
}

static double ps_cm_read_dm_heading(id self,
                                    pt_cm_imp_slot_t slot,
                                    SEL origSel,
                                    BOOL isAccuracy,
                                    const void *caller) {
    PSVirtualMotionSamplePayload *payload = ps_motion_sample_payload(self, NO);
    if (payload != nil) {
        return isAccuracy ? payload->_headingAccuracy : payload->_heading;
    }
    NSNumber *refNum = objc_getAssociatedObject(self, &kPSMotionSampleRefFrameKey);
    if (refNum != nil &&
        !ps_cm_ref_frame_has_north((CMAttitudeReferenceFrame)refNum.unsignedIntegerValue) &&
        pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(caller)) {
        return -1.0;
    }
    PS_CM_CALL_ORIG_0(slot, double, origSel, -1.0);
}

static BOOL ps_cm_channel_is_active(id self, BOOL orig, ps_cm_channel_t ch, const void *caller) {
    if (!orig && pt_is_bypass_enabled() && !ps_is_effective_system_or_playtools_caller(caller)) {
        PSVirtualMotionState *st = ps_motion_state(self, NO);
        if (st != nil) {
            @synchronized (st) {
                return [st channel:ch]->_active;
            }
        }
    }
    return orig;
}

static id ps_cm_pull_channel_sample(id self,
                                    id orig,
                                    ps_cm_channel_t ch,
                                    const char *className,
                                    BOOL isDM,
                                    BOOL recordShieldHit,
                                    const void *caller) {
    ps_cm_observe_real_sample(orig);
    if (!pt_is_bypass_enabled() || ps_is_effective_system_or_playtools_caller(caller)) {
        return orig;
    }
    if (orig != nil) {
        if (isDM) {
            PSVirtualMotionState *st = ps_motion_state(self, NO);
            CMAttitudeReferenceFrame frame = (st != nil && st.dmReferenceFrame != 0)
                ? st.dmReferenceFrame
                : CMAttitudeReferenceFrameXArbitraryZVertical;
            objc_setAssociatedObject(orig, &kPSMotionSampleRefFrameKey, @(frame), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        return orig;
    }
    PSVirtualMotionState *st = ps_motion_state(self, NO);
    if (st == nil) {
        return nil;
    }
    NSTimeInterval iv = 0.01;
    if (ch == PS_CM_CH_ACCEL) {
        iv = ((CMMotionManager *)self).accelerometerUpdateInterval;
    } else if (ch == PS_CM_CH_GYRO) {
        iv = ((CMMotionManager *)self).gyroUpdateInterval;
    } else if (ch == PS_CM_CH_DM) {
        iv = ((CMMotionManager *)self).deviceMotionUpdateInterval;
    }
    @synchronized (st) {
        if (ch == PS_CM_CH_MAG && st.hasExplicitMagUpdateInterval) {
            iv = st.explicitMagUpdateInterval;
        }
        PSVirtualMotionChannel *c = [st channel:ch];
        if (!c->_active) {
            return nil;
        }
        double eff = (isfinite(iv) && iv >= 0.01) ? iv : 0.01;
        double now = [[NSProcessInfo processInfo] systemUptime];
        if (c->_lastSample != nil && now >= c->_lastMonoSec && (now - c->_lastMonoSec) < eff) {
            return c->_lastSample;
        }
        id fresh = ps_make_virtual_sample_instance_with_state(objc_getClass(className), st);
        if (fresh != nil) {
            if (recordShieldHit) {
                pt_shield_hit(PT_SHIELD_COREMOTION_SYNTH);
            }
            c->_lastSample = fresh;
            c->_lastMonoSec = now;
        }
        return fresh;
    }
}

static void ps_cm_start_channel_pull(id self,
                                     ps_cm_channel_t ch,
                                     BOOL nativeAvail,
                                     BOOL isDM,
                                     CMAttitudeReferenceFrame dmFrame,
                                     const void *caller) {
    if (!pt_is_bypass_enabled() || ps_is_effective_system_or_playtools_caller(caller)) {
        return;
    }
    if (!isDM && nativeAvail) {
        return;
    }
    PSVirtualMotionState *st = ps_motion_state(self, YES);
    @synchronized (st) {
        if (isDM) {
            st.dmReferenceFrame = (dmFrame != 0) ? dmFrame : CMAttitudeReferenceFrameXArbitraryZVertical;
            st.hasSimQuat = NO;
            st.simLastTs = 0.0;
        }
        if (!nativeAvail) {
            PSVirtualMotionChannel *c = [st channel:ch];
            c->_active = YES;
            c->_lastSample = nil;
            c->_lastMonoSec = 0.0;
        }
    }
}

static BOOL ps_cm_start_channel_push(id self,
                                     ps_cm_channel_t ch,
                                     BOOL nativeAvail,
                                     BOOL isDM,
                                     CMAttitudeReferenceFrame dmFrame,
                                     NSTimeInterval iv,
                                     const char *className,
                                     NSOperationQueue *queue,
                                     id handler,
                                     const void *caller) {
    if (!pt_is_bypass_enabled() || ps_is_effective_system_or_playtools_caller(caller)) {
        return NO;
    }
    if (!isDM && nativeAvail) {
        return NO;
    }
    PSVirtualMotionState *st = ps_motion_state(self, YES);
    @synchronized (st) {
        if (isDM) {
            st.dmReferenceFrame = (dmFrame != 0) ? dmFrame : CMAttitudeReferenceFrameXArbitraryZVertical;
            st.hasSimQuat = NO;
            st.simLastTs = 0.0;
        }
        if (!nativeAvail) {
            PSVirtualMotionChannel *c = [st channel:ch];
            c->_active = YES;
            c->_lastSample = nil;
            c->_lastMonoSec = 0.0;
            uint64_t gen = ++c->_gen;
            [c cancelTimer];
            if (handler != nil) {
                id userHandler = [handler copy];
                NSTimeInterval effIv = (ch == PS_CM_CH_MAG)
                    ? (st.hasExplicitMagUpdateInterval ? st.explicitMagUpdateInterval : 0.01)
                    : iv;
                dispatch_source_t timer = ps_create_suspended_motion_timer(self, effIv, queue, ^(id mgr) {
                    PSVirtualMotionState *curSt = ps_motion_state(mgr, NO);
                    id sample = nil;
                    if (curSt != nil) {
                        @synchronized (curSt) {
                            PSVirtualMotionChannel *curC = [curSt channel:ch];
                            if (curC->_active && curC->_gen == gen) {
                                sample = ps_make_virtual_sample_instance_with_state(objc_getClass(className), curSt);
                            }
                        }
                    }
                    if (sample != nil) {
                        ((void (^)(id, NSError *))userHandler)(sample, nil);
                    }
                });
                if (timer != nil) {
                    c->_timer = timer;
                    dispatch_resume(timer);
                }
                return YES;
            }
        }
    }
    return NO;
}

static void ps_cm_stop_channel(id self, ps_cm_channel_t ch, BOOL isDM) {
    PSVirtualMotionState *st = ps_motion_state(self, NO);
    if (st != nil) {
        @synchronized (st) {
            [[st channel:ch] stopAndReset];
            if (isDM) {
                st.dmReferenceFrame = 0;
                st.hasSimQuat = NO;
                st.simLastTs = 0.0;
            }
        }
    }
}

@implementation PSSwizzleHooks (PlayShadowCoreMotion)

- (id) pm_ps_cm_copyWithZone:(NSZone *)zone NS_RETURNS_RETAINED {
    PSVirtualAttitudePayload *attPayload = ps_attitude_payload(self, NO);
    if (attPayload != nil) {
        os_unfair_lock_lock(&attPayload->_lock);
        CMQuaternion q = attPayload->_quaternion;
        os_unfair_lock_unlock(&attPayload->_lock);
        CMAttitude *cloned = ps_make_virtual_attitude_with_quaternion(q);
        return cloned ?: self;
    }
    PSVirtualMotionSamplePayload *payload = ps_motion_sample_payload(self, NO);
    if (payload != nil) {
        Class dmCls = objc_getClass("CMDeviceMotion");
        if (dmCls != Nil && [self isKindOfClass:dmCls]) {
            CMDeviceMotion *cloned = [[object_getClass(self) alloc] init];
            if (cloned != nil) {
                PSVirtualMotionSamplePayload *copyPayload = [[PSVirtualMotionSamplePayload alloc] init];
                os_unfair_lock_lock(&payload->_lock);
                copyPayload->_hasTimestamp = payload->_hasTimestamp;
                copyPayload->_timestamp = payload->_timestamp;
                copyPayload->_acceleration = payload->_acceleration;
                copyPayload->_rotationRate = payload->_rotationRate;
                copyPayload->_magneticField = payload->_magneticField;
                copyPayload->_gravity = payload->_gravity;
                copyPayload->_userAcceleration = payload->_userAcceleration;
                copyPayload->_calibratedMagneticField = payload->_calibratedMagneticField;
                copyPayload->_heading = payload->_heading;
                copyPayload->_headingAccuracy = payload->_headingAccuracy;
                copyPayload->_relativeAltitude = [payload->_relativeAltitude copy];
                copyPayload->_pressure = [payload->_pressure copy];
                CMAttitude *att = payload->_attitude;
                os_unfair_lock_unlock(&payload->_lock);
                copyPayload->_attitude = [att copyWithZone:zone];
                objc_setAssociatedObject(cloned,
                                         &kPSMotionSamplePayloadKey,
                                         copyPayload,
                                         OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                NSNumber *refFrameNum = objc_getAssociatedObject(self, &kPSMotionSampleRefFrameKey);
                if (refFrameNum != nil) {
                    objc_setAssociatedObject(cloned,
                                             &kPSMotionSampleRefFrameKey,
                                             refFrameNum,
                                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                }
                return cloned;
            }
        }
        return self;
    }
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_cm_swizzle_lock, s_cm_orig_imps[PT_CM_SLOT_COPY], self, &pushed);
    if (origIMP != NULL) {
        id cloned = nil;
        @try {
            cloned = ((ps_cm_copy_zone_imp_t)origIMP)(self, @selector(copyWithZone:), zone);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
        if (cloned != nil && cloned != self) {
            NSNumber *refFrameNum = objc_getAssociatedObject(self, &kPSMotionSampleRefFrameKey);
            if (refFrameNum != nil) {
                objc_setAssociatedObject(cloned,
                                         &kPSMotionSampleRefFrameKey,
                                         refFrameNum,
                                         OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
        }
        return cloned;
    }
    return self;
}

- (void) pm_ps_cm_encodeWithCoder:(NSCoder *)coder {
    PSVirtualAttitudePayload *attPayload = ps_attitude_payload(self, NO);
    if (attPayload != nil) {
        os_unfair_lock_lock(&attPayload->_lock);
        CMQuaternion q = attPayload->_quaternion;
        os_unfair_lock_unlock(&attPayload->_lock);
        [coder encodeDouble:q.w forKey:@"kCMAttitudeCodingKeyQW"];
        [coder encodeDouble:q.x forKey:@"kCMAttitudeCodingKeyQX"];
        [coder encodeDouble:q.y forKey:@"kCMAttitudeCodingKeyQY"];
        [coder encodeDouble:q.z forKey:@"kCMAttitudeCodingKeyQZ"];
        return;
    }
    PSVirtualMotionSamplePayload *payload = ps_motion_sample_payload(self, NO);
    if (payload != nil) {
        NSTimeInterval ts = ps_cm_sample_timestamp_value(self);
        [coder encodeDouble:ts forKey:@"kCMLogItemCodingKeyTimestamp"];
        [coder encodeDouble:ts forKey:@"kCMLogItemCodingKeyContinuousTimestamp"];

        Class selfCls = object_getClass(self);
        if (selfCls == objc_getClass("CMAccelerometerData")) {
            [coder encodeDouble:payload->_acceleration.x forKey:@"kCMAccelerationCodingKeyX"];
            [coder encodeDouble:payload->_acceleration.y forKey:@"kCMAccelerationCodingKeyY"];
            [coder encodeDouble:payload->_acceleration.z forKey:@"kCMAccelerationCodingKeyZ"];
        } else if (selfCls == objc_getClass("CMGyroData")) {
            [coder encodeDouble:payload->_rotationRate.x forKey:@"kCMRotationRateCodingKeyX"];
            [coder encodeDouble:payload->_rotationRate.y forKey:@"kCMRotationRateCodingKeyY"];
            [coder encodeDouble:payload->_rotationRate.z forKey:@"kCMRotationRateCodingKeyZ"];
        } else if (selfCls == objc_getClass("CMMagnetometerData")) {
            [coder encodeDouble:payload->_magneticField.x forKey:@"kCMMagneticFieldCodingKeyX"];
            [coder encodeDouble:payload->_magneticField.y forKey:@"kCMMagneticFieldCodingKeyY"];
            [coder encodeDouble:payload->_magneticField.z forKey:@"kCMMagneticFieldCodingKeyZ"];
        } else if (selfCls == objc_getClass("CMAltitudeData")) {
            [coder encodeDouble:payload->_relativeAltitude.doubleValue forKey:@"kCMAltitudeCodingKeyAltitude"];
            [coder encodeDouble:payload->_pressure.doubleValue * 1000.0 forKey:@"kCMAltitudeCodingKeyPressure"];
        } else if (selfCls == objc_getClass("CMDeviceMotion")) {
            CMQuaternion q = payload->_attitude ? payload->_attitude.quaternion
                                                : (CMQuaternion){ .x = 0.00425, .y = 0.0006, .z = 0.0, .w = 0.99999079 };
            [coder encodeDouble:q.x forKey:@"kCMDeviceMotionCodingKeyQuaternionX"];
            [coder encodeDouble:q.y forKey:@"kCMDeviceMotionCodingKeyQuaternionY"];
            [coder encodeDouble:q.z forKey:@"kCMDeviceMotionCodingKeyQuaternionZ"];
            [coder encodeDouble:q.w forKey:@"kCMDeviceMotionCodingKeyQuaternionW"];
            [coder encodeDouble:payload->_userAcceleration.x forKey:@"kCMDeviceMotionCodingKeyUserAccelerationX"];
            [coder encodeDouble:payload->_userAcceleration.y forKey:@"kCMDeviceMotionCodingKeyUserAccelerationY"];
            [coder encodeDouble:payload->_userAcceleration.z forKey:@"kCMDeviceMotionCodingKeyUserAccelerationZ"];
            [coder encodeDouble:payload->_rotationRate.x forKey:@"kCMDeviceMotionCodingKeyRotationRateX"];
            [coder encodeDouble:payload->_rotationRate.y forKey:@"kCMDeviceMotionCodingKeyRotationRateY"];
            [coder encodeDouble:payload->_rotationRate.z forKey:@"kCMDeviceMotionCodingKeyRotationRateZ"];
            [coder encodeDouble:payload->_calibratedMagneticField.field.x forKey:@"kCMDeviceMotionCodingKeyMagneticFieldX"];
            [coder encodeDouble:payload->_calibratedMagneticField.field.y forKey:@"kCMDeviceMotionCodingKeyMagneticFieldY"];
            [coder encodeDouble:payload->_calibratedMagneticField.field.z forKey:@"kCMDeviceMotionCodingKeyMagneticFieldZ"];
            [coder encodeInteger:ps_cm_calibration_level_for_accuracy(payload->_calibratedMagneticField.accuracy)
                          forKey:@"kCMDeviceMotionCodingKeyMagneticFieldCalibrationLevel"];
            [coder encodeBool:YES forKey:@"kCMDeviceMotionCodingKeyDoingYawCorrection"];
            [coder encodeBool:YES forKey:@"kCMDeviceMotionCodingKeyDoingBiasEstimation"];
            [coder encodeBool:YES forKey:@"kCMDeviceMotionCodingKeyIsInitialized"];
            [coder encodeDouble:payload->_heading forKey:@"kCMDeviceMotionCodingKeyHeading"];
            [coder encodeBool:NO forKey:@"kCMDeviceMotionCodingKeyFusedWithVision"];
            [coder encodeBool:NO forKey:@"kCMDeviceMotionCodingKeyUsingVisionCorrections"];
            [coder encodeInteger:0 forKey:@"kCMDeviceMotionCodingKeySensorLocation"];
            [coder encodeDouble:payload->_headingAccuracy forKey:@"kCMDeviceMotionCodingKeyHeadingAccuracy"];
        }
        return;
    }
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_cm_swizzle_lock, s_cm_orig_imps[PT_CM_SLOT_ENCODE], self, &pushed);
    if (origIMP != NULL) {
        @try {
            ((void (*)(id, SEL, NSCoder *))origIMP)(self, @selector(encodeWithCoder:), coder);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
}

- (NSString *) pm_ps_cm_sample_description {
    PSVirtualAttitudePayload *attPayload = ps_attitude_payload(self, NO);
    if (attPayload != nil) {
        os_unfair_lock_lock(&attPayload->_lock);
        double r = attPayload->_roll * 180.0 / M_PI;
        double p = attPayload->_pitch * 180.0 / M_PI;
        double y = attPayload->_yaw * 180.0 / M_PI;
        os_unfair_lock_unlock(&attPayload->_lock);
        return [NSString stringWithFormat:@"CMAttitude Pitch: %f, Roll: %f, Yaw: %f\n", p, r, y];
    }
    PSVirtualMotionSamplePayload *payload = ps_motion_sample_payload(self, NO);
    if (payload != nil) {
        NSTimeInterval ts = ps_cm_sample_timestamp_value(self);
        Class selfCls = object_getClass(self);
        if (selfCls == objc_getClass("CMAccelerometerData")) {
            return [NSString stringWithFormat:@"x %f y %f z %f @ %f",
                    payload->_acceleration.x, payload->_acceleration.y, payload->_acceleration.z, ts];
        }
        if (selfCls == objc_getClass("CMGyroData")) {
            return [NSString stringWithFormat:@"x %f y %f z %f @ %f",
                    payload->_rotationRate.x, payload->_rotationRate.y, payload->_rotationRate.z, ts];
        }
        if (selfCls == objc_getClass("CMMagnetometerData")) {
            return [NSString stringWithFormat:@"x %f y %f z %f @ %f",
                    payload->_magneticField.x, payload->_magneticField.y, payload->_magneticField.z, ts];
        }
        if (selfCls == objc_getClass("CMAltitudeData")) {
            return [NSString stringWithFormat:@"Altitude %f Pressure %f @ %f",
                    payload->_relativeAltitude.doubleValue, payload->_pressure.doubleValue * 1000.0, ts];
        }
        CMQuaternion q = payload->_attitude ? payload->_attitude.quaternion
                                            : (CMQuaternion){ .x = 0.00425, .y = 0.0006, .z = 0.0, .w = 0.99999079 };
        return [NSString stringWithFormat:@"QuaternionX %f QuaternionY %f QuaternionZ %f QuaternionW %f UserAccelX %f UserAccelY %f UserAccelZ %f RotationRateX %f RotationRateY %f RotationRateZ %f @ %f",
                q.x, q.y, q.z, q.w,
                payload->_userAcceleration.x, payload->_userAcceleration.y, payload->_userAcceleration.z,
                payload->_rotationRate.x, payload->_rotationRate.y, payload->_rotationRate.z,
                ts];
    }
    PS_CM_CALL_ORIG_0(PT_CM_SLOT_DESC, NSString *, @selector(description),
                      ([NSString stringWithFormat:@"<%@ %p>", NSStringFromClass(object_getClass(self)), self]));
}

- (BOOL) pm_ps_cm_isEqual:(id)other {
    if (other == self) return YES;
    if (other == nil) return NO;
    if (ps_attitude_payload(self, NO) != nil || ps_attitude_payload(other, NO) != nil) {
        Class attCls = objc_getClass("CMAttitude");
        if (attCls == Nil || ![self isKindOfClass:attCls] || ![other isKindOfClass:attCls]) return NO;
        CMQuaternion q1 = ((CMAttitude *)self).quaternion;
        CMQuaternion q2 = ((CMAttitude *)other).quaternion;
        return (fabs(q1.x - q2.x) < 1e-6 && fabs(q1.y - q2.y) < 1e-6 &&
                fabs(q1.z - q2.z) < 1e-6 && fabs(q1.w - q2.w) < 1e-6);
    }
    if (ps_motion_sample_payload(self, NO) != nil || ps_motion_sample_payload(other, NO) != nil) {
        Class dmCls = objc_getClass("CMDeviceMotion");
        if (dmCls != Nil && [self isKindOfClass:dmCls]) {
            if (![other isKindOfClass:dmCls] || !ps_cm_equal_timestamps(self, other)) return NO;
            CMDeviceMotion *dm1 = (CMDeviceMotion *)self;
            CMDeviceMotion *dm2 = (CMDeviceMotion *)other;
            if (fabs(dm1.heading - dm2.heading) >= 1e-4) return NO;
            CMAcceleration g1 = dm1.gravity, g2 = dm2.gravity;
            CMAcceleration ua1 = dm1.userAcceleration, ua2 = dm2.userAcceleration;
            CMRotationRate rr1 = dm1.rotationRate, rr2 = dm2.rotationRate;
            CMCalibratedMagneticField mf1 = dm1.magneticField, mf2 = dm2.magneticField;
            if (!ps_cm_vec3_close(g1.x, g1.y, g1.z, g2.x, g2.y, g2.z, 1e-4) ||
                !ps_cm_vec3_close(ua1.x, ua1.y, ua1.z, ua2.x, ua2.y, ua2.z, 1e-4) ||
                !ps_cm_vec3_close(rr1.x, rr1.y, rr1.z, rr2.x, rr2.y, rr2.z, 1e-4) ||
                mf1.accuracy != mf2.accuracy ||
                !ps_cm_vec3_close(mf1.field.x, mf1.field.y, mf1.field.z, mf2.field.x, mf2.field.y, mf2.field.z, 1e-4)) {
                return NO;
            }
            CMAttitude *att1 = dm1.attitude, *att2 = dm2.attitude;
            return ((att1 == att2) || (att1 != nil && att2 != nil && [att1 isEqual:att2]));
        }
        Class accelCls = objc_getClass("CMAccelerometerData");
        if (accelCls != Nil && [self isKindOfClass:accelCls]) {
            if (![other isKindOfClass:accelCls] || !ps_cm_equal_timestamps(self, other)) return NO;
            CMAcceleration a1 = ((CMAccelerometerData *)self).acceleration, a2 = ((CMAccelerometerData *)other).acceleration;
            return ps_cm_vec3_close(a1.x, a1.y, a1.z, a2.x, a2.y, a2.z, 1e-4);
        }
        Class gyroCls = objc_getClass("CMGyroData");
        if (gyroCls != Nil && [self isKindOfClass:gyroCls]) {
            if (![other isKindOfClass:gyroCls] || !ps_cm_equal_timestamps(self, other)) return NO;
            CMRotationRate r1 = ((CMGyroData *)self).rotationRate, r2 = ((CMGyroData *)other).rotationRate;
            return ps_cm_vec3_close(r1.x, r1.y, r1.z, r2.x, r2.y, r2.z, 1e-4);
        }
        Class magCls = objc_getClass("CMMagnetometerData");
        if (magCls != Nil && [self isKindOfClass:magCls]) {
            if (![other isKindOfClass:magCls] || !ps_cm_equal_timestamps(self, other)) return NO;
            CMMagneticField m1 = ((CMMagnetometerData *)self).magneticField, m2 = ((CMMagnetometerData *)other).magneticField;
            return ps_cm_vec3_close(m1.x, m1.y, m1.z, m2.x, m2.y, m2.z, 1e-4);
        }
        Class altCls = objc_getClass("CMAltitudeData");
        if (altCls != Nil && [self isKindOfClass:altCls]) {
            if (![other isKindOfClass:altCls] || !ps_cm_equal_timestamps(self, other)) return NO;
            CMAltitudeData *ad1 = (CMAltitudeData *)self, *ad2 = (CMAltitudeData *)other;
            return (fabs(ad1.relativeAltitude.doubleValue - ad2.relativeAltitude.doubleValue) < 1e-4 &&
                    fabs(ad1.pressure.doubleValue - ad2.pressure.doubleValue) < 1e-4);
        }
        return NO;
    }
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_cm_swizzle_lock, s_cm_orig_imps[PT_CM_SLOT_ISEQUAL], self, &pushed);
    if (origIMP != NULL) {
        @try {
            return ((BOOL (*)(id, SEL, id))origIMP)(self, @selector(isEqual:), other);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    return (other == self);
}

- (NSTimeInterval) pm_ps_cm_sample_timestamp {
    return ps_cm_read_timestamp(self, PT_CM_SLOT_TIMESTAMP, @selector(timestamp), NO, __builtin_return_address(0));
}

- (NSTimeInterval) pm_ps_cm_sample_continuousTimestamp {
    return ps_cm_read_timestamp(self, PT_CM_SLOT_CONT_TS, NSSelectorFromString(@"continuousTimestamp"), YES, __builtin_return_address(0));
}

#define PS_CM_SAMPLE_FIELD_GETTER(name, retType, slot, origSelExpr, payloadExpr, fallbackVal) \
- (retType) name { \
    PSVirtualMotionSamplePayload *payload = ps_motion_sample_payload(self, NO); \
    if (payload != nil) { return (payloadExpr); } \
    PS_CM_CALL_ORIG_0((slot), retType, (origSelExpr), (fallbackVal)) \
}

#define PS_CM_ATT_LOCKED_GETTER(name, retType, slot, origSelExpr, fieldName, fallbackVal) \
- (retType) name { \
    PSVirtualAttitudePayload *att = ps_attitude_payload(self, NO); \
    if (att != nil) { \
        os_unfair_lock_lock(&att->_lock); \
        retType val = att->fieldName; \
        os_unfair_lock_unlock(&att->_lock); \
        return val; \
    } \
    PS_CM_CALL_ORIG_0((slot), retType, (origSelExpr), (fallbackVal)) \
}

#define PS_CM_PED_GETTER(name, retType, slot, origSelExpr, fieldName, fallbackVal) \
- (retType) name { \
    PSVirtualPedometerPayload *p = ps_pedometer_payload(self); \
    if (p != nil) { return p->fieldName; } \
    PS_CM_CALL_ORIG_0((slot), retType, (origSelExpr), (fallbackVal)) \
}

PS_CM_SAMPLE_FIELD_GETTER(pm_ps_cm_sample_acceleration, CMAcceleration, PT_CM_SLOT_ACCEL, @selector(acceleration),
                          payload->_acceleration, ((CMAcceleration){ 0.0, 0.0, 0.0 }))
PS_CM_SAMPLE_FIELD_GETTER(pm_ps_cm_sample_rotationRate, CMRotationRate, PT_CM_SLOT_ROT, @selector(rotationRate),
                          payload->_rotationRate, ((CMRotationRate){ 0.0, 0.0, 0.0 }))
PS_CM_SAMPLE_FIELD_GETTER(pm_ps_cm_sample_magneticField, CMMagneticField, PT_CM_SLOT_MAG, @selector(magneticField),
                          payload->_magneticField, ((CMMagneticField){ 0.0, 0.0, 0.0 }))
PS_CM_SAMPLE_FIELD_GETTER(pm_ps_cm_dm_gravity, CMAcceleration, PT_CM_SLOT_DM_GRAVITY, @selector(gravity),
                          payload->_gravity, ((CMAcceleration){ 0.0, 0.0, -1.0 }))
PS_CM_SAMPLE_FIELD_GETTER(pm_ps_cm_dm_userAcceleration, CMAcceleration, PT_CM_SLOT_DM_USER_ACCEL, @selector(userAcceleration),
                          payload->_userAcceleration, ((CMAcceleration){ 0.0, 0.0, 0.0 }))
PS_CM_SAMPLE_FIELD_GETTER(pm_ps_cm_dm_sensorLocation, CMDeviceMotionSensorLocation, PT_CM_SLOT_DM_SENSOR_LOC, @selector(sensorLocation),
                          CMDeviceMotionSensorLocationDefault, CMDeviceMotionSensorLocationDefault)
PS_CM_SAMPLE_FIELD_GETTER(pm_ps_cm_dm_isInitialized, BOOL, PT_CM_SLOT_DM_IS_INIT, NSSelectorFromString(@"isInitialized"),
                          YES, NO)
PS_CM_SAMPLE_FIELD_GETTER(pm_ps_cm_alt_relativeAltitude, NSNumber *, PT_CM_SLOT_ALT_REL, @selector(relativeAltitude),
                          payload->_relativeAltitude ?: @(0.0), @(0.0))
PS_CM_SAMPLE_FIELD_GETTER(pm_ps_cm_alt_pressure, NSNumber *, PT_CM_SLOT_ALT_PRESS, @selector(pressure),
                          payload->_pressure ?: @(101.325), @(101.325))

PS_CM_ATT_LOCKED_GETTER(pm_ps_cm_attitude_roll, double, PT_CM_SLOT_ATT_ROLL, @selector(roll), _roll, 0.0)
PS_CM_ATT_LOCKED_GETTER(pm_ps_cm_attitude_pitch, double, PT_CM_SLOT_ATT_PITCH, @selector(pitch), _pitch, 0.0)
PS_CM_ATT_LOCKED_GETTER(pm_ps_cm_attitude_yaw, double, PT_CM_SLOT_ATT_YAW, @selector(yaw), _yaw, 0.0)
PS_CM_ATT_LOCKED_GETTER(pm_ps_cm_attitude_quaternion, CMQuaternion, PT_CM_SLOT_ATT_QUAT, @selector(quaternion),
                        _quaternion, ((CMQuaternion){ 0.0, 0.0, 0.0, 1.0 }))
PS_CM_ATT_LOCKED_GETTER(pm_ps_cm_attitude_rotationMatrix, CMRotationMatrix, PT_CM_SLOT_ATT_MAT, @selector(rotationMatrix),
                        _rotationMatrix, ((CMRotationMatrix){ 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0 }))

PS_CM_PED_GETTER(pm_ps_cm_ped_data_startDate, NSDate *, PT_CM_SLOT_PED_START_DATE, @selector(startDate), _startDate, nil)
PS_CM_PED_GETTER(pm_ps_cm_ped_data_endDate, NSDate *, PT_CM_SLOT_PED_END_DATE, @selector(endDate), _endDate, nil)
PS_CM_PED_GETTER(pm_ps_cm_ped_data_numberOfSteps, NSNumber *, PT_CM_SLOT_PED_STEPS, @selector(numberOfSteps), _numberOfSteps, @(0))
PS_CM_PED_GETTER(pm_ps_cm_ped_data_distance, NSNumber *, PT_CM_SLOT_PED_DIST, @selector(distance), _distance, @(0.0))
PS_CM_PED_GETTER(pm_ps_cm_ped_data_floorsAscended, NSNumber *, PT_CM_SLOT_PED_FLOORS_ASC, @selector(floorsAscended), _floorsAscended, @(0))
PS_CM_PED_GETTER(pm_ps_cm_ped_data_floorsDescended, NSNumber *, PT_CM_SLOT_PED_FLOORS_DESC, @selector(floorsDescended), _floorsDescended, @(0))
PS_CM_PED_GETTER(pm_ps_cm_ped_data_currentPace, NSNumber *, PT_CM_SLOT_PED_CUR_PACE, @selector(currentPace), _currentPace, nil)
PS_CM_PED_GETTER(pm_ps_cm_ped_data_currentCadence, NSNumber *, PT_CM_SLOT_PED_CUR_CADENCE, @selector(currentCadence), _currentCadence, nil)
PS_CM_PED_GETTER(pm_ps_cm_ped_data_averageActivePace, NSNumber *, PT_CM_SLOT_PED_AVG_PACE, @selector(averageActivePace), _averageActivePace, nil)

#undef PS_CM_SAMPLE_FIELD_GETTER
#undef PS_CM_ATT_LOCKED_GETTER
#undef PS_CM_PED_GETTER

- (void) pm_ps_cm_attitude_multiplyByInverseOfAttitude:(CMAttitude *)attitude {
    PSVirtualAttitudePayload *att = ps_attitude_payload(self, NO);
    if (att != nil) {
        if (attitude == nil) {
            return;
        }
        CMQuaternion q2 = attitude.quaternion;
        double n2 = q2.x * q2.x + q2.y * q2.y + q2.z * q2.z + q2.w * q2.w;
        if (!isfinite(n2) || n2 <= 1e-18) {
            return;
        }
        double invN2 = 1.0 / n2;
        CMQuaternion q2Inv = { .x = -q2.x * invN2, .y = -q2.y * invN2, .z = -q2.z * invN2, .w = q2.w * invN2 };
        os_unfair_lock_lock(&att->_lock);
        CMQuaternion q1 = att->_quaternion;
        CMQuaternion res = {
            .w = q2Inv.w * q1.w - q2Inv.x * q1.x - q2Inv.y * q1.y - q2Inv.z * q1.z,
            .x = q2Inv.w * q1.x + q2Inv.x * q1.w + q2Inv.y * q1.z - q2Inv.z * q1.y,
            .y = q2Inv.w * q1.y - q2Inv.x * q1.z + q2Inv.y * q1.w + q2Inv.z * q1.x,
            .z = q2Inv.w * q1.z + q2Inv.x * q1.y - q2Inv.y * q1.x + q2Inv.z * q1.w
        };
        ps_attitude_update_from_quaternion_locked(att, res);
        os_unfair_lock_unlock(&att->_lock);
        return;
    }
    CMAttitude *effectiveArg = attitude;
    PSVirtualAttitudePayload *otherAtt = ps_attitude_payload(attitude, NO);
    if (otherAtt != nil) {
        os_unfair_lock_lock(&otherAtt->_lock);
        CMQuaternion q2 = otherAtt->_quaternion;
        os_unfair_lock_unlock(&otherAtt->_lock);
        Class attCls = objc_getClass("CMAttitude");
        CMAttitude *genuineTemp = (attCls != Nil)
            ? [[attCls alloc] initWithCoder:[[PSVirtualAttitudeCoder alloc] initWithQuaternion:q2]]
            : nil;
        if (genuineTemp == nil) {
            return;
        }
        effectiveArg = genuineTemp;
    } else if (ps_is_virtual_motion_sample(attitude)) {
        return;
    }
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_cm_swizzle_lock, s_cm_orig_imps[PT_CM_SLOT_ATT_MUL], self, &pushed);
    if (origIMP != NULL) {
        @try {
            ((void (*)(id, SEL, CMAttitude *))origIMP)(self, @selector(multiplyByInverseOfAttitude:), effectiveArg);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
}

- (CMAttitude *) pm_ps_cm_dm_attitude {
    PSVirtualMotionSamplePayload *payload = ps_motion_sample_payload(self, NO);
    if (payload != nil) {
        os_unfair_lock_lock(&payload->_lock);
        if (payload->_attitude == nil) {
            payload->_attitude = ps_make_virtual_attitude_with_quaternion((CMQuaternion){
                .x = 0.00425, .y = 0.0006, .z = 0.0, .w = 0.99999079
            });
        }
        CMAttitude *att = payload->_attitude;
        os_unfair_lock_unlock(&payload->_lock);
        return att;
    }
    PS_CM_CALL_ORIG_0(PT_CM_SLOT_DM_ATTITUDE, CMAttitude *, @selector(attitude), nil);
}

- (CMCalibratedMagneticField) pm_ps_cm_dm_magneticField {
    PSVirtualMotionSamplePayload *payload = ps_motion_sample_payload(self, NO);
    if (payload != nil) {
        return payload->_calibratedMagneticField;
    }
    CMCalibratedMagneticField orig = {
        .field = { .x = 0.0, .y = 0.0, .z = 0.0 },
        .accuracy = CMMagneticFieldCalibrationAccuracyUncalibrated
    };
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_cm_swizzle_lock, s_cm_orig_imps[PT_CM_SLOT_DM_MAG], self, &pushed);
    if (origIMP != NULL) {
        @try {
            orig = ((CMCalibratedMagneticField (*)(id, SEL))origIMP)(self, @selector(magneticField));
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    NSNumber *refNum = objc_getAssociatedObject(self, &kPSMotionSampleRefFrameKey);
    CMAttitudeReferenceFrame refFrame = (refNum != nil) ? (CMAttitudeReferenceFrame)refNum.unsignedIntegerValue : 0;
    BOOL hasCalibratedMag = ps_cm_ref_frame_has_calibrated_mag(refFrame);
    const void *caller = __builtin_return_address(0);
    if (hasCalibratedMag &&
        orig.accuracy == CMMagneticFieldCalibrationAccuracyUncalibrated &&
        orig.field.x == 0.0 && orig.field.y == 0.0 && orig.field.z == 0.0 &&
        pt_is_bypass_enabled() && !ps_is_effective_system_or_playtools_caller(caller)) {
        @synchronized (self) {
            NSValue *cached = objc_getAssociatedObject(self, &kPSRealDMMagneticFieldKey);
            if (cached != nil && strcmp(cached.objCType, @encode(CMCalibratedMagneticField)) == 0) {
                CMCalibratedMagneticField out = {0};
                [cached getValue:&out];
                return out;
            }
            uint64_t t = atomic_fetch_add_explicit(&s_ps_motion_tick, 1ULL, memory_order_relaxed);
            const PSCMLaunchBaseline *base = ps_cm_launch_baseline();
            CMCalibratedMagneticField synth = {
                .field = {
                    .x = base->worldMag.x + ps_motion_micro_jitter(t ^ 0x44ULL, 0.04),
                    .y = base->worldMag.y + ps_motion_micro_jitter(t ^ 0x55ULL, 0.04),
                    .z = base->worldMag.z + ps_motion_micro_jitter(t ^ 0x66ULL, 0.04)
                },
                .accuracy = CMMagneticFieldCalibrationAccuracyHigh
            };
            NSValue *boxed = [NSValue valueWithBytes:&synth objCType:@encode(CMCalibratedMagneticField)];
            objc_setAssociatedObject(self, &kPSRealDMMagneticFieldKey, boxed, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            return synth;
        }
    }
    if (refNum != nil && !hasCalibratedMag && pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(caller)) {
        return (CMCalibratedMagneticField){
            .field = { .x = 0.0, .y = 0.0, .z = 0.0 },
            .accuracy = CMMagneticFieldCalibrationAccuracyUncalibrated
        };
    }
    return orig;
}

- (double) pm_ps_cm_dm_heading {
    return ps_cm_read_dm_heading(self, PT_CM_SLOT_DM_HEADING, @selector(heading), NO, __builtin_return_address(0));
}

- (double) pm_ps_cm_dm_headingAccuracy {
    return ps_cm_read_dm_heading(self, PT_CM_SLOT_DM_HEADING_ACC, NSSelectorFromString(@"headingAccuracy"), YES, __builtin_return_address(0));
}

#define PS_CM_AVAIL_HOOK(sign, retType, methodName, condExpr, spoofVal) \
sign (retType) methodName { \
    if ((condExpr) && !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) { \
        return (spoofVal); \
    } \
    return [self methodName]; \
}

PS_CM_AVAIL_HOOK(+, BOOL, pm_ps_cm_ped_isStepCountingAvailable, pt_is_bypass_enabled() && ps_is_iphone_device_model(), YES)
PS_CM_AVAIL_HOOK(+, BOOL, pm_ps_cm_ped_isDistanceAvailable, pt_is_bypass_enabled() && ps_is_iphone_device_model(), YES)
PS_CM_AVAIL_HOOK(+, BOOL, pm_ps_cm_ped_isFloorCountingAvailable, pt_is_bypass_enabled() && ps_is_iphone_device_model(), YES)
PS_CM_AVAIL_HOOK(+, BOOL, pm_ps_cm_ped_isPaceAvailable, pt_is_bypass_enabled() && ps_is_iphone_device_model(), YES)
PS_CM_AVAIL_HOOK(+, BOOL, pm_ps_cm_ped_isCadenceAvailable, pt_is_bypass_enabled() && ps_is_iphone_device_model(), YES)
PS_CM_AVAIL_HOOK(+, BOOL, pm_ps_cm_ped_isPedometerEventTrackingAvailable, pt_is_bypass_enabled(), NO)
PS_CM_AVAIL_HOOK(+, CMAuthorizationStatus, pm_ps_cm_ped_authorizationStatus, pt_is_bypass_enabled(), CMAuthorizationStatusAuthorized)
PS_CM_AVAIL_HOOK(+, BOOL, pm_ps_cm_activity_isActivityAvailable, pt_is_bypass_enabled(), NO)
PS_CM_AVAIL_HOOK(-, BOOL, pm_ps_cm_isAccelerometerAvailable, pt_is_bypass_enabled(), YES)
PS_CM_AVAIL_HOOK(-, BOOL, pm_ps_cm_isGyroAvailable, pt_is_bypass_enabled(), YES)
PS_CM_AVAIL_HOOK(-, BOOL, pm_ps_cm_isMagnetometerAvailable, pt_is_bypass_enabled(), YES)
PS_CM_AVAIL_HOOK(-, BOOL, pm_ps_cm_isDeviceMotionAvailable, pt_is_bypass_enabled(), YES)
PS_CM_AVAIL_HOOK(+, BOOL, pm_ps_cm_isRelativeAltitudeAvailable, pt_is_bypass_enabled(), YES)
PS_CM_AVAIL_HOOK(+, BOOL, pm_ps_cm_isAbsoluteAltitudeAvailable, pt_is_bypass_enabled(), NO)

#undef PS_CM_AVAIL_HOOK
#undef PS_CM_CALL_ORIG_0

static id ps_make_virtual_pedometer_data(NSDate *startDate, NSDate *endDate, NSInteger steps) {
    Class dataCls = objc_getClass("CMPedometerData");
    if (dataCls == Nil) {
        return nil;
    }
    id instance = [[dataCls alloc] init];
    if (instance != nil) {
        PSVirtualPedometerPayload *p = [[PSVirtualPedometerPayload alloc] init];
        p->_startDate = startDate ?: [NSDate date];
        p->_endDate = endDate ?: [NSDate date];
        p->_numberOfSteps = @(steps > 0 ? steps : 0);
        p->_distance = @((double)(steps > 0 ? steps : 0) * 0.72);
        p->_floorsAscended = @(0);
        p->_floorsDescended = @(0);
        p->_currentPace = @(0.0);
        p->_currentCadence = @(0.0);
        p->_averageActivePace = @(0.0);
        objc_setAssociatedObject(instance, &kPSPedometerPayloadKey, p, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return instance;
}

- (void) pm_ps_cm_ped_queryPedometerDataFromDate:(NSDate *)start
                                         toDate:(NSDate *)end
                                    withHandler:(CMPedometerHandler)handler {
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        if (handler != nil) {
            NSDate *effStart = start ?: [NSDate date];
            NSDate *effEnd = end ?: [NSDate date];
            CMPedometerData *sample = ps_make_virtual_pedometer_data(effStart, effEnd, 0);
            CMPedometerHandler userHandler = [handler copy];
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
                userHandler(sample, nil);
            });
        }
        return;
    }
    [self pm_ps_cm_ped_queryPedometerDataFromDate:start toDate:end withHandler:handler];
}

- (void) pm_ps_cm_ped_startPedometerUpdatesFromDate:(NSDate *)start withHandler:(CMPedometerHandler)handler {
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        PSVirtualPedometerState *st = ps_pedometer_state(self, YES);
        if (st != nil) {
            @synchronized (st) {
                st.active = YES;
                st.startDate = start ?: [NSDate date];
                uint64_t gen = ++st.generation;
                if (st.timer != nil) {
                    dispatch_source_cancel(st.timer);
                    st.timer = nil;
                }
                if (handler != nil) {
                    CMPedometerHandler userHandler = [handler copy];
                    NSDate *effStart = st.startDate;
                    dispatch_source_t timer = ps_create_suspended_motion_timer(self, 2.0, nil, ^(id strongPed) {
                        PSVirtualPedometerState *cur = ps_pedometer_state(strongPed, NO);
                        BOOL emit = NO;
                        if (cur != nil) {
                            @synchronized (cur) {
                                emit = (cur.active && cur.generation == gen);
                            }
                        }
                        if (emit) {
                            CMPedometerData *sample = ps_make_virtual_pedometer_data(effStart, [NSDate date], 0);
                            if (sample != nil) {
                                userHandler(sample, nil);
                            }
                        }
                    });
                    if (timer != nil) {
                        st.timer = timer;
                        dispatch_resume(timer);
                    }
                    CMPedometerData *initial = ps_make_virtual_pedometer_data(effStart, [NSDate date], 0);
                    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
                        userHandler(initial, nil);
                    });
                }
            }
        }
        return;
    }
    [self pm_ps_cm_ped_startPedometerUpdatesFromDate:start withHandler:handler];
}

- (void) pm_ps_cm_ped_stopPedometerUpdates {
    PSVirtualPedometerState *st = ps_pedometer_state(self, NO);
    if (st != nil) {
        @synchronized (st) {
            st.active = NO;
            st.generation++;
            if (st.timer != nil) {
                dispatch_source_cancel(st.timer);
                st.timer = nil;
            }
        }
    }
    [self pm_ps_cm_ped_stopPedometerUpdates];
}

static CMAttitudeReferenceFrame ps_cm_default_reference_frames_mask(void) {
    return (CMAttitudeReferenceFrame)(CMAttitudeReferenceFrameXArbitraryZVertical |
                                      CMAttitudeReferenceFrameXArbitraryCorrectedZVertical |
                                      CMAttitudeReferenceFrameXMagneticNorthZVertical |
                                      CMAttitudeReferenceFrameXTrueNorthZVertical);
}

static CMAttitudeReferenceFrame ps_cm_fallback_availableAttitudeReferenceFrames(id self __unused, SEL _cmd __unused) {
    if (pt_is_bypass_enabled() && !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return ps_cm_default_reference_frames_mask();
    }
    return 0;
}

+ (CMAttitudeReferenceFrame) pm_ps_cm_availableAttitudeReferenceFrames {
    CMAttitudeReferenceFrame orig = [self pm_ps_cm_availableAttitudeReferenceFrames];
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)) &&
        orig == 0) {
        return ps_cm_default_reference_frames_mask();
    }
    return orig;
}

static CMAttitudeReferenceFrame ps_cm_fallback_attitudeReferenceFrame(id self, SEL _cmd __unused) {
    if (pt_is_bypass_enabled() && !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        PSVirtualMotionState *st = ps_motion_state(self, NO);
        if (st != nil) {
            @synchronized (st) {
                PSVirtualMotionChannel *dm = [st channel:PS_CM_CH_DM];
                if (dm->_active && st.dmReferenceFrame != 0) {
                    return st.dmReferenceFrame;
                }
            }
        }
        return CMAttitudeReferenceFrameXArbitraryZVertical;
    }
    return 0;
}

- (CMAttitudeReferenceFrame) pm_ps_cm_attitudeReferenceFrame {
    if (pt_is_bypass_enabled() && !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        PSVirtualMotionState *st = ps_motion_state(self, NO);
        if (st != nil) {
            @synchronized (st) {
                PSVirtualMotionChannel *dm = [st channel:PS_CM_CH_DM];
                if (dm->_active && st.dmReferenceFrame != 0) {
                    return st.dmReferenceFrame;
                }
            }
        }
        CMAttitudeReferenceFrame orig = [self pm_ps_cm_attitudeReferenceFrame];
        return (orig != 0) ? orig : CMAttitudeReferenceFrameXArbitraryZVertical;
    }
    return [self pm_ps_cm_attitudeReferenceFrame];
}

- (NSTimeInterval) pm_ps_cm_magnetometerUpdateInterval {
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return ps_effective_mag_update_interval(self);
    }
    return [self pm_ps_cm_magnetometerUpdateInterval];
}

- (void) pm_ps_cm_setMagnetometerUpdateInterval:(NSTimeInterval)interval {
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        double effective = (isfinite(interval) && interval > 0.01) ? interval : 0.01;
        PSVirtualMotionState *st = ps_motion_state(self, YES);
        if (st != nil) {
            @synchronized (st) {
                double prev = st.hasExplicitMagUpdateInterval ? st.explicitMagUpdateInterval : 0.01;
                BOOL changed = (!st.hasExplicitMagUpdateInterval || fabs(prev - effective) > 1e-9);
                st.hasExplicitMagUpdateInterval = YES;
                st.explicitMagUpdateInterval = effective;
                PSVirtualMotionChannel *magCh = [st channel:PS_CM_CH_MAG];
                if (changed && magCh->_active && magCh->_timer != nil) {
                    uint64_t ns = (uint64_t)(effective * (double)NSEC_PER_SEC);
                    dispatch_source_set_timer(magCh->_timer,
                                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)ns),
                                              ns,
                                              ns / 5ULL);
                }
            }
        }
    }
    [self pm_ps_cm_setMagnetometerUpdateInterval:interval];
}

#define PS_CM_IS_ACTIVE_HOOK(methodName, ch) \
- (BOOL) methodName { \
    const void *caller = __builtin_return_address(0); \
    return ps_cm_channel_is_active(self, [self methodName], (ch), caller); \
}

PS_CM_IS_ACTIVE_HOOK(pm_ps_cm_isAccelerometerActive, PS_CM_CH_ACCEL)
PS_CM_IS_ACTIVE_HOOK(pm_ps_cm_isGyroActive, PS_CM_CH_GYRO)
PS_CM_IS_ACTIVE_HOOK(pm_ps_cm_isMagnetometerActive, PS_CM_CH_MAG)
PS_CM_IS_ACTIVE_HOOK(pm_ps_cm_isDeviceMotionActive, PS_CM_CH_DM)
#undef PS_CM_IS_ACTIVE_HOOK

- (CMAccelerometerData *) pm_ps_cm_accelerometerData {
    const void *caller = __builtin_return_address(0);
    return ps_cm_pull_channel_sample(self, [self pm_ps_cm_accelerometerData], PS_CM_CH_ACCEL, "CMAccelerometerData", NO, YES, caller);
}

- (CMGyroData *) pm_ps_cm_gyroData {
    const void *caller = __builtin_return_address(0);
    return ps_cm_pull_channel_sample(self, [self pm_ps_cm_gyroData], PS_CM_CH_GYRO, "CMGyroData", NO, YES, caller);
}

- (CMMagnetometerData *) pm_ps_cm_magnetometerData {
    const void *caller = __builtin_return_address(0);
    return ps_cm_pull_channel_sample(self, [self pm_ps_cm_magnetometerData], PS_CM_CH_MAG, "CMMagnetometerData", NO, YES, caller);
}

- (CMDeviceMotion *) pm_ps_cm_deviceMotion {
    const void *caller = __builtin_return_address(0);
    return ps_cm_pull_channel_sample(self, [self pm_ps_cm_deviceMotion], PS_CM_CH_DM, "CMDeviceMotion", YES, NO, caller);
}

- (void) pm_ps_cm_startAccelerometerUpdates {
    ps_cm_start_channel_pull(self, PS_CM_CH_ACCEL, [self pm_ps_cm_isAccelerometerAvailable], NO, 0, __builtin_return_address(0));
    [self pm_ps_cm_startAccelerometerUpdates];
}

- (void) pm_ps_cm_startAccelerometerUpdatesToQueue:(NSOperationQueue *)queue withHandler:(CMAccelerometerHandler)handler {
    if (ps_cm_start_channel_push(self, PS_CM_CH_ACCEL, [self pm_ps_cm_isAccelerometerAvailable], NO, 0,
                                 ((CMMotionManager *)self).accelerometerUpdateInterval,
                                 "CMAccelerometerData", queue, handler, __builtin_return_address(0))) {
        return;
    }
    if (handler != nil && pt_is_bypass_enabled()) {
        CMAccelerometerHandler userHandler = [handler copy];
        [self pm_ps_cm_startAccelerometerUpdatesToQueue:queue withHandler:^(CMAccelerometerData *data, NSError *error) {
            ps_cm_observe_real_sample(data);
            userHandler(data, error);
        }];
        return;
    }
    [self pm_ps_cm_startAccelerometerUpdatesToQueue:queue withHandler:handler];
}

- (void) pm_ps_cm_stopAccelerometerUpdates {
    ps_cm_stop_channel(self, PS_CM_CH_ACCEL, NO);
    [self pm_ps_cm_stopAccelerometerUpdates];
}

- (void) pm_ps_cm_startGyroUpdates {
    ps_cm_start_channel_pull(self, PS_CM_CH_GYRO, [self pm_ps_cm_isGyroAvailable], NO, 0, __builtin_return_address(0));
    [self pm_ps_cm_startGyroUpdates];
}

- (void) pm_ps_cm_startGyroUpdatesToQueue:(NSOperationQueue *)queue withHandler:(CMGyroHandler)handler {
    if (ps_cm_start_channel_push(self, PS_CM_CH_GYRO, [self pm_ps_cm_isGyroAvailable], NO, 0,
                                 ((CMMotionManager *)self).gyroUpdateInterval,
                                 "CMGyroData", queue, handler, __builtin_return_address(0))) {
        return;
    }
    if (handler != nil && pt_is_bypass_enabled()) {
        CMGyroHandler userHandler = [handler copy];
        [self pm_ps_cm_startGyroUpdatesToQueue:queue withHandler:^(CMGyroData *data, NSError *error) {
            ps_cm_observe_real_sample(data);
            userHandler(data, error);
        }];
        return;
    }
    [self pm_ps_cm_startGyroUpdatesToQueue:queue withHandler:handler];
}

- (void) pm_ps_cm_stopGyroUpdates {
    ps_cm_stop_channel(self, PS_CM_CH_GYRO, NO);
    [self pm_ps_cm_stopGyroUpdates];
}

- (void) pm_ps_cm_startMagnetometerUpdates {
    ps_cm_start_channel_pull(self, PS_CM_CH_MAG, [self pm_ps_cm_isMagnetometerAvailable], NO, 0, __builtin_return_address(0));
    [self pm_ps_cm_startMagnetometerUpdates];
}

- (void) pm_ps_cm_startMagnetometerUpdatesToQueue:(NSOperationQueue *)queue withHandler:(CMMagnetometerHandler)handler {
    if (ps_cm_start_channel_push(self, PS_CM_CH_MAG, [self pm_ps_cm_isMagnetometerAvailable], NO, 0,
                                 0.01, "CMMagnetometerData", queue, handler, __builtin_return_address(0))) {
        return;
    }
    if (handler != nil && pt_is_bypass_enabled()) {
        CMMagnetometerHandler userHandler = [handler copy];
        [self pm_ps_cm_startMagnetometerUpdatesToQueue:queue withHandler:^(CMMagnetometerData *data, NSError *error) {
            ps_cm_observe_real_sample(data);
            userHandler(data, error);
        }];
        return;
    }
    [self pm_ps_cm_startMagnetometerUpdatesToQueue:queue withHandler:handler];
}

- (void) pm_ps_cm_stopMagnetometerUpdates {
    ps_cm_stop_channel(self, PS_CM_CH_MAG, NO);
    [self pm_ps_cm_stopMagnetometerUpdates];
}

- (void) pm_ps_cm_startDeviceMotionUpdates {
    ps_cm_start_channel_pull(self, PS_CM_CH_DM, [self pm_ps_cm_isDeviceMotionAvailable], YES,
                             CMAttitudeReferenceFrameXArbitraryZVertical, __builtin_return_address(0));
    [self pm_ps_cm_startDeviceMotionUpdates];
}

- (void) pm_ps_cm_startDeviceMotionUpdatesUsingReferenceFrame:(CMAttitudeReferenceFrame)frame {
    ps_cm_start_channel_pull(self, PS_CM_CH_DM, [self pm_ps_cm_isDeviceMotionAvailable], YES,
                             frame, __builtin_return_address(0));
    [self pm_ps_cm_startDeviceMotionUpdatesUsingReferenceFrame:frame];
}

- (void) pm_ps_cm_startDeviceMotionUpdatesToQueue:(NSOperationQueue *)queue withHandler:(CMDeviceMotionHandler)handler {
    CMAttitudeReferenceFrame effectiveFrame = CMAttitudeReferenceFrameXArbitraryZVertical;
    if (ps_cm_start_channel_push(self, PS_CM_CH_DM, [self pm_ps_cm_isDeviceMotionAvailable], YES, effectiveFrame,
                                 ((CMMotionManager *)self).deviceMotionUpdateInterval,
                                 "CMDeviceMotion", queue, handler, __builtin_return_address(0))) {
        return;
    }
    if (handler != nil && pt_is_bypass_enabled()) {
        CMDeviceMotionHandler userHandler = [handler copy];
        [self pm_ps_cm_startDeviceMotionUpdatesToQueue:queue withHandler:^(CMDeviceMotion *motion, NSError *error) {
            ps_cm_observe_real_sample(motion);
            if (motion != nil) {
                objc_setAssociatedObject(motion, &kPSMotionSampleRefFrameKey, @(effectiveFrame), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            userHandler(motion, error);
        }];
        return;
    }
    [self pm_ps_cm_startDeviceMotionUpdatesToQueue:queue withHandler:handler];
}

- (void) pm_ps_cm_startDeviceMotionUpdatesUsingReferenceFrame:(CMAttitudeReferenceFrame)frame
                                                      toQueue:(NSOperationQueue *)queue
                                                  withHandler:(CMDeviceMotionHandler)handler {
    CMAttitudeReferenceFrame effectiveFrame = (frame != 0) ? frame : CMAttitudeReferenceFrameXArbitraryZVertical;
    if (ps_cm_start_channel_push(self, PS_CM_CH_DM, [self pm_ps_cm_isDeviceMotionAvailable], YES, effectiveFrame,
                                 ((CMMotionManager *)self).deviceMotionUpdateInterval,
                                 "CMDeviceMotion", queue, handler, __builtin_return_address(0))) {
        return;
    }
    if (handler != nil && pt_is_bypass_enabled()) {
        CMDeviceMotionHandler userHandler = [handler copy];
        [self pm_ps_cm_startDeviceMotionUpdatesUsingReferenceFrame:frame toQueue:queue withHandler:^(CMDeviceMotion *motion, NSError *error) {
            ps_cm_observe_real_sample(motion);
            if (motion != nil) {
                objc_setAssociatedObject(motion, &kPSMotionSampleRefFrameKey, @(effectiveFrame), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            userHandler(motion, error);
        }];
        return;
    }
    [self pm_ps_cm_startDeviceMotionUpdatesUsingReferenceFrame:frame toQueue:queue withHandler:handler];
}

- (void) pm_ps_cm_stopDeviceMotionUpdates {
    ps_cm_stop_channel(self, PS_CM_CH_DM, YES);
    [self pm_ps_cm_stopDeviceMotionUpdates];
}

- (void) pm_ps_cm_startRelativeAltitudeUpdatesToQueue:(NSOperationQueue *)queue
                                          withHandler:(CMAltitudeHandler)handler {
    Class altCls = objc_getClass("CMAltimeter");
    BOOL origAvailable = (altCls != Nil)
        ? ((BOOL (*)(id, SEL))objc_msgSend)((id)altCls, @selector(pm_ps_cm_isRelativeAltitudeAvailable))
        : NO;
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)) &&
        !origAvailable) {
        PSVirtualAltimeterState *st = ps_altimeter_state(self, YES);
        if (st != nil) {
            @synchronized (st) {
                st.active = YES;
                st.emittedFirstSample = NO;
                uint64_t gen = ++st.generation;
                if (st.timer != nil) {
                    dispatch_source_cancel(st.timer);
                    st.timer = nil;
                }
                if (handler != nil) {
                    CMAltitudeHandler userHandler = [handler copy];
                    dispatch_source_t timer = ps_create_suspended_motion_timer(self, 1.0, queue, ^(id strongAlt) {
                        PSVirtualAltimeterState *curSt = ps_altimeter_state(strongAlt, NO);
                        BOOL shouldEmit = NO;
                        BOOL isFirst = NO;
                        if (curSt != nil) {
                            @synchronized (curSt) {
                                if (curSt.active && curSt.generation == gen) {
                                    shouldEmit = YES;
                                    isFirst = !curSt.emittedFirstSample;
                                    curSt.emittedFirstSample = YES;
                                }
                            }
                        }
                        if (shouldEmit) {
                            CMAltitudeData *sample = ps_make_virtual_altitude_sample(isFirst);
                            if (sample != nil) {
                                userHandler(sample, nil);
                            }
                        }
                    });
                    if (timer != nil) {
                        st.timer = timer;
                        dispatch_resume(timer);
                    }
                }
            }
        }
        return;
    }
    if (handler != nil && pt_is_bypass_enabled()) {
        CMAltitudeHandler userHandler = [handler copy];
        [self pm_ps_cm_startRelativeAltitudeUpdatesToQueue:queue withHandler:^(CMAltitudeData *altitudeData, NSError *error) {
            ps_cm_observe_real_sample(altitudeData);
            userHandler(altitudeData, error);
        }];
        return;
    }
    [self pm_ps_cm_startRelativeAltitudeUpdatesToQueue:queue withHandler:handler];
}

- (void) pm_ps_cm_stopRelativeAltitudeUpdates {
    PSVirtualAltimeterState *st = ps_altimeter_state(self, NO);
    if (st != nil) {
        @synchronized (st) {
            st.active = NO;
            st.generation++;
            if (st.timer != nil) {
                dispatch_source_cancel(st.timer);
                st.timer = nil;
            }
        }
    }
    [self pm_ps_cm_stopRelativeAltitudeUpdates];
}

@end

__attribute__((visibility("hidden"))) void ps_install_coremotion_hooks_if_loaded(void) {
    static _Atomic bool s_cm_data_done = false;
    static _Atomic bool s_cm_mgr_done = false;
    if (!atomic_load_explicit(&s_cm_data_done, memory_order_acquire)) {
        Class logCls = objc_getClass("CMLogItem");
        Class accelCls = objc_getClass("CMAccelerometerData");
        Class gyroCls = objc_getClass("CMGyroData");
        Class magCls = objc_getClass("CMMagnetometerData");
        Class attCls = objc_getClass("CMAttitude");
        Class dmCls = objc_getClass("CMDeviceMotion");
        Class altDataCls = objc_getClass("CMAltitudeData");
        if (logCls != Nil || accelCls != Nil || gyroCls != Nil || magCls != Nil ||
            attCls != Nil || dmCls != Nil || altDataCls != Nil) {
            static dispatch_once_t cmDataOnce;
            dispatch_once(&cmDataOnce, ^{
                SEL contTsSel = NSSelectorFromString(@"continuousTimestamp");
                Class logHierarchy[] = { logCls, accelCls, gyroCls, magCls, dmCls, altDataCls };
                for (size_t i = 0; i < PS_ARRAY_COUNT(logHierarchy); i++) {
                    Class c = logHierarchy[i];
                    if (c == Nil) {
                        continue;
                    }
                    ps_swizzle_cm_sel_if_defined(&s_cm_orig_imps[PT_CM_SLOT_TIMESTAMP], c, @selector(timestamp), @selector(pm_ps_cm_sample_timestamp));
                    ps_swizzle_cm_sel_if_defined(&s_cm_orig_imps[PT_CM_SLOT_CONT_TS], c, contTsSel, @selector(pm_ps_cm_sample_continuousTimestamp));
                    ps_swizzle_cm_sel_if_defined(&s_cm_orig_imps[PT_CM_SLOT_COPY], c, @selector(copyWithZone:), @selector(pm_ps_cm_copyWithZone:));
                    ps_swizzle_cm_sel_if_defined(&s_cm_orig_imps[PT_CM_SLOT_ENCODE], c, @selector(encodeWithCoder:), @selector(pm_ps_cm_encodeWithCoder:));
                    if (c != logCls) {
                        ps_swizzle_cm_sel_if_defined(&s_cm_orig_imps[PT_CM_SLOT_DESC], c, @selector(description), @selector(pm_ps_cm_sample_description));
                        if (ps_class_defines_instance_method(c, @selector(isEqual:))) {
                            ps_swizzle_class_sel_storing_imp(&s_cm_swizzle_lock, &s_cm_orig_imps[PT_CM_SLOT_ISEQUAL], c,
                                                             @selector(isEqual:), @selector(pm_ps_cm_isEqual:));
                        } else {
                            Method origM = class_getInstanceMethod(c, @selector(isEqual:));
                            Method hookM = class_getInstanceMethod([PSSwizzleHooks class], @selector(pm_ps_cm_isEqual:));
                            if (origM != NULL && hookM != NULL) {
                                IMP origIMP = method_getImplementation(origM);
                                IMP hookIMP = method_getImplementation(hookM);
                                if (origIMP != NULL && hookIMP != NULL && origIMP != hookIMP) {
                                    os_unfair_lock_lock(&s_cm_swizzle_lock);
                                    if (s_cm_orig_imps[PT_CM_SLOT_ISEQUAL] == NULL) {
                                        s_cm_orig_imps[PT_CM_SLOT_ISEQUAL] = CFDictionaryCreateMutable(kCFAllocatorDefault, 0, NULL, NULL);
                                    }
                                    if (s_cm_orig_imps[PT_CM_SLOT_ISEQUAL] != NULL &&
                                        !CFDictionaryContainsKey(s_cm_orig_imps[PT_CM_SLOT_ISEQUAL], (__bridge const void *)c)) {
                                        CFDictionarySetValue(s_cm_orig_imps[PT_CM_SLOT_ISEQUAL], (__bridge const void *)c, (const void *)origIMP);
                                        class_addMethod(c, @selector(isEqual:), hookIMP, method_getTypeEncoding(origM));
                                    }
                                    os_unfair_lock_unlock(&s_cm_swizzle_lock);
                                    pt_register_swizzled_imp((const void *)hookIMP, (const void *)origIMP);
                                }
                            }
                        }
                    }
                }
                static const struct {
                    const char *clsName;
                    pt_cm_imp_slot_t slot;
                    const char *origSel;
                    const char *hookSel;
                } kDataSpecs[] = {
                    { "CMAccelerometerData", PT_CM_SLOT_ACCEL, "acceleration", "pm_ps_cm_sample_acceleration" },
                    { "CMGyroData", PT_CM_SLOT_ROT, "rotationRate", "pm_ps_cm_sample_rotationRate" },
                    { "CMMagnetometerData", PT_CM_SLOT_MAG, "magneticField", "pm_ps_cm_sample_magneticField" },
                    { "CMAttitude", PT_CM_SLOT_COPY, "copyWithZone:", "pm_ps_cm_copyWithZone:" },
                    { "CMAttitude", PT_CM_SLOT_ENCODE, "encodeWithCoder:", "pm_ps_cm_encodeWithCoder:" },
                    { "CMAttitude", PT_CM_SLOT_DESC, "description", "pm_ps_cm_sample_description" },
                    { "CMAttitude", PT_CM_SLOT_ISEQUAL, "isEqual:", "pm_ps_cm_isEqual:" },
                    { "CMAttitude", PT_CM_SLOT_ATT_ROLL, "roll", "pm_ps_cm_attitude_roll" },
                    { "CMAttitude", PT_CM_SLOT_ATT_PITCH, "pitch", "pm_ps_cm_attitude_pitch" },
                    { "CMAttitude", PT_CM_SLOT_ATT_YAW, "yaw", "pm_ps_cm_attitude_yaw" },
                    { "CMAttitude", PT_CM_SLOT_ATT_QUAT, "quaternion", "pm_ps_cm_attitude_quaternion" },
                    { "CMAttitude", PT_CM_SLOT_ATT_MAT, "rotationMatrix", "pm_ps_cm_attitude_rotationMatrix" },
                    { "CMAttitude", PT_CM_SLOT_ATT_MUL, "multiplyByInverseOfAttitude:", "pm_ps_cm_attitude_multiplyByInverseOfAttitude:" },
                    { "CMDeviceMotion", PT_CM_SLOT_ISEQUAL, "isEqual:", "pm_ps_cm_isEqual:" },
                    { "CMDeviceMotion", PT_CM_SLOT_DM_ATTITUDE, "attitude", "pm_ps_cm_dm_attitude" },
                    { "CMDeviceMotion", PT_CM_SLOT_DM_GRAVITY, "gravity", "pm_ps_cm_dm_gravity" },
                    { "CMDeviceMotion", PT_CM_SLOT_DM_USER_ACCEL, "userAcceleration", "pm_ps_cm_dm_userAcceleration" },
                    { "CMDeviceMotion", PT_CM_SLOT_ROT, "rotationRate", "pm_ps_cm_sample_rotationRate" },
                    { "CMDeviceMotion", PT_CM_SLOT_DM_MAG, "magneticField", "pm_ps_cm_dm_magneticField" },
                    { "CMDeviceMotion", PT_CM_SLOT_DM_HEADING, "heading", "pm_ps_cm_dm_heading" },
                    { "CMDeviceMotion", PT_CM_SLOT_DM_HEADING_ACC, "headingAccuracy", "pm_ps_cm_dm_headingAccuracy" },
                    { "CMDeviceMotion", PT_CM_SLOT_DM_SENSOR_LOC, "sensorLocation", "pm_ps_cm_dm_sensorLocation" },
                    { "CMDeviceMotion", PT_CM_SLOT_DM_IS_INIT, "isInitialized", "pm_ps_cm_dm_isInitialized" },
                    { "CMAltitudeData", PT_CM_SLOT_ALT_REL, "relativeAltitude", "pm_ps_cm_alt_relativeAltitude" },
                    { "CMAltitudeData", PT_CM_SLOT_ALT_PRESS, "pressure", "pm_ps_cm_alt_pressure" },
                    { "CMPedometerData", PT_CM_SLOT_PED_START_DATE, "startDate", "pm_ps_cm_ped_data_startDate" },
                    { "CMPedometerData", PT_CM_SLOT_PED_END_DATE, "endDate", "pm_ps_cm_ped_data_endDate" },
                    { "CMPedometerData", PT_CM_SLOT_PED_STEPS, "numberOfSteps", "pm_ps_cm_ped_data_numberOfSteps" },
                    { "CMPedometerData", PT_CM_SLOT_PED_DIST, "distance", "pm_ps_cm_ped_data_distance" },
                    { "CMPedometerData", PT_CM_SLOT_PED_FLOORS_ASC, "floorsAscended", "pm_ps_cm_ped_data_floorsAscended" },
                    { "CMPedometerData", PT_CM_SLOT_PED_FLOORS_DESC, "floorsDescended", "pm_ps_cm_ped_data_floorsDescended" },
                    { "CMPedometerData", PT_CM_SLOT_PED_CUR_PACE, "currentPace", "pm_ps_cm_ped_data_currentPace" },
                    { "CMPedometerData", PT_CM_SLOT_PED_CUR_CADENCE, "currentCadence", "pm_ps_cm_ped_data_currentCadence" },
                    { "CMPedometerData", PT_CM_SLOT_PED_AVG_PACE, "averageActivePace", "pm_ps_cm_ped_data_averageActivePace" },
                };
                for (size_t i = 0; i < PS_ARRAY_COUNT(kDataSpecs); i++) {
                    Class cls = objc_getClass(kDataSpecs[i].clsName);
                    if (cls != Nil) {
                        ps_swizzle_cm_sel_if_defined(&s_cm_orig_imps[kDataSpecs[i].slot], cls,
                                                     sel_registerName(kDataSpecs[i].origSel),
                                                     sel_registerName(kDataSpecs[i].hookSel));
                    }
                }
                atomic_store_explicit(&s_cm_data_done, true, memory_order_release);
            });
        }
    }
    if (!atomic_load_explicit(&s_cm_mgr_done, memory_order_acquire)) {
        Class cmCls = objc_getClass("CMMotionManager");
        if (cmCls != Nil) {
            static dispatch_once_t cmOnce;
            dispatch_once(&cmOnce, ^{
                char frameTypes[32];
                snprintf(frameTypes, sizeof(frameTypes), "%s@:", @encode(CMAttitudeReferenceFrame));
                SEL availFramesSel = sel_registerName("availableAttitudeReferenceFrames");
                Method refMethod = class_getInstanceMethod(cmCls, @selector(isDeviceMotionAvailable));
                IMP refOrigImp = (refMethod != NULL) ? method_getImplementation(refMethod) : NULL;
                if (class_getClassMethod(cmCls, availFramesSel) != NULL) {
                    ps_swizzle_class_method(cmCls, availFramesSel, @selector(pm_ps_cm_availableAttitudeReferenceFrames));
                } else {
                    Class metaCls = object_getClass(cmCls);
                    if (metaCls != Nil &&
                        class_addMethod(metaCls, availFramesSel, (IMP)ps_cm_fallback_availableAttitudeReferenceFrames, frameTypes) &&
                        refOrigImp != NULL) {
                        pt_register_swizzled_imp((const void *)ps_cm_fallback_availableAttitudeReferenceFrames, (const void *)refOrigImp);
                    }
                }
                SEL attFrameSel = sel_registerName("attitudeReferenceFrame");
                if (class_getInstanceMethod(cmCls, attFrameSel) != NULL) {
                    ps_swizzle_instance_method(cmCls, attFrameSel, @selector(pm_ps_cm_attitudeReferenceFrame));
                } else if (class_addMethod(cmCls, attFrameSel, (IMP)ps_cm_fallback_attitudeReferenceFrame, frameTypes) &&
                           refOrigImp != NULL) {
                    pt_register_swizzled_imp((const void *)ps_cm_fallback_attitudeReferenceFrame, (const void *)refOrigImp);
                }
                static const struct { const char *orig; const char *hook; } kMgrInstHooks[] = {
                    { "isAccelerometerAvailable", "pm_ps_cm_isAccelerometerAvailable" },
                    { "isGyroAvailable", "pm_ps_cm_isGyroAvailable" },
                    { "isMagnetometerAvailable", "pm_ps_cm_isMagnetometerAvailable" },
                    { "isDeviceMotionAvailable", "pm_ps_cm_isDeviceMotionAvailable" },
                    { "isAccelerometerActive", "pm_ps_cm_isAccelerometerActive" },
                    { "isGyroActive", "pm_ps_cm_isGyroActive" },
                    { "isMagnetometerActive", "pm_ps_cm_isMagnetometerActive" },
                    { "isDeviceMotionActive", "pm_ps_cm_isDeviceMotionActive" },
                    { "magnetometerUpdateInterval", "pm_ps_cm_magnetometerUpdateInterval" },
                    { "setMagnetometerUpdateInterval:", "pm_ps_cm_setMagnetometerUpdateInterval:" },
                    { "accelerometerData", "pm_ps_cm_accelerometerData" },
                    { "gyroData", "pm_ps_cm_gyroData" },
                    { "magnetometerData", "pm_ps_cm_magnetometerData" },
                    { "deviceMotion", "pm_ps_cm_deviceMotion" },
                    { "startAccelerometerUpdates", "pm_ps_cm_startAccelerometerUpdates" },
                    { "startAccelerometerUpdatesToQueue:withHandler:", "pm_ps_cm_startAccelerometerUpdatesToQueue:withHandler:" },
                    { "stopAccelerometerUpdates", "pm_ps_cm_stopAccelerometerUpdates" },
                    { "startGyroUpdates", "pm_ps_cm_startGyroUpdates" },
                    { "startGyroUpdatesToQueue:withHandler:", "pm_ps_cm_startGyroUpdatesToQueue:withHandler:" },
                    { "stopGyroUpdates", "pm_ps_cm_stopGyroUpdates" },
                    { "startMagnetometerUpdates", "pm_ps_cm_startMagnetometerUpdates" },
                    { "startMagnetometerUpdatesToQueue:withHandler:", "pm_ps_cm_startMagnetometerUpdatesToQueue:withHandler:" },
                    { "stopMagnetometerUpdates", "pm_ps_cm_stopMagnetometerUpdates" },
                    { "startDeviceMotionUpdates", "pm_ps_cm_startDeviceMotionUpdates" },
                    { "startDeviceMotionUpdatesUsingReferenceFrame:", "pm_ps_cm_startDeviceMotionUpdatesUsingReferenceFrame:" },
                    { "startDeviceMotionUpdatesToQueue:withHandler:", "pm_ps_cm_startDeviceMotionUpdatesToQueue:withHandler:" },
                    { "startDeviceMotionUpdatesUsingReferenceFrame:toQueue:withHandler:", "pm_ps_cm_startDeviceMotionUpdatesUsingReferenceFrame:toQueue:withHandler:" },
                    { "stopDeviceMotionUpdates", "pm_ps_cm_stopDeviceMotionUpdates" },
                };
                for (size_t i = 0; i < PS_ARRAY_COUNT(kMgrInstHooks); i++) {
                    ps_swizzle_instance_method(cmCls, sel_registerName(kMgrInstHooks[i].orig), sel_registerName(kMgrInstHooks[i].hook));
                }
                atomic_store_explicit(&s_cm_mgr_done, true, memory_order_release);
            });
        }
    }
    static const ps_dynamic_hook_spec_t kAltSpecs[] = {
        PS_HOOK_SPEC_CLS("isRelativeAltitudeAvailable", "pm_ps_cm_isRelativeAltitudeAvailable"),
        PS_HOOK_SPEC_CLS("isAbsoluteAltitudeAvailable", "pm_ps_cm_isAbsoluteAltitudeAvailable"),
        PS_HOOK_SPEC_INST("startRelativeAltitudeUpdatesToQueue:withHandler:", "pm_ps_cm_startRelativeAltitudeUpdatesToQueue:withHandler:"),
        PS_HOOK_SPEC_INST("stopRelativeAltitudeUpdates", "pm_ps_cm_stopRelativeAltitudeUpdates"),
    };
    static const ps_dynamic_hook_spec_t kPedSpecs[] = {
        PS_HOOK_SPEC_CLS("isStepCountingAvailable", "pm_ps_cm_ped_isStepCountingAvailable"),
        PS_HOOK_SPEC_CLS("isDistanceAvailable", "pm_ps_cm_ped_isDistanceAvailable"),
        PS_HOOK_SPEC_CLS("isFloorCountingAvailable", "pm_ps_cm_ped_isFloorCountingAvailable"),
        PS_HOOK_SPEC_CLS("isPaceAvailable", "pm_ps_cm_ped_isPaceAvailable"),
        PS_HOOK_SPEC_CLS("isCadenceAvailable", "pm_ps_cm_ped_isCadenceAvailable"),
        PS_HOOK_SPEC_CLS("isPedometerEventTrackingAvailable", "pm_ps_cm_ped_isPedometerEventTrackingAvailable"),
        PS_HOOK_SPEC_CLS("authorizationStatus", "pm_ps_cm_ped_authorizationStatus"),
        PS_HOOK_SPEC_INST("queryPedometerDataFromDate:toDate:withHandler:", "pm_ps_cm_ped_queryPedometerDataFromDate:toDate:withHandler:"),
        PS_HOOK_SPEC_INST("startPedometerUpdatesFromDate:withHandler:", "pm_ps_cm_ped_startPedometerUpdatesFromDate:withHandler:"),
        PS_HOOK_SPEC_INST("stopPedometerUpdates", "pm_ps_cm_ped_stopPedometerUpdates"),
    };
    static const ps_dynamic_hook_spec_t kActSpecs[] = {
        PS_HOOK_SPEC_CLS("isActivityAvailable", "pm_ps_cm_activity_isActivityAvailable"),
    };
    static ps_dynamic_hook_group_t s_extraGroups[] = {
        PS_HOOK_GROUP("CMAltimeter", kAltSpecs),
        PS_HOOK_GROUP("CMPedometer", kPedSpecs),
        PS_HOOK_GROUP("CMMotionActivityManager", kActSpecs),
    };
    ps_install_dynamic_hook_groups(s_extraGroups, PS_ARRAY_COUNT(s_extraGroups));
}
