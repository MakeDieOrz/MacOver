//
//  PTVirtualCameraFeed.m
//  PlayTools
//
//  Virtual AVFoundation camera frame, preview, photo, and QR/barcode metadata feeder.
//  Dynamically resolves AVFoundation / CoreVideo / CoreMedia / CoreImage symbols
//  so PlayTools retains zero extra hard-linked frameworks.
//

#import "PSInternal.h"
#include <math.h>
#include <sys/stat.h>
#if defined(__ARM_NEON) || defined(__aarch64__)
#include <arm_neon.h>
#endif

#define kPTPixelFormatBGRA 0x42475241U /* 'BGRA' */
#define kPTPixelFormat420f 0x34323066U /* '420f' */
#define kPTPixelFormat420v 0x34323076U /* '420v' */

typedef struct {
    int32_t width;
    int32_t height;
} pt_cm_dims_t;

typedef struct {
    int64_t value;
    int32_t timescale;
    uint32_t flags;
    int64_t epoch;
} pt_cm_time_t;

typedef struct {
    pt_cm_time_t duration;
    pt_cm_time_t presentationTimeStamp;
    pt_cm_time_t decodeTimeStamp;
} pt_cm_timing_info_t;

typedef struct {
    BOOL enabled;
    NSInteger fps;
    NSInteger rotation;
    BOOL mirror;
    NSInteger positionScope; // 0 = both, 1 = back, 2 = front
    NSInteger sourceType;    // 0 = image, 1 = qrText, 2 = video
    NSInteger mediaRevision;
    NSString *detectedQRPayload;
    NSString *detectedBarcodeType;
    uint64_t generation;
} pt_vcam_config_data_t;

// Dynamic CoreVideo / CoreMedia function table
typedef int32_t (*pt_cv_pb_create_fn)(CFAllocatorRef, size_t, size_t, uint32_t, CFDictionaryRef, void **);
typedef int32_t (*pt_cv_pb_lock_fn)(void *, uint64_t);
typedef int32_t (*pt_cv_pb_unlock_fn)(void *, uint64_t);
typedef void *(*pt_cv_pb_base_fn)(void *);
typedef size_t (*pt_cv_pb_bpr_fn)(void *);
typedef void *(*pt_cv_pb_plane_base_fn)(void *, size_t);
typedef size_t (*pt_cv_pb_plane_bpr_fn)(void *, size_t);
typedef size_t (*pt_cv_pb_dim_fn)(void *);
typedef void (*pt_cv_pb_rel_fn)(void *);
typedef void *(*pt_cv_pb_ret_fn)(void *);
typedef int32_t (*pt_cm_fmt_create_fn)(CFAllocatorRef, void *, void **);
typedef int32_t (*pt_cm_sb_create_fn)(CFAllocatorRef, void *, void *,
                                      const pt_cm_timing_info_t *, void **);
typedef int32_t (*pt_cm_sb_invalidate_fn)(void *);
typedef void *(*pt_cm_sb_imgbuf_fn)(void *);
typedef int32_t (*pt_cv_pb_pool_create_fn)(CFAllocatorRef, CFDictionaryRef, CFDictionaryRef, void **);
typedef int32_t (*pt_cv_pb_pool_create_pb_fn)(CFAllocatorRef, void *, void **);
typedef void (*pt_cv_pb_pool_rel_fn)(void *);
typedef void *(*pt_cm_clock_host_fn)(void);
typedef pt_cm_time_t (*pt_cm_clock_time_fn)(void *);

typedef struct {
    BOOL resolved;
    pt_cv_pb_create_fn pbCreate;
    pt_cv_pb_lock_fn pbLock;
    pt_cv_pb_unlock_fn pbUnlock;
    pt_cv_pb_base_fn pbBase;
    pt_cv_pb_bpr_fn pbBPR;
    pt_cv_pb_plane_base_fn pbPlaneBase;
    pt_cv_pb_plane_bpr_fn pbPlaneBPR;
    pt_cv_pb_dim_fn pbWidth;
    pt_cv_pb_dim_fn pbHeight;
    pt_cv_pb_rel_fn pbRelease;
    pt_cv_pb_ret_fn pbRetain;
    pt_cm_fmt_create_fn fmtCreate;
    pt_cm_sb_create_fn sbCreate;
    pt_cm_sb_invalidate_fn sbInvalidate;
    pt_cm_sb_imgbuf_fn sbImageBuffer;
    pt_cv_pb_pool_create_fn poolCreate;
    pt_cv_pb_pool_create_pb_fn poolCreatePB;
    pt_cv_pb_pool_rel_fn poolRelease;
    pt_cm_clock_host_fn clockGetHost;
    pt_cm_clock_time_fn clockGetTime;
} pt_cm_cv_api_t;

static pt_cm_cv_api_t s_cm_cv_api;

static void ps_vcam_ensure_cm_cv_api(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        const struct {
            void **slot;
            const char *name;
        } kSyms[] = {
            { (void **)&s_cm_cv_api.pbCreate, "CVPixelBufferCreate" },
            { (void **)&s_cm_cv_api.pbLock, "CVPixelBufferLockBaseAddress" },
            { (void **)&s_cm_cv_api.pbUnlock, "CVPixelBufferUnlockBaseAddress" },
            { (void **)&s_cm_cv_api.pbBase, "CVPixelBufferGetBaseAddress" },
            { (void **)&s_cm_cv_api.pbBPR, "CVPixelBufferGetBytesPerRow" },
            { (void **)&s_cm_cv_api.pbPlaneBase, "CVPixelBufferGetBaseAddressOfPlane" },
            { (void **)&s_cm_cv_api.pbPlaneBPR, "CVPixelBufferGetBytesPerRowOfPlane" },
            { (void **)&s_cm_cv_api.pbWidth, "CVPixelBufferGetWidth" },
            { (void **)&s_cm_cv_api.pbHeight, "CVPixelBufferGetHeight" },
            { (void **)&s_cm_cv_api.pbRelease, "CVPixelBufferRelease" },
            { (void **)&s_cm_cv_api.pbRetain, "CVPixelBufferRetain" },
            { (void **)&s_cm_cv_api.fmtCreate, "CMVideoFormatDescriptionCreateForImageBuffer" },
            { (void **)&s_cm_cv_api.sbCreate, "CMSampleBufferCreateReadyWithImageBuffer" },
            { (void **)&s_cm_cv_api.sbInvalidate, "CMSampleBufferInvalidate" },
            { (void **)&s_cm_cv_api.sbImageBuffer, "CMSampleBufferGetImageBuffer" },
            { (void **)&s_cm_cv_api.poolCreate, "CVPixelBufferPoolCreate" },
            { (void **)&s_cm_cv_api.poolCreatePB, "CVPixelBufferPoolCreatePixelBuffer" },
            { (void **)&s_cm_cv_api.poolRelease, "CVPixelBufferPoolRelease" },
            { (void **)&s_cm_cv_api.clockGetHost, "CMClockGetHostTimeClock" },
            { (void **)&s_cm_cv_api.clockGetTime, "CMClockGetTime" },
        };
        for (size_t i = 0; i < sizeof(kSyms) / sizeof(kSyms[0]); i++) {
            *kSyms[i].slot = dlsym(RTLD_DEFAULT, kSyms[i].name);
        }
        s_cm_cv_api.resolved = (s_cm_cv_api.pbCreate != NULL &&
                                s_cm_cv_api.pbLock != NULL &&
                                s_cm_cv_api.pbUnlock != NULL &&
                                s_cm_cv_api.pbRelease != NULL &&
                                s_cm_cv_api.fmtCreate != NULL &&
                                s_cm_cv_api.sbCreate != NULL);
    });
}

// Config reader (with stat() mtime cache, Safe Mode disabled)
static os_unfair_lock s_vcam_cfg_lock = OS_UNFAIR_LOCK_INIT;
static pt_vcam_config_data_t s_vcam_cfg = {
    .enabled = NO,
    .fps = 15,
    .rotation = 0,
    .mirror = NO,
    .positionScope = 0,
    .sourceType = 0,
    .mediaRevision = 0,
    .detectedQRPayload = nil,
    .detectedBarcodeType = nil,
    .generation = 0ULL
};
static ps_plist_mtime_state_t s_vcam_mtime = {0};

static pt_vcam_config_data_t ps_vcam_get_config(void) {
    if ([PTSafeMode isActive]) {
        pt_vcam_config_data_t empty = {0};
        return empty;
    }
    time_t now = time(NULL);
    os_unfair_lock_lock(&s_vcam_cfg_lock);
    pt_vcam_config_data_t cached = s_vcam_cfg;
    time_t lastCheck = s_vcam_mtime.lastCheck;
    os_unfair_lock_unlock(&s_vcam_cfg_lock);

    if (cached.generation > 0ULL && now == lastCheck) {
        return cached;
    }

    struct stat st = {0};
    BOOL exists = NO;
    NSDictionary *dict = nil;
    if (!ps_app_settings_plist_poll(&s_vcam_cfg_lock, &s_vcam_mtime, &s_vcam_cfg.generation, now, &st, &exists, &dict)) {
        os_unfair_lock_lock(&s_vcam_cfg_lock);
        cached = s_vcam_cfg;
        os_unfair_lock_unlock(&s_vcam_cfg_lock);
        return cached;
    }
    pt_vcam_config_data_t next = {0};
    next.fps = 15;
    next.detectedBarcodeType = @"org.iso.QRCode";
    if ([dict isKindOfClass:[NSDictionary class]]) {
        id en = dict[@"virtualCameraEnabled"];
        next.enabled = [en respondsToSelector:@selector(boolValue)] ? [en boolValue] : NO;
        id fpsVal = dict[@"virtualCameraFPS"];
        if ([fpsVal respondsToSelector:@selector(integerValue)]) {
            NSInteger rawFPS = [fpsVal integerValue];
            next.fps = (rawFPS < 5) ? 5 : ((rawFPS > 30) ? 30 : rawFPS);
        }
        id rotVal = dict[@"virtualCameraRotation"];
        if ([rotVal respondsToSelector:@selector(integerValue)]) {
            NSInteger rot = [rotVal integerValue] % 360;
            if (rot < 0) rot += 360;
            next.rotation = rot;
        }
        id mirVal = dict[@"virtualCameraMirror"];
        next.mirror = [mirVal respondsToSelector:@selector(boolValue)] ? [mirVal boolValue] : NO;
        id posVal = dict[@"virtualCameraPosition"];
        if ([posVal isKindOfClass:[NSString class]]) {
            NSString *p = [(NSString *)posVal lowercaseString];
            if ([p isEqualToString:@"back"]) next.positionScope = 1;
            else if ([p isEqualToString:@"front"]) next.positionScope = 2;
            else next.positionScope = 0;
        }
        id srcVal = dict[@"virtualCameraSourceType"];
        if ([srcVal isKindOfClass:[NSString class]]) {
            NSString *s = [(NSString *)srcVal lowercaseString];
            if ([s isEqualToString:@"qrtext"]) next.sourceType = 1;
            else if ([s isEqualToString:@"video"]) next.sourceType = 2;
            else next.sourceType = 0;
        }
        id revVal = dict[@"virtualCameraMediaRevision"];
        next.mediaRevision = [revVal respondsToSelector:@selector(integerValue)] ? [revVal integerValue] : 0;
        id qrVal = dict[@"virtualCameraDetectedQRPayload"];
        if ([qrVal isKindOfClass:[NSString class]] && [(NSString *)qrVal length] > 0) {
            next.detectedQRPayload = [(NSString *)qrVal copy];
        } else {
            id qrText = dict[@"virtualCameraQRText"];
            if (next.sourceType == 1 && [qrText isKindOfClass:[NSString class]] && [(NSString *)qrText length] > 0) {
                next.detectedQRPayload = [(NSString *)qrText copy];
            }
        }
        id bcVal = dict[@"virtualCameraDetectedBarcodeType"];
        if ([bcVal isKindOfClass:[NSString class]] && [(NSString *)bcVal length] > 0) {
            next.detectedBarcodeType = [(NSString *)bcVal copy];
        }
    }

    os_unfair_lock_lock(&s_vcam_cfg_lock);
    ps_app_settings_plist_commit_locked(&s_vcam_mtime, exists, &st, now);
    next.generation = s_vcam_cfg.generation + 1ULL;
    s_vcam_cfg = next;
    os_unfair_lock_unlock(&s_vcam_cfg_lock);
    return next;
}

__attribute__((visibility("hidden")))
BOOL pt_vcam_feed_is_enabled_for_position(NSInteger position) {
    pt_vcam_config_data_t cfg = ps_vcam_get_config();
    if (!cfg.enabled) {
        return NO;
    }
    if (cfg.positionScope == 0) {
        return YES;
    }
    if (position == 0) {
        return YES;
    }
    return (cfg.positionScope == position);
}

static NSString *ps_vcam_media_file_path(NSString *filename) {
    if ([filename isEqualToString:@"camera.png"]) {
        const char *envImg = pt_raw_getenv("PLAYTOOLS_VIRTUAL_CAMERA_IMAGE");
        if (envImg != NULL && envImg[0] == '/') {
            return [NSString stringWithUTF8String:envImg];
        }
    }
    NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier];
    if (bundleID.length == 0) {
        NSString *plistPath = ps_app_settings_plist_path();
        NSString *last = plistPath.lastPathComponent;
        if ([last hasSuffix:@".plist"] && last.length > 6) {
            bundleID = [last substringToIndex:(last.length - 6)];
        }
    }
    if (bundleID.length == 0) {
        return nil;
    }
    NSString *root = nil;
    const char *hostUserRoot = pt_get_host_user_root_cstr();
    if (hostUserRoot != NULL && hostUserRoot[0] == '/') {
        root = [NSString stringWithUTF8String:hostUserRoot];
    } else {
        root = [PlaySettings resolveHostUserRoot];
    }
    if (root.length == 0) {
        return nil;
    }
    return [NSString stringWithFormat:@"%@/Library/Containers/app.makedie.MacOver/VirtualMedia/%@/%@",
            root, bundleID, filename];
}

// Media cache (normalized BGRA + 420f/420v buffers + CGImage + JPEG)
static os_unfair_lock s_vcam_media_lock = OS_UNFAIR_LOCK_INIT;
static time_t s_vcam_img_mtime_sec = 0;
static long s_vcam_img_mtime_nsec = 0;
static NSInteger s_vcam_cached_rev = -1;
static NSInteger s_vcam_cached_rot = -1;
static BOOL s_vcam_cached_mirror = NO;
static CGImageRef s_vcam_cached_cgimg = NULL;
static NSData *s_vcam_cached_jpeg = nil;
static void *s_vcam_pb_bgra = NULL;
static void *s_vcam_pb_420f = NULL;
static void *s_vcam_pb_420v = NULL;
static NSString *s_vcam_lazy_qr_payload = nil;

static CGImageRef ps_vcam_create_transformed_cgimage(CGImageRef srcImg, NSInteger rotation, BOOL mirror) {
    if (srcImg == NULL) {
        return NULL;
    }
    size_t srcW = CGImageGetWidth(srcImg);
    size_t srcH = CGImageGetHeight(srcImg);
    if (srcW == 0U || srcH == 0U) {
        return NULL;
    }

    size_t rotW = (rotation == 90 || rotation == 270) ? srcH : srcW;
    size_t rotH = (rotation == 90 || rotation == 270) ? srcW : srcH;

    size_t maxDim = 1280U;
    double scale = 1.0;
    if (rotW > maxDim || rotH > maxDim) {
        scale = fmin((double)maxDim / (double)rotW, (double)maxDim / (double)rotH);
    }
    size_t dstW = (size_t)fmax(2.0, floor((double)rotW * scale));
    size_t dstH = (size_t)fmax(2.0, floor((double)rotH * scale));
    dstW &= ~1UL;
    dstH &= ~1UL;
    if (dstW < 2U) dstW = 2U;
    if (dstH < 2U) dstH = 2U;

    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    if (cs == NULL) {
        return NULL;
    }
    CGBitmapInfo bitmapInfo = (CGBitmapInfo)(kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst);
    CGContextRef ctx = CGBitmapContextCreate(NULL, dstW, dstH, 8, dstW * 4U, cs, bitmapInfo);
    CGColorSpaceRelease(cs);
    if (ctx == NULL) {
        return NULL;
    }

    CGContextSetRGBFillColor(ctx, 1.0, 1.0, 1.0, 1.0);
    CGContextFillRect(ctx, CGRectMake(0.0, 0.0, (CGFloat)dstW, (CGFloat)dstH));
    CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
    CGContextTranslateCTM(ctx, (CGFloat)dstW * 0.5, (CGFloat)dstH * 0.5);
    if (mirror) {
        CGContextScaleCTM(ctx, -1.0, 1.0);
    }
    if (rotation != 0) {
        CGContextRotateCTM(ctx, -((CGFloat)rotation * (CGFloat)M_PI) / 180.0);
    }
    CGFloat drawW = (rotation == 90 || rotation == 270) ? (CGFloat)dstH : (CGFloat)dstW;
    CGFloat drawH = (rotation == 90 || rotation == 270) ? (CGFloat)dstW : (CGFloat)dstH;
    CGContextDrawImage(ctx, CGRectMake(-drawW * 0.5, -drawH * 0.5, drawW, drawH), srcImg);

    CGImageRef outImg = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    return outImg;
}

static void *ps_vcam_create_bgra_pixel_buffer(CGImageRef cgImg) {
    ps_vcam_ensure_cm_cv_api();
    if (cgImg == NULL || !s_cm_cv_api.resolved || s_cm_cv_api.pbBase == NULL || s_cm_cv_api.pbBPR == NULL) {
        return NULL;
    }
    size_t w = CGImageGetWidth(cgImg);
    size_t h = CGImageGetHeight(cgImg);
    if (w < 2U || h < 2U) {
        return NULL;
    }
    NSDictionary *attrs = @{
        @"CGImageCompatibility": @YES,
        @"CGBitmapContextCompatibility": @YES,
        @"IOSurfaceProperties": @{},
        @"MetalCompatibility": @YES
    };
    void *pb = NULL;
    if (s_cm_cv_api.pbCreate(NULL, w, h, kPTPixelFormatBGRA, (__bridge CFDictionaryRef)attrs, &pb) != 0 || pb == NULL) {
        return NULL;
    }
    if (s_cm_cv_api.pbLock(pb, 0ULL) != 0) {
        s_cm_cv_api.pbRelease(pb);
        return NULL;
    }
    void *base = s_cm_cv_api.pbBase(pb);
    size_t bpr = s_cm_cv_api.pbBPR(pb);
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    if (cs != NULL && base != NULL && bpr >= w * 4U) {
        CGBitmapInfo bitmapInfo = (CGBitmapInfo)(kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst);
        CGContextRef ctx = CGBitmapContextCreate(base, w, h, 8, bpr, cs, bitmapInfo);
        if (ctx != NULL) {
            CGContextDrawImage(ctx, CGRectMake(0.0, 0.0, (CGFloat)w, (CGFloat)h), cgImg);
            CGContextRelease(ctx);
        }
    }
    if (cs != NULL) {
        CGColorSpaceRelease(cs);
    }
    s_cm_cv_api.pbUnlock(pb, 0ULL);
    return pb;
}

static uint8_t ps_clamp_u8(int val) {
    if (val < 0) return 0U;
    if (val > 255) return 255U;
    return (uint8_t)val;
}

static inline void ps_vcam_write_uv_pair(uint8_t *dst, int r, int g, int b, BOOL videoRange) {
    int u = videoRange
        ? (((-38 * r - 74 * g + 112 * b + 128) >> 8) + 128)
        : (((-43 * r - 84 * g + 127 * b + 128) >> 8) + 128);
    int v = videoRange
        ? (((112 * r - 94 * g - 18 * b + 128) >> 8) + 128)
        : (((127 * r - 106 * g - 21 * b + 128) >> 8) + 128);
    dst[0] = ps_clamp_u8(u);
    dst[1] = ps_clamp_u8(v);
}

static inline void ps_vcam_release_pb(void **slot) {
    if (slot != NULL && *slot != NULL) {
        if (s_cm_cv_api.pbRelease != NULL) {
            s_cm_cv_api.pbRelease(*slot);
        }
        *slot = NULL;
    }
}

static void *ps_vcam_create_420_from_bgra(void *bgraPB, uint32_t targetFmt);

static inline void *ps_vcam_get_or_make_420(void *bgraPB, void **cacheSlot, uint32_t fmt) {
    if (*cacheSlot == NULL && bgraPB != NULL) {
        *cacheSlot = ps_vcam_create_420_from_bgra(bgraPB, fmt);
    }
    return *cacheSlot;
}

static void *ps_vcam_create_420_from_bgra(void *bgraPB, uint32_t targetFmt) {
    ps_vcam_ensure_cm_cv_api();
    if (bgraPB == NULL || !s_cm_cv_api.resolved ||
        s_cm_cv_api.pbWidth == NULL || s_cm_cv_api.pbHeight == NULL ||
        s_cm_cv_api.pbBase == NULL || s_cm_cv_api.pbBPR == NULL ||
        s_cm_cv_api.pbPlaneBase == NULL || s_cm_cv_api.pbPlaneBPR == NULL) {
        return NULL;
    }
    size_t w = s_cm_cv_api.pbWidth(bgraPB) & ~1UL;
    size_t h = s_cm_cv_api.pbHeight(bgraPB) & ~1UL;
    if (w < 2U || h < 2U) {
        return NULL;
    }
    NSDictionary *attrs420 = @{
        @"IOSurfaceProperties": @{},
        @"MetalCompatibility": @YES
    };
    void *dstPB = NULL;
    if (s_cm_cv_api.pbCreate(NULL, w, h, targetFmt, (__bridge CFDictionaryRef)attrs420, &dstPB) != 0 || dstPB == NULL) {
        return NULL;
    }
    if (s_cm_cv_api.pbLock(bgraPB, 1ULL) != 0) {
        s_cm_cv_api.pbRelease(dstPB);
        return NULL;
    }
    if (s_cm_cv_api.pbLock(dstPB, 0ULL) != 0) {
        s_cm_cv_api.pbUnlock(bgraPB, 1ULL);
        s_cm_cv_api.pbRelease(dstPB);
        return NULL;
    }

    const uint8_t *srcBase = (const uint8_t *)s_cm_cv_api.pbBase(bgraPB);
    size_t srcBPR = s_cm_cv_api.pbBPR(bgraPB);
    uint8_t *yPlane = (uint8_t *)s_cm_cv_api.pbPlaneBase(dstPB, 0U);
    size_t yBPR = s_cm_cv_api.pbPlaneBPR(dstPB, 0U);
    uint8_t *uvPlane = (uint8_t *)s_cm_cv_api.pbPlaneBase(dstPB, 1U);
    size_t uvBPR = s_cm_cv_api.pbPlaneBPR(dstPB, 1U);

    if (srcBase != NULL && yPlane != NULL && uvPlane != NULL) {
        BOOL videoRange = (targetFmt == kPTPixelFormat420v);
        for (size_t row = 0U; row < h; row++) {
            const uint8_t *sRow = srcBase + row * srcBPR;
            uint8_t *yRow = yPlane + row * yBPR;
            uint8_t *uvRow = ((row & 1UL) == 0UL) ? (uvPlane + (row >> 1) * uvBPR) : NULL;
            size_t col = 0U;
#if defined(__ARM_NEON) || defined(__aarch64__)
            uint8x8_t kR = vdup_n_u8(videoRange ? 66U : 77U);
            uint8x8_t kG = vdup_n_u8(videoRange ? 129U : 150U);
            uint8x8_t kB = vdup_n_u8(videoRange ? 25U : 29U);
            uint8x8_t kYOff = vdup_n_u8(16U);
            for (; col + 8U <= w; col += 8U) {
                uint8x8x4_t px = vld4_u8(sRow + col * 4U);
                uint16x8_t sum = vmull_u8(px.val[2], kR);
                sum = vmlal_u8(sum, px.val[1], kG);
                sum = vmlal_u8(sum, px.val[0], kB);
                uint8x8_t yVec = vrshrn_n_u16(sum, 8);
                if (videoRange) {
                    yVec = vadd_u8(yVec, kYOff);
                }
                vst1_u8(yRow + col, yVec);
                if (uvRow != NULL) {
                    for (size_t c = col; c < col + 8U; c += 2U) {
                        ps_vcam_write_uv_pair(uvRow + c, sRow[c * 4U + 2U], sRow[c * 4U + 1U], sRow[c * 4U], videoRange);
                    }
                }
            }
#endif
            for (; col < w; col++) {
                int b = sRow[col * 4U + 0U];
                int g = sRow[col * 4U + 1U];
                int r = sRow[col * 4U + 2U];
                int y = videoRange
                    ? (((66 * r + 129 * g + 25 * b + 128) >> 8) + 16)
                    : ((77 * r + 150 * g + 29 * b + 128) >> 8);
                yRow[col] = ps_clamp_u8(y);
                if (uvRow != NULL && (col & 1UL) == 0UL) {
                    ps_vcam_write_uv_pair(uvRow + col, r, g, b, videoRange);
                }
            }
        }
    }

    s_cm_cv_api.pbUnlock(dstPB, 0ULL);
    s_cm_cv_api.pbUnlock(bgraPB, 1ULL);
    return dstPB;
}

static CGImageRef ps_vcam_create_cgimage_from_bgra_pixel_buffer(void *bgraPB) CF_RETURNS_RETAINED {
    ps_vcam_ensure_cm_cv_api();
    if (bgraPB == NULL || !s_cm_cv_api.resolved ||
        s_cm_cv_api.pbWidth == NULL || s_cm_cv_api.pbHeight == NULL ||
        s_cm_cv_api.pbBase == NULL || s_cm_cv_api.pbBPR == NULL) {
        return NULL;
    }
    size_t w = s_cm_cv_api.pbWidth(bgraPB);
    size_t h = s_cm_cv_api.pbHeight(bgraPB);
    if (w < 2U || h < 2U) {
        return NULL;
    }
    if (s_cm_cv_api.pbLock(bgraPB, 1ULL) != 0) {
        return NULL;
    }
    const uint8_t *srcBase = (const uint8_t *)s_cm_cv_api.pbBase(bgraPB);
    size_t srcBPR = s_cm_cv_api.pbBPR(bgraPB);
    CGImageRef img = NULL;
    if (srcBase != NULL && srcBPR >= w * 4U) {
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        if (cs != NULL) {
            size_t dstBPR = w * 4U;
            CGBitmapInfo bitmapInfo = (CGBitmapInfo)(kCGBitmapByteOrder32Little | kCGImageAlphaNoneSkipFirst);
            CGContextRef ctx = CGBitmapContextCreate(NULL, w, h, 8, dstBPR, cs, bitmapInfo);
            CGColorSpaceRelease(cs);
            if (ctx != NULL) {
                uint8_t *dstBase = (uint8_t *)CGBitmapContextGetData(ctx);
                if (dstBase != NULL) {
                    for (size_t row = 0U; row < h; row++) {
                        memcpy(dstBase + row * dstBPR, srcBase + row * srcBPR, dstBPR);
                    }
                    img = CGBitmapContextCreateImage(ctx);
                }
                CGContextRelease(ctx);
            }
        }
    }
    s_cm_cv_api.pbUnlock(bgraPB, 1ULL);
    return img;
}

static CGImageRef ps_vcam_create_placeholder_cgimage(void) {
    size_t w = 640U;
    size_t h = 480U;
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    if (cs == NULL) {
        return NULL;
    }
    CGBitmapInfo bitmapInfo = (CGBitmapInfo)(kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst);
    CGContextRef ctx = CGBitmapContextCreate(NULL, w, h, 8, w * 4U, cs, bitmapInfo);
    CGColorSpaceRelease(cs);
    if (ctx == NULL) {
        return NULL;
    }
    CGContextSetRGBFillColor(ctx, 0.11, 0.13, 0.17, 1.0);
    CGContextFillRect(ctx, CGRectMake(0.0, 0.0, (CGFloat)w, (CGFloat)h));
    CGContextSetRGBStrokeColor(ctx, 0.28, 0.62, 0.96, 0.85);
    CGContextSetLineWidth(ctx, 4.0);
    CGContextStrokeRect(ctx, CGRectMake(24.0, 24.0, (CGFloat)w - 48.0, (CGFloat)h - 48.0));
    CGImageRef img = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    return img;
}

static NSString *ps_vcam_detect_qr_from_cgimage(CGImageRef cgImg) {
    if (cgImg == NULL) {
        return nil;
    }
    Class ciDetectorCls = objc_getClass("CIDetector");
    Class ciImageCls = objc_getClass("CIImage");
    if (ciDetectorCls == Nil || ciImageCls == Nil) {
        return nil;
    }
    SEL imgWithCGSel = sel_registerName("imageWithCGImage:");
    SEL detOfTypeSel = sel_registerName("detectorOfType:context:options:");
    SEL featuresSel = sel_registerName("featuresInImage:");
    SEL msgSel = sel_registerName("messageString");
    if (![ciImageCls respondsToSelector:imgWithCGSel] ||
        ![ciDetectorCls respondsToSelector:detOfTypeSel]) {
        return nil;
    }
    id ciImage = ((id (*)(Class, SEL, CGImageRef))objc_msgSend)(ciImageCls, imgWithCGSel, cgImg);
    id detector = ((id (*)(Class, SEL, NSString *, id, NSDictionary *))objc_msgSend)(
        ciDetectorCls, detOfTypeSel, @"CIDetectorTypeQRCode", nil, @{ @"CIDetectorAccuracy": @"CIDetectorAccuracyHigh" }
    );
    if (ciImage == nil || detector == nil || ![detector respondsToSelector:featuresSel]) {
        return nil;
    }
    NSArray *features = ((NSArray *(*)(id, SEL, id))objc_msgSend)(detector, featuresSel, ciImage);
    for (id feat in features) {
        if ([feat respondsToSelector:msgSel]) {
            NSString *msg = ((NSString *(*)(id, SEL))objc_msgSend)(feat, msgSel);
            if ([msg isKindOfClass:[NSString class]] && msg.length > 0) {
                return [msg copy];
            }
        }
    }
    return nil;
}

static void ps_vcam_refresh_media_cache_if_needed(pt_vcam_config_data_t cfg) {
    ps_vcam_ensure_cm_cv_api();
    NSString *imgPath = ps_vcam_media_file_path(@"camera.png");
    struct stat st;
    pt_enter_internal_scope();
    BOOL imgExists = (imgPath.length > 0 && stat([imgPath fileSystemRepresentation], &st) == 0);
    pt_leave_internal_scope();

    os_unfair_lock_lock(&s_vcam_media_lock);
    BOOL upToDate = (s_vcam_cached_cgimg != NULL &&
                     s_vcam_cached_rev == cfg.mediaRevision &&
                     s_vcam_cached_rot == cfg.rotation &&
                     s_vcam_cached_mirror == cfg.mirror &&
                     (!imgExists || (st.st_mtimespec.tv_sec == s_vcam_img_mtime_sec &&
                                     st.st_mtimespec.tv_nsec == s_vcam_img_mtime_nsec)));
    os_unfair_lock_unlock(&s_vcam_media_lock);
    if (upToDate) {
        return;
    }

    CGImageRef rawCG = NULL;
    NSData *imgData = nil;
    if (imgExists) {
        pt_enter_internal_scope();
        imgData = [NSData dataWithContentsOfFile:imgPath];
        pt_leave_internal_scope();
    }
    UIImage *loadedUI = (imgData.length > 0) ? [UIImage imageWithData:imgData] : nil;
    if (loadedUI != nil && loadedUI.CGImage != NULL) {
        rawCG = CGImageRetain(loadedUI.CGImage);
    } else {
        rawCG = ps_vcam_create_placeholder_cgimage();
    }
    CGImageRef normCG = ps_vcam_create_transformed_cgimage(rawCG, cfg.rotation, cfg.mirror);
    if (normCG == NULL && rawCG != NULL) {
        normCG = CGImageRetain(rawCG);
    }
    if (rawCG != NULL) {
        CGImageRelease(rawCG);
    }

    void *bgraPB = ps_vcam_create_bgra_pixel_buffer(normCG);
    NSData *jpegData = nil;
    if (normCG != NULL) {
        UIImage *normUI = [UIImage imageWithCGImage:normCG];
        if (normUI != nil) {
            jpegData = UIImageJPEGRepresentation(normUI, 0.92f);
        }
    }
    NSString *lazyQR = (cfg.detectedQRPayload.length == 0 && imgExists)
        ? ps_vcam_detect_qr_from_cgimage(normCG)
        : nil;

    os_unfair_lock_lock(&s_vcam_media_lock);
    if (s_vcam_cached_cgimg != NULL) {
        CGImageRelease(s_vcam_cached_cgimg);
    }
    s_vcam_cached_cgimg = normCG;
    s_vcam_cached_jpeg = [jpegData copy];
    ps_vcam_release_pb(&s_vcam_pb_bgra);
    s_vcam_pb_bgra = bgraPB;
    ps_vcam_release_pb(&s_vcam_pb_420f);
    ps_vcam_release_pb(&s_vcam_pb_420v);
    s_vcam_cached_rev = cfg.mediaRevision;
    s_vcam_cached_rot = cfg.rotation;
    s_vcam_cached_mirror = cfg.mirror;
    s_vcam_img_mtime_sec = imgExists ? st.st_mtimespec.tv_sec : 0;
    s_vcam_img_mtime_nsec = imgExists ? st.st_mtimespec.tv_nsec : 0;
    s_vcam_lazy_qr_payload = lazyQR;
    os_unfair_lock_unlock(&s_vcam_media_lock);
}

static void *ps_vcam_retain_pixel_buffer_for_format(uint32_t fmt,
                                                    CGImageRef *outCGImage,
                                                    uint32_t *outActualFmt) {
    ps_vcam_ensure_cm_cv_api();
    if (!s_cm_cv_api.resolved || s_cm_cv_api.pbRetain == NULL) {
        return NULL;
    }
    os_unfair_lock_lock(&s_vcam_media_lock);
    if (outCGImage != NULL && s_vcam_cached_cgimg != NULL) {
        *outCGImage = CGImageRetain(s_vcam_cached_cgimg);
    }
    void *selected = s_vcam_pb_bgra;
    uint32_t resolvedFmt = kPTPixelFormatBGRA;
    void *bgraForConv = NULL;
    if (fmt == kPTPixelFormat420f || fmt == kPTPixelFormat420v) {
        void *cached420 = (fmt == kPTPixelFormat420f) ? s_vcam_pb_420f : s_vcam_pb_420v;
        if (cached420 != NULL) {
            selected = cached420;
            resolvedFmt = fmt;
        } else if (s_vcam_pb_bgra != NULL) {
            bgraForConv = s_cm_cv_api.pbRetain(s_vcam_pb_bgra);
        }
    }
    void *retained = (bgraForConv == NULL && selected != NULL) ? s_cm_cv_api.pbRetain(selected) : NULL;
    os_unfair_lock_unlock(&s_vcam_media_lock);

    if (bgraForConv != NULL) {
        void *convPB = NULL;
        void *converted = ps_vcam_get_or_make_420(bgraForConv, &convPB, fmt);
        if (converted != NULL) {
            os_unfair_lock_lock(&s_vcam_media_lock);
            if (s_vcam_pb_bgra == bgraForConv) {
                void **slot = (fmt == kPTPixelFormat420f) ? &s_vcam_pb_420f : &s_vcam_pb_420v;
                if (*slot == NULL) {
                    *slot = s_cm_cv_api.pbRetain(converted);
                }
                retained = s_cm_cv_api.pbRetain(*slot);
            } else {
                retained = s_cm_cv_api.pbRetain(converted);
            }
            os_unfair_lock_unlock(&s_vcam_media_lock);
            resolvedFmt = fmt;
        } else {
            retained = s_cm_cv_api.pbRetain(bgraForConv);
            resolvedFmt = kPTPixelFormatBGRA;
        }
        ps_vcam_release_pb(&convPB);
        s_cm_cv_api.pbRelease(bgraForConv);
    }
    if (retained != NULL && outActualFmt != NULL) {
        *outActualFmt = resolvedFmt;
    }
    return retained;
}

static NSString *ps_vcam_effective_qr_payload(pt_vcam_config_data_t cfg) {
    if (cfg.detectedQRPayload.length > 0) {
        return cfg.detectedQRPayload;
    }
    os_unfair_lock_lock(&s_vcam_media_lock);
    NSString *lazy = s_vcam_lazy_qr_payload;
    os_unfair_lock_unlock(&s_vcam_media_lock);
    return lazy;
}

// Hidden helper ObjC classes for AVCaptureDeviceInput / Port / Connection / Metadata / Photo / ResolvedSettings
static const char kPSVCamInputDeviceKey = 0;
static const char kPSVCamInputPortsKey = 0;
static const char kPSVCamPortInputKey = 0;
static const char kPSVCamPortEnabledKey = 0;
static const char kPSVCamConnStateKey = 0;
static const char kPSVCamOutputConnMapKey = 0;
static const char kPSVCamLayerConnKey = 0;
static const char kPSVCamLayerSessionKey = 0;
static const char kPSVCamMetaPayloadKey = 0;
static const char kPSVCamMetaTypeKey = 0;
static const char kPSVCamMetaBoundsKey = 0;
static const char kPSVCamMetaCornersKey = 0;
static const char kPSVCamMetaTimeKey = 0;
static const char kPSVCamMetaAllowedTypesKey = 0;
static const char kPSVCamPhotoJPEGKey = 0;
static const char kPSVCamPhotoCGKey = 0;
static const char kPSVCamPhotoPBKey = 0;
static const char kPSVCamPhotoSettingsKey = 0;
static const char kPSVCamPhotoTSKey = 0;
static const char kPSVCamResolvedUidKey = 0;
static const char kPSVCamResolvedDimsKey = 0;
static const char kPSVCamRealFilterProxyKey = 0;
static const char kPSVCamOutputInRealSessionKey = 0;
static os_unfair_lock s_vcam_assoc_lock = OS_UNFAIR_LOCK_INIT;

static Class s_ps_vcam_input_cls = Nil;
static Class s_ps_vcam_port_cls = Nil;
static Class s_ps_vcam_conn_cls = Nil;
static Class s_ps_vcam_meta_cls = Nil;
static Class s_ps_vcam_photo_cls = Nil;
static Class s_ps_vcam_resolved_cls = Nil;

extern __attribute__((visibility("hidden"))) void pt_register_hidden_runtime_class_ptr(Class cls);

__attribute__((visibility("hidden")))
@interface PSVCamWeakBox : NSObject
@property (nonatomic, weak) id value;
@end

@implementation PSVCamWeakBox
+ (void)load {
    pt_register_hidden_class("PSVCamWeakBox");
}
@end

static id ps_vcam_get_weak_assoc(id obj, const void *key) {
    if (obj == nil) return nil;
    PSVCamWeakBox *box = objc_getAssociatedObject(obj, key);
    return box != nil ? box.value : nil;
}

static void ps_vcam_set_weak_assoc(id obj, const void *key, id value) {
    if (obj == nil) return;
    if (value == nil) {
        objc_setAssociatedObject(obj, key, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }
    PSVCamWeakBox *box = [[PSVCamWeakBox alloc] init];
    box.value = value;
    objc_setAssociatedObject(obj, key, box, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void ps_vcam_root_dealloc(__unsafe_unretained id self, SEL _cmd) {
    struct objc_super sup = { self, [NSObject class] };
    ((void (*)(struct objc_super *, SEL))objc_msgSendSuper)(&sup, _cmd);
}

static NSString *ps_vcam_virtual_description(id self, SEL _cmd) {
    (void)_cmd;
    Class realCls = ((Class (*)(id, SEL))objc_msgSend)(self, @selector(class));
    return [NSString stringWithFormat:@"<%@: %p>",
            NSStringFromClass(realCls != Nil ? realCls : [self superclass]),
            (__bridge const void *)self];
}

typedef struct {
    const char *selName;
    IMP imp;
    const char *types;
} pt_vcam_method_spec_t;

static Class ps_vcam_first_class(const char *a, const char *b) {
    Class cls = (a != NULL) ? objc_getClass(a) : Nil;
    if (cls == Nil && b != NULL) {
        cls = objc_getClass(b);
    }
    return (cls != Nil) ? cls : [NSObject class];
}

static pt_cm_time_t ps_vcam_zero_cm_time(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    pt_cm_time_t t = { 0, 1, 1U, 0 };
    return t;
}

static Class ps_vcam_define_hidden_class(const char *className,
                                         const char *super1,
                                         const char *super2,
                                         const pt_vcam_method_spec_t *methods,
                                         size_t count) {
    Class baseCls = ps_vcam_first_class(super1, super2);
    Class cls = objc_allocateClassPair(baseCls, className, 0);
    if (cls == Nil) {
        Class existing = objc_getClass(className);
        if (existing != Nil) {
            pt_register_hidden_runtime_class_ptr(existing);
        }
        return existing;
    }
    IMP initIMP = class_getMethodImplementation([NSObject class], @selector(init));
    if (initIMP != NULL) {
        class_addMethod(cls, @selector(init), initIMP, "@@:");
    }
    class_addMethod(cls, sel_registerName("dealloc"), (IMP)ps_vcam_root_dealloc, "v@:");
    BOOL hasDesc = NO, hasDebugDesc = NO;
    for (size_t i = 0; i < count; i++) {
        if (strcmp(methods[i].selName, "description") == 0) hasDesc = YES;
        if (strcmp(methods[i].selName, "debugDescription") == 0) hasDebugDesc = YES;
        class_addMethod(cls, sel_registerName(methods[i].selName), methods[i].imp, methods[i].types);
    }
    if (!hasDesc) {
        class_addMethod(cls, sel_registerName("description"), (IMP)ps_vcam_virtual_description, "@@:");
    }
    if (!hasDebugDesc) {
        class_addMethod(cls, sel_registerName("debugDescription"), (IMP)ps_vcam_virtual_description, "@@:");
    }
    objc_registerClassPair(cls);
    pt_register_hidden_class(className);
    pt_register_hidden_runtime_class_ptr(cls);
    return cls;
}

static id ps_vcam_input_device(id self, SEL _cmd) {
    (void)_cmd;
    return objc_getAssociatedObject(self, &kPSVCamInputDeviceKey);
}

static Class ps_vcam_port_class(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return ps_vcam_first_class("AVCaptureInputPort", NULL);
}

static id ps_vcam_port_input(id self, SEL _cmd) {
    (void)_cmd;
    return ps_vcam_get_weak_assoc(self, &kPSVCamPortInputKey);
}

static NSString *ps_vcam_port_mediaType(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return @"vide";
}

static BOOL ps_vcam_port_isEnabled(id self, SEL _cmd) {
    (void)_cmd;
    NSNumber *v = objc_getAssociatedObject(self, &kPSVCamPortEnabledKey);
    return (v != nil) ? [v boolValue] : YES;
}

static void ps_vcam_port_setEnabled(id self, SEL _cmd, BOOL enabled) {
    (void)_cmd;
    objc_setAssociatedObject(self, &kPSVCamPortEnabledKey, @(enabled), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void *ps_vcam_port_formatDesc(id self, SEL _cmd) {
    (void)_cmd;
    id dev = ps_vcam_input_device(ps_vcam_port_input(self, NULL), NULL);
    SEL afSel = sel_registerName("activeFormat");
    if (dev != nil && [dev respondsToSelector:afSel]) {
        id fmt = ((id (*)(id, SEL))objc_msgSend)(dev, afSel);
        SEL fdSel = sel_registerName("formatDescription");
        if (fmt != nil && [fmt respondsToSelector:fdSel]) {
            return ((void *(*)(id, SEL))objc_msgSend)(fmt, fdSel);
        }
    }
    return NULL;
}

static void *ps_vcam_port_clock(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    ps_vcam_ensure_cm_cv_api();
    return s_cm_cv_api.clockGetHost != NULL ? s_cm_cv_api.clockGetHost() : NULL;
}

static NSString *ps_vcam_port_sourceDeviceType(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return @"AVCaptureDeviceTypeBuiltInWideAngleCamera";
}

static NSInteger ps_vcam_port_sourceDevicePosition(id self, SEL _cmd) {
    (void)_cmd;
    id dev = ps_vcam_input_device(ps_vcam_port_input(self, NULL), NULL);
    SEL posSel = sel_registerName("position");
    if (dev != nil && [dev respondsToSelector:posSel]) {
        return ((NSInteger (*)(id, SEL))objc_msgSend)(dev, posSel);
    }
    return 1;
}

static Class ps_vcam_get_port_class(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        const pt_vcam_method_spec_t kMethods[] = {
            { "class", (IMP)ps_vcam_port_class, "#@:" },
            { "input", (IMP)ps_vcam_port_input, "@@:" },
            { "mediaType", (IMP)ps_vcam_port_mediaType, "@@:" },
            { "formatDescription", (IMP)ps_vcam_port_formatDesc, "^{opaqueCMFormatDescription=}@:" },
            { "isEnabled", (IMP)ps_vcam_port_isEnabled, "B@:" },
            { "setEnabled:", (IMP)ps_vcam_port_setEnabled, "v@:B" },
            { "clock", (IMP)ps_vcam_port_clock, "^{OpaqueCMClock=}@:" },
            { "sourceDeviceType", (IMP)ps_vcam_port_sourceDeviceType, "@@:" },
            { "sourceDevicePosition", (IMP)ps_vcam_port_sourceDevicePosition, "q@:" },
        };
        s_ps_vcam_port_cls = ps_vcam_define_hidden_class(
            "PSVirtualCaptureInputPort", "AVCaptureInputPort", NULL,
            kMethods, sizeof(kMethods) / sizeof(kMethods[0]));
    });
    return s_ps_vcam_port_cls;
}

static NSArray *ps_vcam_input_ports(id self, SEL _cmd) {
    (void)_cmd;
    NSArray *cached = objc_getAssociatedObject(self, &kPSVCamInputPortsKey);
    if (cached != nil) {
        return cached;
    }
    Class portCls = ps_vcam_get_port_class();
    id port = portCls ? [[portCls alloc] init] : nil;
    if (port != nil) {
        ps_vcam_set_weak_assoc(port, &kPSVCamPortInputKey, self);
        cached = @[port];
        objc_setAssociatedObject(self, &kPSVCamInputPortsKey, cached, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return cached;
    }
    return @[];
}

static NSArray *ps_vcam_input_portsForCriteria(id self, SEL _cmd, NSString *mediaType, NSString *devType, NSInteger pos) {
    (void)_cmd;
    NSArray *all = ps_vcam_input_ports(self, NULL);
    if (mediaType != nil && ![mediaType isEqualToString:@"vide"]) {
        return @[];
    }
    if (devType != nil && ![devType isEqualToString:@"AVCaptureDeviceTypeBuiltInWideAngleCamera"]) {
        return @[];
    }
    if (pos != 0 && ps_vcam_port_sourceDevicePosition(all.firstObject, NULL) != pos) {
        return @[];
    }
    return all;
}

__attribute__((visibility("hidden")))
@interface PSVirtualConnectionState : NSObject {
@public
    os_unfair_lock _lock;
    NSArray *_inputPorts;
    __weak id _output;
    __weak id _videoPreviewLayer;
    BOOL _enabled;
    NSInteger _orientation;
    double _rotationAngle;
    BOOL _mirrored;
    BOOL _autoMirror;
}
@end

@implementation PSVirtualConnectionState
+ (void)load {
    pt_register_hidden_class("PSVirtualConnectionState");
}
- (instancetype)init {
    self = [super init];
    if (self != nil) {
        _lock = OS_UNFAIR_LOCK_INIT;
        _enabled = YES;
        _orientation = 1; // Portrait
        _rotationAngle = 90.0;
        _autoMirror = YES;
    }
    return self;
}
@end

static PSVirtualConnectionState *ps_vcam_conn_state(id self) {
    PSVirtualConnectionState *st = objc_getAssociatedObject(self, &kPSVCamConnStateKey);
    if (st == nil && self != nil) {
        PSVirtualConnectionState *fresh = [[PSVirtualConnectionState alloc] init];
        os_unfair_lock_lock(&s_vcam_assoc_lock);
        st = objc_getAssociatedObject(self, &kPSVCamConnStateKey);
        if (st == nil) {
            st = fresh;
            objc_setAssociatedObject(self, &kPSVCamConnStateKey, st, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        os_unfair_lock_unlock(&s_vcam_assoc_lock);
    }
    return st;
}

static Class ps_vcam_conn_class(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return ps_vcam_first_class("AVCaptureConnection", NULL);
}
static NSArray *ps_vcam_conn_inputPorts(id self, SEL _cmd) {
    (void)_cmd;
    PSVirtualConnectionState *st = ps_vcam_conn_state(self);
    os_unfair_lock_lock(&st->_lock); NSArray *p = st->_inputPorts; os_unfair_lock_unlock(&st->_lock);
    return p ?: @[];
}
static id ps_vcam_conn_output(id self, SEL _cmd) {
    (void)_cmd;
    PSVirtualConnectionState *st = ps_vcam_conn_state(self);
    os_unfair_lock_lock(&st->_lock); id o = st->_output; os_unfair_lock_unlock(&st->_lock);
    return o;
}
static id ps_vcam_conn_layer(id self, SEL _cmd) {
    (void)_cmd;
    PSVirtualConnectionState *st = ps_vcam_conn_state(self);
    os_unfair_lock_lock(&st->_lock); id l = st->_videoPreviewLayer; os_unfair_lock_unlock(&st->_lock);
    return l;
}
static BOOL ps_vcam_conn_enabled(id self, SEL _cmd) {
    (void)_cmd;
    PSVirtualConnectionState *st = ps_vcam_conn_state(self);
    os_unfair_lock_lock(&st->_lock); BOOL e = st->_enabled; os_unfair_lock_unlock(&st->_lock);
    return e;
}
static void ps_vcam_conn_setEnabled(id self, SEL _cmd, BOOL e) {
    (void)_cmd;
    PSVirtualConnectionState *st = ps_vcam_conn_state(self);
    os_unfair_lock_lock(&st->_lock); st->_enabled = e; os_unfair_lock_unlock(&st->_lock);
}
static BOOL ps_vcam_conn_yes(id self, SEL _cmd) { (void)self; (void)_cmd; return YES; }
static NSInteger ps_vcam_conn_orientation(id self, SEL _cmd) {
    (void)_cmd;
    PSVirtualConnectionState *st = ps_vcam_conn_state(self);
    os_unfair_lock_lock(&st->_lock); NSInteger o = st->_orientation; os_unfair_lock_unlock(&st->_lock);
    return o;
}
static void ps_vcam_conn_setOrientation(id self, SEL _cmd, NSInteger o) {
    (void)_cmd;
    PSVirtualConnectionState *st = ps_vcam_conn_state(self);
    os_unfair_lock_lock(&st->_lock);
    st->_orientation = o;
    switch (o) {
        case 1: st->_rotationAngle = 90.0; break;
        case 2: st->_rotationAngle = 270.0; break;
        case 3: st->_rotationAngle = 180.0; break;
        case 4: st->_rotationAngle = 0.0; break;
        default: break;
    }
    os_unfair_lock_unlock(&st->_lock);
}
static BOOL ps_vcam_conn_angleSupported(id self, SEL _cmd, double angle) {
    (void)self; (void)_cmd;
    double n = fmod(angle, 90.0);
    if (n < 0.0) n += 90.0;
    return (n < 1e-6 || fabs(n - 90.0) < 1e-6);
}
static double ps_vcam_conn_rotationAngle(id self, SEL _cmd) {
    (void)_cmd;
    PSVirtualConnectionState *st = ps_vcam_conn_state(self);
    os_unfair_lock_lock(&st->_lock); double a = st->_rotationAngle; os_unfair_lock_unlock(&st->_lock);
    return a;
}
static void ps_vcam_conn_setRotationAngle(id self, SEL _cmd, double a) {
    (void)_cmd;
    PSVirtualConnectionState *st = ps_vcam_conn_state(self);
    os_unfair_lock_lock(&st->_lock);
    st->_rotationAngle = a;
    NSInteger norm = ((NSInteger)llround(a)) % 360;
    if (norm < 0) norm += 360;
    if (norm == 0) st->_orientation = 4;
    else if (norm == 90) st->_orientation = 1;
    else if (norm == 180) st->_orientation = 3;
    else if (norm == 270) st->_orientation = 2;
    os_unfair_lock_unlock(&st->_lock);
}
static BOOL ps_vcam_conn_mirrored(id self, SEL _cmd) {
    (void)_cmd;
    PSVirtualConnectionState *st = ps_vcam_conn_state(self);
    os_unfair_lock_lock(&st->_lock); BOOL m = st->_mirrored; os_unfair_lock_unlock(&st->_lock);
    return m;
}
static void ps_vcam_conn_setMirrored(id self, SEL _cmd, BOOL m) {
    (void)_cmd;
    PSVirtualConnectionState *st = ps_vcam_conn_state(self);
    os_unfair_lock_lock(&st->_lock); st->_mirrored = m; os_unfair_lock_unlock(&st->_lock);
}
static BOOL ps_vcam_conn_autoMirror(id self, SEL _cmd) {
    (void)_cmd;
    PSVirtualConnectionState *st = ps_vcam_conn_state(self);
    os_unfair_lock_lock(&st->_lock); BOOL a = st->_autoMirror; os_unfair_lock_unlock(&st->_lock);
    return a;
}
static void ps_vcam_conn_setAutoMirror(id self, SEL _cmd, BOOL a) {
    (void)_cmd;
    PSVirtualConnectionState *st = ps_vcam_conn_state(self);
    os_unfair_lock_lock(&st->_lock); st->_autoMirror = a; os_unfair_lock_unlock(&st->_lock);
}
static NSArray *ps_vcam_conn_audioChannels(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return @[];
}

static Class ps_vcam_get_conn_class(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        const pt_vcam_method_spec_t kMethods[] = {
            { "class", (IMP)ps_vcam_conn_class, "#@:" },
            { "inputPorts", (IMP)ps_vcam_conn_inputPorts, "@@:" },
            { "output", (IMP)ps_vcam_conn_output, "@@:" },
            { "videoPreviewLayer", (IMP)ps_vcam_conn_layer, "@@:" },
            { "isEnabled", (IMP)ps_vcam_conn_enabled, "B@:" },
            { "setEnabled:", (IMP)ps_vcam_conn_setEnabled, "v@:B" },
            { "isActive", (IMP)ps_vcam_conn_enabled, "B@:" },
            { "isVideoOrientationSupported", (IMP)ps_vcam_conn_yes, "B@:" },
            { "videoOrientation", (IMP)ps_vcam_conn_orientation, "q@:" },
            { "setVideoOrientation:", (IMP)ps_vcam_conn_setOrientation, "v@:q" },
            { "isVideoRotationAngleSupported:", (IMP)ps_vcam_conn_angleSupported, "B@:d" },
            { "videoRotationAngle", (IMP)ps_vcam_conn_rotationAngle, "d@:" },
            { "setVideoRotationAngle:", (IMP)ps_vcam_conn_setRotationAngle, "v@:d" },
            { "isVideoMirroringSupported", (IMP)ps_vcam_conn_yes, "B@:" },
            { "isVideoMirrored", (IMP)ps_vcam_conn_mirrored, "B@:" },
            { "setVideoMirrored:", (IMP)ps_vcam_conn_setMirrored, "v@:B" },
            { "automaticallyAdjustsVideoMirroring", (IMP)ps_vcam_conn_autoMirror, "B@:" },
            { "setAutomaticallyAdjustsVideoMirroring:", (IMP)ps_vcam_conn_setAutoMirror, "v@:B" },
            { "audioChannels", (IMP)ps_vcam_conn_audioChannels, "@@:" },
        };
        s_ps_vcam_conn_cls = ps_vcam_define_hidden_class(
            "PSVirtualCaptureConnection", "AVCaptureConnection", NULL,
            kMethods, sizeof(kMethods) / sizeof(kMethods[0]));
    });
    return s_ps_vcam_conn_cls;
}

static id ps_vcam_create_virtual_connection(id session, id output, id previewLayer) {
    Class cls = ps_vcam_get_conn_class();
    if (cls == Nil) return nil;
    id conn = [[cls alloc] init];
    if (conn == nil) return nil;
    PSVirtualConnectionState *st = ps_vcam_conn_state(conn);
    NSMutableArray *ports = [NSMutableArray array];
    BOOL isFront = NO;
    SEL inputsSel = sel_registerName("inputs");
    if (session != nil && [session respondsToSelector:inputsSel]) {
        NSArray *inputs = ((NSArray *(*)(id, SEL))objc_msgSend)(session, inputsSel);
        for (id inp in inputs) {
            if ([inp respondsToSelector:@selector(ports)]) {
                NSArray *p = ((NSArray *(*)(id, SEL))objc_msgSend)(inp, @selector(ports));
                if (p.count > 0) {
                    [ports addObjectsFromArray:p];
                    NSInteger pos = ps_vcam_port_sourceDevicePosition(p.firstObject, NULL);
                    if (pos == 2) isFront = YES;
                }
            }
        }
    }
    os_unfair_lock_lock(&st->_lock);
    st->_inputPorts = [ports copy];
    st->_output = output;
    st->_videoPreviewLayer = previewLayer;
    st->_mirrored = isFront;
    os_unfair_lock_unlock(&st->_lock);
    return conn;
}

static Class ps_vcam_input_class(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return ps_vcam_first_class("AVCaptureDeviceInput", "AVCaptureInput");
}

static Class ps_vcam_get_input_class(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        const pt_vcam_method_spec_t kMethods[] = {
            { "class", (IMP)ps_vcam_input_class, "#@:" },
            { "device", (IMP)ps_vcam_input_device, "@@:" },
            { "ports", (IMP)ps_vcam_input_ports, "@@:" },
            { "portsWithMediaType:sourceDeviceType:sourceDevicePosition:", (IMP)ps_vcam_input_portsForCriteria, "@@:@@q" },
        };
        s_ps_vcam_input_cls = ps_vcam_define_hidden_class(
            "PSVirtualCaptureDeviceInput", "AVCaptureDeviceInput", "AVCaptureInput",
            kMethods, sizeof(kMethods) / sizeof(kMethods[0]));
    });
    return s_ps_vcam_input_cls;
}

__attribute__((visibility("hidden")))
id pt_vcam_create_virtual_device_input(id device) {
    Class cls = ps_vcam_get_input_class();
    if (cls == Nil || device == nil) {
        return nil;
    }
    id inst = [[cls alloc] init];
    if (inst != nil) {
        objc_setAssociatedObject(inst, &kPSVCamInputDeviceKey, device, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return inst;
}

static NSString *ps_vcam_meta_type(id self, SEL _cmd) {
    (void)_cmd;
    NSString *t = objc_getAssociatedObject(self, &kPSVCamMetaTypeKey);
    return t ?: @"org.iso.QRCode";
}

static NSString *ps_vcam_meta_stringValue(id self, SEL _cmd) {
    (void)_cmd;
    return objc_getAssociatedObject(self, &kPSVCamMetaPayloadKey);
}

static CGRect ps_vcam_meta_bounds(id self, SEL _cmd) {
    (void)_cmd;
    NSValue *v = objc_getAssociatedObject(self, &kPSVCamMetaBoundsKey);
    if (v != nil) {
        CGRect r = CGRectZero;
        [v getValue:&r];
        return r;
    }
    return CGRectMake(0.2, 0.2, 0.6, 0.6);
}

static NSArray *ps_vcam_meta_corners(id self, SEL _cmd) {
    (void)_cmd;
    NSArray *cached = objc_getAssociatedObject(self, &kPSVCamMetaCornersKey);
    if (cached != nil) {
        return cached;
    }
    return @[
        (__bridge_transfer NSDictionary *)CGPointCreateDictionaryRepresentation(CGPointMake(0.2, 0.2)),
        (__bridge_transfer NSDictionary *)CGPointCreateDictionaryRepresentation(CGPointMake(0.8, 0.2)),
        (__bridge_transfer NSDictionary *)CGPointCreateDictionaryRepresentation(CGPointMake(0.8, 0.8)),
        (__bridge_transfer NSDictionary *)CGPointCreateDictionaryRepresentation(CGPointMake(0.2, 0.8))
    ];
}

static pt_cm_time_t ps_vcam_meta_time(id self, SEL _cmd) {
    (void)_cmd;
    NSValue *v = objc_getAssociatedObject(self, &kPSVCamMetaTimeKey);
    if (v != nil) {
        pt_cm_time_t t = {0};
        [v getValue:&t];
        return t;
    }
    return ps_vcam_zero_cm_time(self, NULL);
}

static Class ps_vcam_meta_class(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return ps_vcam_first_class("AVMetadataMachineReadableCodeObject", "AVMetadataObject");
}

static Class ps_vcam_get_meta_class(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        const pt_vcam_method_spec_t kMethods[] = {
            { "class", (IMP)ps_vcam_meta_class, "#@:" },
            { "type", (IMP)ps_vcam_meta_type, "@@:" },
            { "stringValue", (IMP)ps_vcam_meta_stringValue, "@@:" },
            { "bounds", (IMP)ps_vcam_meta_bounds, "{CGRect={CGPoint=dd}{CGSize=dd}}@:" },
            { "corners", (IMP)ps_vcam_meta_corners, "@@:" },
            { "time", (IMP)ps_vcam_meta_time, "{CMTime=qiIq}@:" },
            { "duration", (IMP)ps_vcam_zero_cm_time, "{CMTime=qiIq}@:" }
        };
        s_ps_vcam_meta_cls = ps_vcam_define_hidden_class(
            "PSVirtualMetadataObject", "AVMetadataMachineReadableCodeObject", "AVMetadataObject",
            kMethods, sizeof(kMethods) / sizeof(kMethods[0]));
    });
    return s_ps_vcam_meta_cls;
}

static id ps_vcam_create_metadata_object(NSString *type, NSString *payload, CGRect bounds, NSArray *corners, pt_cm_time_t ts) {
    Class cls = ps_vcam_get_meta_class();
    if (cls == Nil || payload.length == 0) {
        return nil;
    }
    id obj = [[cls alloc] init];
    if (obj != nil) {
        objc_setAssociatedObject(obj, &kPSVCamMetaTypeKey, type ?: @"org.iso.QRCode", OBJC_ASSOCIATION_COPY_NONATOMIC);
        objc_setAssociatedObject(obj, &kPSVCamMetaPayloadKey, payload, OBJC_ASSOCIATION_COPY_NONATOMIC);
        objc_setAssociatedObject(obj, &kPSVCamMetaBoundsKey, [NSValue valueWithBytes:&bounds objCType:@encode(CGRect)], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (corners != nil) {
            objc_setAssociatedObject(obj, &kPSVCamMetaCornersKey, corners, OBJC_ASSOCIATION_COPY_NONATOMIC);
        }
        objc_setAssociatedObject(obj, &kPSVCamMetaTimeKey, [NSValue valueWithBytes:&ts objCType:@encode(pt_cm_time_t)], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return obj;
}

static NSData *ps_vcam_photo_fileData(id self, SEL _cmd) {
    (void)_cmd;
    return objc_getAssociatedObject(self, &kPSVCamPhotoJPEGKey);
}

static CGImageRef ps_vcam_photo_cgImage(id self, SEL _cmd) {
    (void)_cmd;
    id val = objc_getAssociatedObject(self, &kPSVCamPhotoCGKey);
    return (__bridge CGImageRef)val;
}

static void *ps_vcam_photo_pixelBuffer(id self, SEL _cmd) {
    (void)_cmd;
    id val = objc_getAssociatedObject(self, &kPSVCamPhotoPBKey);
    return (__bridge void *)val;
}

static NSDictionary *ps_vcam_photo_metadata(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return @{};
}

static id ps_vcam_photo_resolvedSettings(id self, SEL _cmd) {
    (void)_cmd;
    return objc_getAssociatedObject(self, &kPSVCamPhotoSettingsKey);
}

static BOOL ps_vcam_photo_isRaw(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return NO;
}

static Class ps_vcam_photo_class(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return ps_vcam_first_class("AVCapturePhoto", NULL);
}

static Class ps_vcam_resolved_class(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return ps_vcam_first_class("AVCaptureResolvedPhotoSettings", NULL);
}
static int64_t ps_vcam_resolved_uid(id self, SEL _cmd) {
    (void)_cmd;
    NSNumber *v = objc_getAssociatedObject(self, &kPSVCamResolvedUidKey);
    return (v != nil) ? [v longLongValue] : 1LL;
}
static pt_cm_dims_t ps_vcam_resolved_dims(id self, SEL _cmd) {
    (void)_cmd;
    NSValue *v = objc_getAssociatedObject(self, &kPSVCamResolvedDimsKey);
    if (v != nil) {
        pt_cm_dims_t d = { 1280, 720 };
        [v getValue:&d];
        return d;
    }
    return (pt_cm_dims_t){ 1280, 720 };
}
static pt_cm_dims_t ps_vcam_resolved_zero_dims(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return (pt_cm_dims_t){ 0, 0 };
}
static BOOL ps_vcam_resolved_no(id self, SEL _cmd) { (void)self; (void)_cmd; return NO; }
static NSUInteger ps_vcam_resolved_one(id self, SEL _cmd) { (void)self; (void)_cmd; return 1U; }

static Class ps_vcam_get_resolved_class(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        const pt_vcam_method_spec_t kMethods[] = {
            { "class", (IMP)ps_vcam_resolved_class, "#@:" },
            { "uniqueID", (IMP)ps_vcam_resolved_uid, "q@:" },
            { "photoDimensions", (IMP)ps_vcam_resolved_dims, "{?=ii}@:" },
            { "previewDimensions", (IMP)ps_vcam_resolved_dims, "{?=ii}@:" },
            { "rawPhotoDimensions", (IMP)ps_vcam_resolved_zero_dims, "{?=ii}@:" },
            { "embeddedThumbnailDimensions", (IMP)ps_vcam_resolved_zero_dims, "{?=ii}@:" },
            { "rawEmbeddedThumbnailDimensions", (IMP)ps_vcam_resolved_zero_dims, "{?=ii}@:" },
            { "livePhotoMovieDimensions", (IMP)ps_vcam_resolved_zero_dims, "{?=ii}@:" },
            { "isFlashEnabled", (IMP)ps_vcam_resolved_no, "B@:" },
            { "isRedEyeReductionEnabled", (IMP)ps_vcam_resolved_no, "B@:" },
            { "isStillImageStabilizationEnabled", (IMP)ps_vcam_resolved_no, "B@:" },
            { "isVirtualDeviceFusionEnabled", (IMP)ps_vcam_resolved_no, "B@:" },
            { "isDualCameraFusionEnabled", (IMP)ps_vcam_resolved_no, "B@:" },
            { "expectedPhotoCount", (IMP)ps_vcam_resolved_one, "Q@:" },
        };
        s_ps_vcam_resolved_cls = ps_vcam_define_hidden_class(
            "PSVirtualResolvedPhotoSettings", "AVCaptureResolvedPhotoSettings", NULL,
            kMethods, sizeof(kMethods) / sizeof(kMethods[0]));
    });
    return s_ps_vcam_resolved_cls;
}

static id ps_vcam_create_resolved_settings(id inputSettings, int32_t w, int32_t h) {
    Class cls = ps_vcam_get_resolved_class();
    if (cls == Nil) return inputSettings;
    id resolved = [[cls alloc] init];
    if (resolved == nil) return inputSettings;
    int64_t uid = 1LL;
    SEL uidSel = sel_registerName("uniqueID");
    if (inputSettings != nil && [inputSettings respondsToSelector:uidSel]) {
        uid = ((int64_t (*)(id, SEL))objc_msgSend)(inputSettings, uidSel);
    }
    objc_setAssociatedObject(resolved, &kPSVCamResolvedUidKey, @(uid), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    pt_cm_dims_t dims = { w > 0 ? w : 1280, h > 0 ? h : 720 };
    objc_setAssociatedObject(resolved, &kPSVCamResolvedDimsKey,
                             [NSValue valueWithBytes:&dims objCType:@encode(pt_cm_dims_t)],
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return resolved;
}

static pt_cm_time_t ps_vcam_photo_timestamp(id self, SEL _cmd) {
    (void)_cmd;
    NSValue *v = objc_getAssociatedObject(self, &kPSVCamPhotoTSKey);
    if (v != nil) {
        pt_cm_time_t t = {0};
        [v getValue:&t];
        return t;
    }
    return ps_vcam_zero_cm_time(self, NULL);
}

static Class ps_vcam_get_photo_class(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        const pt_vcam_method_spec_t kMethods[] = {
            { "class", (IMP)ps_vcam_photo_class, "#@:" },
            { "fileDataRepresentation", (IMP)ps_vcam_photo_fileData, "@@:" },
            { "CGImageRepresentation", (IMP)ps_vcam_photo_cgImage, "^{CGImage=}@:" },
            { "previewCGImageRepresentation", (IMP)ps_vcam_photo_cgImage, "^{CGImage=}@:" },
            { "pixelBuffer", (IMP)ps_vcam_photo_pixelBuffer, "^{__CVBuffer=}@:" },
            { "previewPixelBuffer", (IMP)ps_vcam_photo_pixelBuffer, "^{__CVBuffer=}@:" },
            { "metadata", (IMP)ps_vcam_photo_metadata, "@@:" },
            { "resolvedSettings", (IMP)ps_vcam_photo_resolvedSettings, "@@:" },
            { "isRawPhoto", (IMP)ps_vcam_photo_isRaw, "B@:" },
            { "timestamp", (IMP)ps_vcam_photo_timestamp, "{CMTime=qiIq}@:" }
        };
        s_ps_vcam_photo_cls = ps_vcam_define_hidden_class(
            "PSVirtualCapturePhoto", "AVCapturePhoto", NULL,
            kMethods, sizeof(kMethods) / sizeof(kMethods[0]));
    });
    return s_ps_vcam_photo_cls;
}

static id ps_vcam_create_photo_object(id resolvedSettings, NSData *jpegData, CGImageRef cgImg, void *pb, pt_cm_time_t ts) {
    Class cls = ps_vcam_get_photo_class();
    if (cls == Nil) {
        return nil;
    }
    id photo = [[cls alloc] init];
    if (photo != nil) {
        if (jpegData != nil) {
            objc_setAssociatedObject(photo, &kPSVCamPhotoJPEGKey, jpegData, OBJC_ASSOCIATION_COPY_NONATOMIC);
        }
        if (cgImg != NULL) {
            objc_setAssociatedObject(photo, &kPSVCamPhotoCGKey, (__bridge id)cgImg, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        if (pb != NULL) {
            objc_setAssociatedObject(photo, &kPSVCamPhotoPBKey, (__bridge id)pb, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        if (resolvedSettings != nil) {
            objc_setAssociatedObject(photo, &kPSVCamPhotoSettingsKey, resolvedSettings, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        objc_setAssociatedObject(photo, &kPSVCamPhotoTSKey,
                                 [NSValue valueWithBytes:&ts objCType:@encode(pt_cm_time_t)],
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return photo;
}

// Per-session controller + video reader state
static const char kPSVCamSessionCtrlKey = 0;
static const char kPSVCamVideoDelegateKey = 0;
static const char kPSVCamVideoQueueKey = 0;
static const char kPSVCamMetaDelegateKey = 0;
static const char kPSVCamMetaQueueKey = 0;
static const char kPSVCamPreviewOverlayKey = 0;
static const char kPSVCamOutputSessionKey = 0;

#define kPSVCamMaxPoolSlots 3U

__attribute__((visibility("hidden")))
@interface PSVirtualSessionController : NSObject {
@public
    os_unfair_lock _lock;
    NSMutableArray *_virtualInputs;
    NSMutableArray *_trackedOutputs;
    NSHashTable *_previewLayers;
    dispatch_queue_t _tickQueue;
    dispatch_source_t _timer;
    BOOL _virtuallyRunning;
    BOOL _realRunningForAudio;
    uint64_t _frameCounter;
    NSInteger _currentFPS;
    int64_t _lastPtsNs;
    void *_latestVideoPB;
    void *_pbPools[kPSVCamMaxPoolSlots];
    size_t _pbPoolW[kPSVCamMaxPoolSlots];
    size_t _pbPoolH[kPSVCamMaxPoolSlots];
    uint32_t _pbPoolFmt[kPSVCamMaxPoolSlots];
    // Video loop reader
    id _assetReader;
    id _assetOutput;
    NSInteger _videoTrackRotation;
    time_t _videoMTimeSec;
    long _videoMTimeNSec;
    time_t _videoStatLastCheck;
    BOOL _videoStatLastExists;
    NSInteger _videoRevision;
    void *_cachedFmtDesc;
    size_t _cachedFmtW;
    size_t _cachedFmtH;
    uint32_t _cachedFmtPixel;
}
@end

@implementation PSVirtualSessionController
+ (void)load {
    pt_register_hidden_class("PSVirtualSessionController");
}
- (instancetype)init {
    self = [super init];
    if (self != nil) {
        _lock = OS_UNFAIR_LOCK_INIT;
        _virtualInputs = [NSMutableArray array];
        _trackedOutputs = [NSMutableArray array];
        _previewLayers = [NSHashTable weakObjectsHashTable];
        _tickQueue = dispatch_queue_create("com.apple.avfoundation.session.feed", DISPATCH_QUEUE_SERIAL);
        _currentFPS = 15;
    }
    return self;
}

- (void)dealloc {
    if (_timer != nil) {
        dispatch_source_cancel(_timer);
        _timer = nil;
    }
    if (_latestVideoPB != NULL) {
        ps_vcam_release_pb(&_latestVideoPB);
    }
    for (size_t i = 0; i < kPSVCamMaxPoolSlots; i++) {
        if (_pbPools[i] != NULL && s_cm_cv_api.poolRelease != NULL) {
            s_cm_cv_api.poolRelease(_pbPools[i]);
            _pbPools[i] = NULL;
        }
    }
    if (_cachedFmtDesc != NULL) {
        CFRelease((CFTypeRef)_cachedFmtDesc);
        _cachedFmtDesc = NULL;
    }
}
@end

__attribute__((visibility("hidden")))
@interface PSVCamRealDelegateFilter : NSObject
@property (nonatomic, weak) id output;
@property (nonatomic, weak) id realDelegate;
@end

@implementation PSVCamRealDelegateFilter
+ (void)load {
    pt_register_hidden_class("PSVCamRealDelegateFilter");
}
- (BOOL)ps_shouldDropRealCallback {
    id outObj = self.output;
    id sess = ps_vcam_get_weak_assoc(outObj, &kPSVCamOutputSessionKey);
    PSVirtualSessionController *ctrl = objc_getAssociatedObject(sess, &kPSVCamSessionCtrlKey);
    if (ctrl != nil) {
        os_unfair_lock_lock(&ctrl->_lock);
        BOOL dropping = ctrl->_virtuallyRunning;
        os_unfair_lock_unlock(&ctrl->_lock);
        if (dropping) return YES;
    }
    return NO;
}
- (void)captureOutput:(id)output didOutputSampleBuffer:(void *)sampleBuffer fromConnection:(id)connection {
    if ([self ps_shouldDropRealCallback]) return;
    id d = self.realDelegate;
    SEL s = @selector(captureOutput:didOutputSampleBuffer:fromConnection:);
    if (d != nil && [d respondsToSelector:s]) {
        ((void (*)(id, SEL, id, void *, id))objc_msgSend)(d, s, output, sampleBuffer, connection);
    }
}
- (void)captureOutput:(id)output didDropSampleBuffer:(void *)sampleBuffer fromConnection:(id)connection {
    if ([self ps_shouldDropRealCallback]) return;
    id d = self.realDelegate;
    SEL s = @selector(captureOutput:didDropSampleBuffer:fromConnection:);
    if (d != nil && [d respondsToSelector:s]) {
        ((void (*)(id, SEL, id, void *, id))objc_msgSend)(d, s, output, sampleBuffer, connection);
    }
}
- (void)captureOutput:(id)output didOutputMetadataObjects:(NSArray *)metadataObjects fromConnection:(id)connection {
    if ([self ps_shouldDropRealCallback]) return;
    id d = self.realDelegate;
    SEL s = @selector(captureOutput:didOutputMetadataObjects:fromConnection:);
    if (d != nil && [d respondsToSelector:s]) {
        ((void (*)(id, SEL, id, NSArray *, id))objc_msgSend)(d, s, output, metadataObjects, connection);
    }
}
- (BOOL)respondsToSelector:(SEL)aSelector {
    id d = self.realDelegate;
    if (d == nil) return NO;
    return [d respondsToSelector:aSelector];
}
- (id)forwardingTargetForSelector:(SEL)aSelector {
    (void)aSelector;
    return self.realDelegate;
}
@end

static Class ps_vcam_cached_class(_Atomic(uintptr_t) *slot, const char *clsName) {
    uintptr_t raw = atomic_load_explicit(slot, memory_order_acquire);
    if (raw != 0U) {
        return (__bridge Class)(const void *)raw;
    }
    Class cls = objc_getClass(clsName);
    if (cls != Nil) {
        atomic_store_explicit(slot, (uintptr_t)(__bridge const void *)cls, memory_order_release);
    }
    return cls;
}

static PSVirtualSessionController *ps_vcam_session_ctrl(id session, BOOL createIfMissing) {
    if (session == nil) {
        return nil;
    }
    PSVirtualSessionController *ctrl = objc_getAssociatedObject(session, &kPSVCamSessionCtrlKey);
    if (ctrl == nil && createIfMissing) {
        PSVirtualSessionController *fresh = [[PSVirtualSessionController alloc] init];
        os_unfair_lock_lock(&s_vcam_assoc_lock);
        ctrl = objc_getAssociatedObject(session, &kPSVCamSessionCtrlKey);
        if (ctrl == nil) {
            ctrl = fresh;
            objc_setAssociatedObject(session, &kPSVCamSessionCtrlKey, ctrl, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        os_unfair_lock_unlock(&s_vcam_assoc_lock);
    }
    return ctrl;
}

static BOOL ps_vcam_ctrl_has_virtual_inputs(PSVirtualSessionController *ctrl) {
    if (ctrl == nil) {
        return NO;
    }
    os_unfair_lock_lock(&ctrl->_lock);
    BOOL has = (ctrl->_virtualInputs.count > 0);
    os_unfair_lock_unlock(&ctrl->_lock);
    return has;
}

static BOOL ps_vcam_is_audio_output(id output) {
    Class audioOutCls = objc_getClass("AVCaptureAudioDataOutput");
    return (audioOutCls != Nil && output != nil && [output isKindOfClass:audioOutCls]);
}

static BOOL ps_vcam_is_video_output(id output) {
    if (output == nil) return NO;
    const char *videoOutNames[] = {
        "AVCaptureVideoDataOutput",
        "AVCaptureMetadataOutput",
        "AVCapturePhotoOutput",
        "AVCaptureStillImageOutput",
        "AVCaptureMovieFileOutput",
    };
    for (size_t i = 0; i < sizeof(videoOutNames) / sizeof(videoOutNames[0]); i++) {
        Class cls = objc_getClass(videoOutNames[i]);
        if (cls != Nil && [output isKindOfClass:cls]) {
            return YES;
        }
    }
    return NO;
}

static BOOL ps_vcam_session_has_real_audio(id session, PSVirtualSessionController *ctrl) {
    if (session == nil) return NO;
    SEL hasMediaSel = sel_registerName("hasMediaType:");
    SEL devSel = sel_registerName("device");
    if ([session respondsToSelector:@selector(inputs)]) {
        NSArray *inputs = ((NSArray *(*)(id, SEL))objc_msgSend)(session, sel_registerName("pm_ps_vcam_inputs"));
        for (id inp in inputs) {
            if (object_getClass(inp) == s_ps_vcam_input_cls) continue;
            if ([inp respondsToSelector:devSel]) {
                id dev = ((id (*)(id, SEL))objc_msgSend)(inp, devSel);
                if (dev != nil && [dev respondsToSelector:hasMediaSel] &&
                    ((BOOL (*)(id, SEL, NSString *))objc_msgSend)(dev, hasMediaSel, @"soun")) {
                    return YES;
                }
            }
        }
    }
    if (ctrl != nil) {
        os_unfair_lock_lock(&ctrl->_lock);
        NSArray *tracked = [ctrl->_trackedOutputs copy];
        os_unfair_lock_unlock(&ctrl->_lock);
        for (id o in tracked) {
            if (ps_vcam_is_audio_output(o)) return YES;
        }
    }
    return NO;
}

static BOOL ps_vcam_session_should_intercept(id session, PSVirtualSessionController *ctrl) {
    if ([PTSafeMode isActive] || session == nil) {
        return NO;
    }
    pt_vcam_config_data_t cfg = ps_vcam_get_config();
    if (!cfg.enabled) {
        return NO;
    }
    if (ctrl != nil) {
        os_unfair_lock_lock(&ctrl->_lock);
        NSArray *vInputs = [ctrl->_virtualInputs copy];
        os_unfair_lock_unlock(&ctrl->_lock);
        if (vInputs.count > 0) {
            return YES;
        }
    }
    BOOL hasVideoInput = NO;
    BOOL matchesScope = NO;
    BOOL hasAnyInput = NO;
    SEL inputsSel = sel_registerName("inputs");
    if ([session respondsToSelector:inputsSel]) {
        NSArray *inputs = ((NSArray *(*)(id, SEL))objc_msgSend)(session, inputsSel);
        SEL devSel = sel_registerName("device");
        SEL posSel = sel_registerName("position");
        SEL hasMediaSel = sel_registerName("hasMediaType:");
        for (id inp in inputs) {
            hasAnyInput = YES;
            if ([inp respondsToSelector:devSel]) {
                id dev = ((id (*)(id, SEL))objc_msgSend)(inp, devSel);
                BOOL isVideoDev = (dev != nil && [dev respondsToSelector:hasMediaSel])
                    ? ((BOOL (*)(id, SEL, NSString *))objc_msgSend)(dev, hasMediaSel, @"vide")
                    : NO;
                if (isVideoDev) {
                    hasVideoInput = YES;
                    if (cfg.positionScope == 0) {
                        matchesScope = YES;
                    } else if ([dev respondsToSelector:posSel]) {
                        NSInteger pos = ((NSInteger (*)(id, SEL))objc_msgSend)(dev, posSel);
                        if (pos == 0 || pos == cfg.positionScope) {
                            matchesScope = YES;
                        }
                    }
                }
            }
        }
    }
    BOOL hasVideoOutput = NO;
    if (ctrl != nil) {
        os_unfair_lock_lock(&ctrl->_lock);
        NSArray *tracked = [ctrl->_trackedOutputs copy];
        os_unfair_lock_unlock(&ctrl->_lock);
        for (id o in tracked) {
            if (ps_vcam_is_video_output(o)) {
                hasVideoOutput = YES;
                break;
            }
        }
    }
    if (!hasVideoInput && !hasVideoOutput && hasAnyInput) {
        return NO; // Audio-only AVCaptureSession
    }
    if (hasVideoInput) {
        return (cfg.positionScope == 0) ? YES : matchesScope;
    }
    return hasVideoOutput && (cfg.positionScope == 0 || cfg.positionScope == 1);
}

static void *ps_vcam_next_video_pixel_buffer(PSVirtualSessionController *ctrl, pt_vcam_config_data_t cfg) {
    if (cfg.sourceType != 2 || ctrl == nil) {
        return NULL;
    }
    ps_vcam_ensure_cm_cv_api();
    if (!s_cm_cv_api.resolved || s_cm_cv_api.sbImageBuffer == NULL || s_cm_cv_api.pbRetain == NULL) {
        return NULL;
    }
    NSString *mp4Path = ps_vcam_media_file_path(@"camera.mp4");
    struct stat st = {0};
    time_t now = time(NULL);
    BOOL mp4Exists = ctrl->_videoStatLastExists;
    if (ctrl->_assetReader == nil ||
        ctrl->_assetOutput == nil ||
        ctrl->_videoRevision != cfg.mediaRevision ||
        now != ctrl->_videoStatLastCheck) {
        pt_enter_internal_scope();
        mp4Exists = (mp4Path.length > 0 && stat([mp4Path fileSystemRepresentation], &st) == 0);
        pt_leave_internal_scope();
        ctrl->_videoStatLastCheck = now;
        ctrl->_videoStatLastExists = mp4Exists;
    } else {
        st.st_mtimespec.tv_sec = ctrl->_videoMTimeSec;
        st.st_mtimespec.tv_nsec = ctrl->_videoMTimeNSec;
    }
    if (!mp4Exists) {
        return NULL;
    }

    static _Atomic(uintptr_t) s_urlAssetCls = 0U;
    static _Atomic(uintptr_t) s_readerCls = 0U;
    static _Atomic(uintptr_t) s_trackOutCls = 0U;
    Class urlAssetCls = ps_vcam_cached_class(&s_urlAssetCls, "AVURLAsset");
    Class readerCls = ps_vcam_cached_class(&s_readerCls, "AVAssetReader");
    Class trackOutCls = ps_vcam_cached_class(&s_trackOutCls, "AVAssetReaderTrackOutput");
    if (urlAssetCls == Nil || readerCls == Nil || trackOutCls == Nil) {
        return NULL;
    }

    BOOL needRebuild = (ctrl->_assetReader == nil ||
                        ctrl->_assetOutput == nil ||
                        ctrl->_videoRevision != cfg.mediaRevision ||
                        ctrl->_videoMTimeSec != st.st_mtimespec.tv_sec ||
                        ctrl->_videoMTimeNSec != st.st_mtimespec.tv_nsec);

    void *resultPB = NULL;
    pt_enter_internal_scope();
    @try {
        for (int attempt = 0; attempt < 2; attempt++) {
            if (needRebuild) {
                ctrl->_assetReader = nil;
                ctrl->_assetOutput = nil;
                NSURL *fileURL = [NSURL fileURLWithPath:mp4Path];
                SEL assetUrlSel = sel_registerName("assetWithURL:");
                SEL tracksSel = sel_registerName("tracksWithMediaType:");
                SEL readerInitSel = sel_registerName("assetReaderWithAsset:error:");
                SEL outSel = sel_registerName("assetReaderTrackOutputWithTrack:outputSettings:");
                SEL canAddOutSel = sel_registerName("canAddOutput:");
                SEL addOutSel = sel_registerName("addOutput:");
                SEL startReadingSel = sel_registerName("startReading");
                if (![urlAssetCls respondsToSelector:assetUrlSel] ||
                    ![readerCls respondsToSelector:readerInitSel] ||
                    ![trackOutCls respondsToSelector:outSel]) {
                    break;
                }
                id asset = ((id (*)(Class, SEL, NSURL *))objc_msgSend)(urlAssetCls, assetUrlSel, fileURL);
                NSArray *tracks = [asset respondsToSelector:tracksSel]
                    ? ((NSArray *(*)(id, SEL, NSString *))objc_msgSend)(asset, tracksSel, @"vide")
                    : nil;
                id track = tracks.firstObject;
                if (track == nil) {
                    break;
                }
                NSError *err = nil;
                id reader = ((id (*)(Class, SEL, id, NSError **))objc_msgSend)(readerCls, readerInitSel, asset, &err);
                if (reader == nil) {
                    break;
                }
                NSDictionary *outSettings = @{ @"PixelFormatType": @(kPTPixelFormatBGRA) };
                id trackOut = ((id (*)(Class, SEL, id, NSDictionary *))objc_msgSend)(
                    trackOutCls, outSel, track, outSettings
                );
                if (trackOut == nil) {
                    break;
                }
                if ([reader respondsToSelector:canAddOutSel] &&
                    ![reader respondsToSelector:addOutSel]) {
                    break;
                }
                if ([reader respondsToSelector:canAddOutSel] &&
                    !((BOOL (*)(id, SEL, id))objc_msgSend)(reader, canAddOutSel, trackOut)) {
                    break;
                }
                ((void (*)(id, SEL, id))objc_msgSend)(reader, addOutSel, trackOut);
                if ([reader respondsToSelector:startReadingSel] &&
                    !((BOOL (*)(id, SEL))objc_msgSend)(reader, startReadingSel)) {
                    break;
                }
                NSInteger trackRot = 0;
                SEL prefTransformSel = sel_registerName("preferredTransform");
                if ([track respondsToSelector:prefTransformSel]) {
                    CGAffineTransform t = ((CGAffineTransform (*)(id, SEL))objc_msgSend)(track, prefTransformSel);
                    double deg = atan2(t.b, t.a) * (180.0 / M_PI);
                    trackRot = ((NSInteger)llround(deg)) % 360;
                    if (trackRot < 0) trackRot += 360;
                }
                ctrl->_videoTrackRotation = trackRot;
                ctrl->_assetReader = reader;
                ctrl->_assetOutput = trackOut;
                ctrl->_videoMTimeSec = st.st_mtimespec.tv_sec;
                ctrl->_videoMTimeNSec = st.st_mtimespec.tv_nsec;
                ctrl->_videoRevision = cfg.mediaRevision;
            }

            SEL copyNextSel = sel_registerName("copyNextSampleBuffer");
            if (![ctrl->_assetOutput respondsToSelector:copyNextSel]) {
                break;
            }
            void *sb = ((void *(*)(id, SEL))objc_msgSend)(ctrl->_assetOutput, copyNextSel);
            if (sb != NULL) {
                void *imgBuf = s_cm_cv_api.sbImageBuffer(sb);
                void *retained = (imgBuf != NULL) ? s_cm_cv_api.pbRetain(imgBuf) : NULL;
                if (s_cm_cv_api.sbInvalidate != NULL) {
                    (void)s_cm_cv_api.sbInvalidate(sb);
                }
                CFRelease((CFTypeRef)sb);
                if (retained != NULL) {
                    NSInteger totalRot = (ctrl->_videoTrackRotation + cfg.rotation) % 360;
                    if (totalRot != 0 || cfg.mirror) {
                        CGImageRef rawCG = ps_vcam_create_cgimage_from_bgra_pixel_buffer(retained);
                        if (rawCG != NULL) {
                            CGImageRef xfCG = ps_vcam_create_transformed_cgimage(rawCG, totalRot, cfg.mirror);
                            CGImageRelease(rawCG);
                            if (xfCG != NULL) {
                                void *xfPB = ps_vcam_create_bgra_pixel_buffer(xfCG);
                                CGImageRelease(xfCG);
                                if (xfPB != NULL) {
                                    s_cm_cv_api.pbRelease(retained);
                                    retained = xfPB;
                                }
                            }
                        }
                    }
                    resultPB = retained;
                    break;
                }
            }
            needRebuild = YES;
        }
    } @finally {
        pt_leave_internal_scope();
    }
    return resultPB;
}

static uint32_t ps_vcam_requested_pixel_format(id videoOutput) {
    SEL settingsSel = sel_registerName("videoSettings");
    if ([videoOutput respondsToSelector:settingsSel]) {
        NSDictionary *vs = ((NSDictionary *(*)(id, SEL))objc_msgSend)(videoOutput, settingsSel);
        if ([vs isKindOfClass:[NSDictionary class]]) {
            id val = vs[@"PixelFormatType"];
            if ([val isKindOfClass:[NSArray class]]) {
                for (id item in (NSArray *)val) {
                    if ([item respondsToSelector:@selector(unsignedIntValue)]) {
                        uint32_t fmt = [item unsignedIntValue];
                        if (fmt == kPTPixelFormat420f || fmt == kPTPixelFormat420v || fmt == kPTPixelFormatBGRA) {
                            return fmt;
                        }
                    }
                }
            } else if ([val respondsToSelector:@selector(unsignedIntValue)]) {
                uint32_t fmt = [val unsignedIntValue];
                if (fmt == kPTPixelFormat420f || fmt == kPTPixelFormat420v || fmt == kPTPixelFormatBGRA) {
                    return fmt;
                }
            }
        }
    }
    return kPTPixelFormat420v;
}

static void *ps_vcam_copy_pooled_pb(PSVirtualSessionController *ctrl, void *srcPB, uint32_t fmt) {
    if (srcPB == NULL || !s_cm_cv_api.resolved ||
        s_cm_cv_api.pbWidth == NULL || s_cm_cv_api.pbHeight == NULL) {
        return NULL;
    }
    size_t w = s_cm_cv_api.pbWidth(srcPB);
    size_t h = s_cm_cv_api.pbHeight(srcPB);
    if (w < 2U || h < 2U) {
        return NULL;
    }
    void *dstPB = NULL;
    if (s_cm_cv_api.poolCreate != NULL && s_cm_cv_api.poolCreatePB != NULL && ctrl != nil) {
        size_t slotIdx = (fmt == kPTPixelFormatBGRA) ? 0U : ((fmt == kPTPixelFormat420v) ? 1U : 2U);
        os_unfair_lock_lock(&ctrl->_lock);
        if (ctrl->_pbPools[slotIdx] == NULL ||
            ctrl->_pbPoolW[slotIdx] != w ||
            ctrl->_pbPoolH[slotIdx] != h ||
            ctrl->_pbPoolFmt[slotIdx] != fmt) {
            if (ctrl->_pbPools[slotIdx] != NULL && s_cm_cv_api.poolRelease != NULL) {
                s_cm_cv_api.poolRelease(ctrl->_pbPools[slotIdx]);
                ctrl->_pbPools[slotIdx] = NULL;
            }
            NSDictionary *pbAttrs = @{
                @"PixelFormatType": @(fmt),
                @"Width": @(w),
                @"Height": @(h),
                @"IOSurfaceProperties": @{},
                @"MetalCompatibility": @YES,
                @"CGImageCompatibility": @YES,
                @"CGBitmapContextCompatibility": @YES,
            };
            NSDictionary *poolAttrs = @{ @"MinimumBufferCount": @(4) };
            void *newPool = NULL;
            if (s_cm_cv_api.poolCreate(kCFAllocatorDefault,
                                       (__bridge CFDictionaryRef)poolAttrs,
                                       (__bridge CFDictionaryRef)pbAttrs,
                                       &newPool) == 0 && newPool != NULL) {
                ctrl->_pbPools[slotIdx] = newPool;
                ctrl->_pbPoolW[slotIdx] = w;
                ctrl->_pbPoolH[slotIdx] = h;
                ctrl->_pbPoolFmt[slotIdx] = fmt;
            }
        }
        void *pool = ctrl->_pbPools[slotIdx];
        if (pool != NULL && s_cm_cv_api.poolCreatePB(kCFAllocatorDefault, pool, &dstPB) != 0) {
            dstPB = NULL;
        }
        os_unfair_lock_unlock(&ctrl->_lock);
    }
    if (dstPB == NULL) {
        NSDictionary *pbAttrs = @{
            @"IOSurfaceProperties": @{},
            @"MetalCompatibility": @YES,
            @"CGImageCompatibility": @YES,
            @"CGBitmapContextCompatibility": @YES,
        };
        if (s_cm_cv_api.pbCreate(NULL, w, h, fmt, (__bridge CFDictionaryRef)pbAttrs, &dstPB) != 0 || dstPB == NULL) {
            return NULL;
        }
    }
    if (s_cm_cv_api.pbLock(srcPB, 1ULL) != 0) {
        s_cm_cv_api.pbRelease(dstPB);
        return NULL;
    }
    if (s_cm_cv_api.pbLock(dstPB, 0ULL) != 0) {
        s_cm_cv_api.pbUnlock(srcPB, 1ULL);
        s_cm_cv_api.pbRelease(dstPB);
        return NULL;
    }
    if (fmt == kPTPixelFormatBGRA) {
        const uint8_t *sp = (const uint8_t *)s_cm_cv_api.pbBase(srcPB);
        uint8_t *dp = (uint8_t *)s_cm_cv_api.pbBase(dstPB);
        size_t sBPR = s_cm_cv_api.pbBPR(srcPB);
        size_t dBPR = s_cm_cv_api.pbBPR(dstPB);
        size_t copyBytes = (sBPR < dBPR) ? sBPR : dBPR;
        if (copyBytes > w * 4U) copyBytes = w * 4U;
        if (sp != NULL && dp != NULL) {
            for (size_t r = 0U; r < h; r++) {
                memcpy(dp + r * dBPR, sp + r * sBPR, copyBytes);
            }
        }
    } else if (s_cm_cv_api.pbPlaneBase != NULL && s_cm_cv_api.pbPlaneBPR != NULL) {
        const uint8_t *sy = (const uint8_t *)s_cm_cv_api.pbPlaneBase(srcPB, 0U);
        uint8_t *dy = (uint8_t *)s_cm_cv_api.pbPlaneBase(dstPB, 0U);
        size_t syBPR = s_cm_cv_api.pbPlaneBPR(srcPB, 0U);
        size_t dyBPR = s_cm_cv_api.pbPlaneBPR(dstPB, 0U);
        size_t yCopy = (syBPR < dyBPR) ? syBPR : dyBPR;
        if (yCopy > w) yCopy = w;
        if (sy != NULL && dy != NULL) {
            for (size_t r = 0U; r < h; r++) {
                memcpy(dy + r * dyBPR, sy + r * syBPR, yCopy);
            }
        }
        const uint8_t *suv = (const uint8_t *)s_cm_cv_api.pbPlaneBase(srcPB, 1U);
        uint8_t *duv = (uint8_t *)s_cm_cv_api.pbPlaneBase(dstPB, 1U);
        size_t suvBPR = s_cm_cv_api.pbPlaneBPR(srcPB, 1U);
        size_t duvBPR = s_cm_cv_api.pbPlaneBPR(dstPB, 1U);
        size_t uvCopy = (suvBPR < duvBPR) ? suvBPR : duvBPR;
        if (uvCopy > ((w + 1U) & ~1UL)) uvCopy = ((w + 1U) & ~1UL);
        size_t uvH = h / 2U;
        if (suv != NULL && duv != NULL) {
            for (size_t r = 0U; r < uvH; r++) {
                memcpy(duv + r * duvBPR, suv + r * suvBPR, uvCopy);
            }
        }
    }
    s_cm_cv_api.pbUnlock(dstPB, 0ULL);
    s_cm_cv_api.pbUnlock(srcPB, 1ULL);
    return dstPB;
}

static pt_cm_time_t ps_vcam_next_host_pts(PSVirtualSessionController *ctrl) {
    int64_t ns = (int64_t)clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (s_cm_cv_api.clockGetHost != NULL && s_cm_cv_api.clockGetTime != NULL) {
        void *clk = s_cm_cv_api.clockGetHost();
        if (clk != NULL) {
            pt_cm_time_t ct = s_cm_cv_api.clockGetTime(clk);
            if (ct.timescale > 0 && (ct.flags & 1U) != 0U) {
                ns = (int64_t)((__int128)ct.value * 1000000000LL / (__int128)ct.timescale);
            }
        }
    }
    if (ctrl != nil) {
        os_unfair_lock_lock(&ctrl->_lock);
        if (ns <= ctrl->_lastPtsNs) {
            ns = ctrl->_lastPtsNs + 1000LL;
        }
        ctrl->_lastPtsNs = ns;
        os_unfair_lock_unlock(&ctrl->_lock);
    }
    return (pt_cm_time_t){ ns, 1000000000, 1U, 0 };
}

static void ps_vcam_update_preview_layers(NSArray *layers, CGImageRef cgImg, BOOL active) {
    if (layers.count == 0) {
        return;
    }
    if (active && cgImg != NULL) {
        CGImageRetain(cgImg);
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        for (id layerObj in layers) {
            if (![layerObj isKindOfClass:[CALayer class]]) {
                continue;
            }
            CALayer *preview = (CALayer *)layerObj;
            CALayer *overlay = objc_getAssociatedObject(preview, &kPSVCamPreviewOverlayKey);
            if (!active || cgImg == NULL) {
                overlay.hidden = YES;
                continue;
            }
            if (overlay == nil) {
                overlay = [CALayer layer];
                overlay.contentsGravity = kCAGravityResizeAspectFill;
                overlay.masksToBounds = YES;
                overlay.zPosition = 100.0;
                [preview addSublayer:overlay];
                objc_setAssociatedObject(preview, &kPSVCamPreviewOverlayKey, overlay, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            overlay.hidden = NO;
            overlay.frame = preview.bounds;
            overlay.contents = (__bridge id)cgImg;
        }
        [CATransaction commit];
        if (active && cgImg != NULL) {
            CGImageRelease(cgImg);
        }
    });
}

static void ps_vcam_emit_tick(id session, PSVirtualSessionController *ctrl) {
    pt_vcam_config_data_t cfg = ps_vcam_get_config();
    if ([PTSafeMode isActive] || !cfg.enabled) {
        os_unfair_lock_lock(&ctrl->_lock);
        NSArray *layers = [ctrl->_previewLayers allObjects];
        os_unfair_lock_unlock(&ctrl->_lock);
        ps_vcam_update_preview_layers(layers, NULL, NO);
        return;
    }

    ps_vcam_ensure_cm_cv_api();
    ps_vcam_refresh_media_cache_if_needed(cfg);

    os_unfair_lock_lock(&ctrl->_lock);
    BOOL isRunning = ctrl->_virtuallyRunning;
    NSArray *outputs = isRunning ? [ctrl->_trackedOutputs copy] : nil;
    NSArray *layers = isRunning ? [ctrl->_previewLayers allObjects] : nil;
    uint64_t frameSeq = isRunning ? (++ctrl->_frameCounter) : ctrl->_frameCounter;
    os_unfair_lock_unlock(&ctrl->_lock);
    if (!isRunning) {
        return;
    }

    CGImageRef previewCG = NULL;
    void *videoFramePB = ps_vcam_next_video_pixel_buffer(ctrl, cfg);
    if (videoFramePB != NULL && s_cm_cv_api.pbRetain != NULL) {
        void *snap = s_cm_cv_api.pbRetain(videoFramePB);
        os_unfair_lock_lock(&ctrl->_lock);
        if (ctrl->_latestVideoPB != NULL) {
            ps_vcam_release_pb(&ctrl->_latestVideoPB);
        }
        ctrl->_latestVideoPB = snap;
        os_unfair_lock_unlock(&ctrl->_lock);
    }
    if (layers.count > 0 && videoFramePB != NULL) {
        previewCG = ps_vcam_create_cgimage_from_bgra_pixel_buffer(videoFramePB);
    }
    CGImageRef staticCG = NULL;
    void *fallbackBGRA = ps_vcam_retain_pixel_buffer_for_format(
        kPTPixelFormatBGRA, (layers.count > 0 && previewCG == NULL) ? &staticCG : NULL, NULL
    );
    if (previewCG == NULL) {
        previewCG = staticCG;
    } else if (staticCG != NULL) {
        CGImageRelease(staticCG);
    }

    ps_vcam_update_preview_layers(layers, previewCG, YES);
    if (previewCG != NULL) {
        CGImageRelease(previewCG);
    }

    void *video420fPB = NULL;
    void *video420vPB = NULL;

    static _Atomic(uintptr_t) s_videoOutCls = 0U;
    static _Atomic(uintptr_t) s_metaOutCls = 0U;
    Class videoOutCls = ps_vcam_cached_class(&s_videoOutCls, "AVCaptureVideoDataOutput");
    Class metaOutCls = ps_vcam_cached_class(&s_metaOutCls, "AVCaptureMetadataOutput");
    NSInteger fps = (cfg.fps > 0) ? cfg.fps : 15;
    pt_cm_time_t hostPTS = ps_vcam_next_host_pts(ctrl);
    pt_cm_timing_info_t timing;
    timing.duration.value = 600 / fps;
    timing.duration.timescale = 600;
    timing.duration.flags = 1U;
    timing.duration.epoch = 0;
    timing.presentationTimeStamp = hostPTS;
    timing.decodeTimeStamp.value = 0;
    timing.decodeTimeStamp.timescale = 0;
    timing.decodeTimeStamp.flags = 0U;
    timing.decodeTimeStamp.epoch = 0;

    for (id output in outputs) {
        if (videoOutCls != Nil && [output isKindOfClass:videoOutCls]) {
            id del = ps_vcam_get_weak_assoc(output, &kPSVCamVideoDelegateKey);
            dispatch_queue_t q = objc_getAssociatedObject(output, &kPSVCamVideoQueueKey);
            SEL didOutSel = sel_registerName("captureOutput:didOutputSampleBuffer:fromConnection:");
            if (del == nil || q == nil || ![del respondsToSelector:didOutSel] || !s_cm_cv_api.resolved) {
                continue;
            }
            uint32_t fmt = ps_vcam_requested_pixel_format(output);
            uint32_t actualFmt = fmt;
            void *pb = NULL;
            void *srcPB = NULL;
            if (videoFramePB != NULL) {
                if (fmt == kPTPixelFormatBGRA) {
                    srcPB = s_cm_cv_api.pbRetain(videoFramePB);
                } else if (fmt == kPTPixelFormat420f || fmt == kPTPixelFormat420v) {
                    void *converted = ps_vcam_get_or_make_420(
                        videoFramePB, (fmt == kPTPixelFormat420f) ? &video420fPB : &video420vPB, fmt);
                    if (converted != NULL) {
                        srcPB = s_cm_cv_api.pbRetain(converted);
                    }
                }
            }
            if (srcPB == NULL) {
                srcPB = ps_vcam_retain_pixel_buffer_for_format(fmt, NULL, &actualFmt);
            }
            if (srcPB == NULL && fallbackBGRA != NULL) {
                srcPB = s_cm_cv_api.pbRetain(fallbackBGRA);
                actualFmt = kPTPixelFormatBGRA;
            }
            if (srcPB == NULL) {
                continue;
            }
            pb = ps_vcam_copy_pooled_pb(ctrl, srcPB, actualFmt);
            s_cm_cv_api.pbRelease(srcPB);
            if (pb == NULL) {
                continue;
            }
            size_t pbW = (s_cm_cv_api.pbWidth != NULL) ? s_cm_cv_api.pbWidth(pb) : 0U;
            size_t pbH = (s_cm_cv_api.pbHeight != NULL) ? s_cm_cv_api.pbHeight(pb) : 0U;
            void *fmtDesc = NULL;
            BOOL createdNewFmtDesc = NO;
            if (ctrl->_cachedFmtDesc != NULL &&
                pbW != 0U && pbH != 0U &&
                ctrl->_cachedFmtW == pbW &&
                ctrl->_cachedFmtH == pbH &&
                ctrl->_cachedFmtPixel == actualFmt) {
                fmtDesc = ctrl->_cachedFmtDesc;
            } else if (s_cm_cv_api.fmtCreate(NULL, pb, &fmtDesc) == 0 && fmtDesc != NULL) {
                if (pbW != 0U && pbH != 0U) {
                    if (ctrl->_cachedFmtDesc != NULL) {
                        CFRelease((CFTypeRef)ctrl->_cachedFmtDesc);
                    }
                    ctrl->_cachedFmtDesc = fmtDesc;
                    ctrl->_cachedFmtW = pbW;
                    ctrl->_cachedFmtH = pbH;
                    ctrl->_cachedFmtPixel = actualFmt;
                } else {
                    createdNewFmtDesc = YES;
                }
            }
            if (fmtDesc != NULL) {
                void *sampleBuf = NULL;
                if (s_cm_cv_api.sbCreate(NULL, pb, fmtDesc, &timing, &sampleBuf) == 0 &&
                    sampleBuf != NULL) {
                    id conn = nil;
                    SEL connSel = sel_registerName("connectionWithMediaType:");
                    if ([output respondsToSelector:connSel]) {
                        conn = ((id (*)(id, SEL, NSString *))objc_msgSend)(output, connSel, @"vide");
                    }
                    dispatch_async(q, ^{
                        ((void (*)(id, SEL, id, void *, id))objc_msgSend)(del, didOutSel, output, sampleBuf, conn);
                        CFRelease((CFTypeRef)sampleBuf);
                    });
                }
                if (createdNewFmtDesc) {
                    CFRelease((CFTypeRef)fmtDesc);
                }
            }
            s_cm_cv_api.pbRelease(pb);
        } else if (metaOutCls != Nil && [output isKindOfClass:metaOutCls]) {
            NSInteger metaMod = fmax(1, fps / 3);
            if (metaMod > 1 && ((frameSeq - 1ULL) % (uint64_t)metaMod) != 0ULL) {
                continue;
            }
            NSString *payload = ps_vcam_effective_qr_payload(cfg);
            if (payload.length == 0) {
                continue;
            }
            id del = ps_vcam_get_weak_assoc(output, &kPSVCamMetaDelegateKey);
            dispatch_queue_t q = objc_getAssociatedObject(output, &kPSVCamMetaQueueKey);
            SEL didMetaSel = sel_registerName("captureOutput:didOutputMetadataObjects:fromConnection:");
            if (del == nil || q == nil || ![del respondsToSelector:didMetaSel]) {
                continue;
            }
            NSString *bcType = cfg.detectedBarcodeType ?: @"org.iso.QRCode";
            SEL typesSel = sel_registerName("metadataObjectTypes");
            if ([output respondsToSelector:typesSel]) {
                NSArray *allowedTypes = ((NSArray *(*)(id, SEL))objc_msgSend)(output, typesSel);
                if (allowedTypes.count > 0 && ![allowedTypes containsObject:bcType]) {
                    continue;
                }
            }
            id metaObj = ps_vcam_create_metadata_object(
                bcType, payload, CGRectMake(0.2, 0.2, 0.6, 0.6), nil, hostPTS);
            if (metaObj != nil) {
                id conn = nil;
                SEL connSel = sel_registerName("connectionWithMediaType:");
                if ([output respondsToSelector:connSel]) {
                    conn = ((id (*)(id, SEL, NSString *))objc_msgSend)(output, connSel, @"meta");
                }
                dispatch_async(q, ^{
                    ((void (*)(id, SEL, id, NSArray *, id))objc_msgSend)(del, didMetaSel, output, @[metaObj], conn);
                });
            }
        }
    }

    ps_vcam_release_pb(&video420fPB);
    ps_vcam_release_pb(&video420vPB);
    ps_vcam_release_pb(&videoFramePB);
    ps_vcam_release_pb(&fallbackBGRA);
    (void)session;
}

static void ps_vcam_start_session_timer(id session, PSVirtualSessionController *ctrl) {
    if (session == nil || ctrl == nil) {
        return;
    }
    pt_vcam_config_data_t cfg = ps_vcam_get_config();
    NSInteger fps = (cfg.fps > 0) ? cfg.fps : 15;
    uint64_t intervalNs = (uint64_t)(1000000000ULL / (uint64_t)fps);

    __weak id weakSession = session;
    __weak PSVirtualSessionController *weakCtrl = ctrl;
    os_unfair_lock_lock(&ctrl->_lock);
    if (ctrl->_timer != nil) {
        dispatch_source_cancel(ctrl->_timer);
        ctrl->_timer = nil;
    }
    ctrl->_virtuallyRunning = YES;
    ctrl->_currentFPS = fps;
    dispatch_queue_t q = ctrl->_tickQueue ?: dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
    if (timer != nil) {
        __weak dispatch_source_t weakTimer = timer;
        dispatch_source_set_timer(timer,
                                  dispatch_time(DISPATCH_TIME_NOW, (int64_t)(20 * NSEC_PER_MSEC)),
                                  intervalNs,
                                  intervalNs / 4ULL);
        dispatch_source_set_event_handler(timer, ^{
            id strongSession = weakSession;
            PSVirtualSessionController *strongCtrl = weakCtrl;
            if (strongSession == nil || strongCtrl == nil) {
                dispatch_source_t strongTimer = weakTimer;
                if (strongTimer != nil) {
                    dispatch_source_cancel(strongTimer);
                }
                return;
            }
            ps_vcam_emit_tick(strongSession, strongCtrl);
        });
        dispatch_resume(timer);
        ctrl->_timer = timer;
    }
    os_unfair_lock_unlock(&ctrl->_lock);
}

static void ps_vcam_stop_session_timer(PSVirtualSessionController *ctrl) {
    if (ctrl == nil) {
        return;
    }
    os_unfair_lock_lock(&ctrl->_lock);
    ctrl->_virtuallyRunning = NO;
    if (ctrl->_timer != nil) {
        dispatch_source_cancel(ctrl->_timer);
        ctrl->_timer = nil;
    }
    NSArray *layers = [ctrl->_previewLayers allObjects];
    dispatch_queue_t tickQueue = ctrl->_tickQueue;
    os_unfair_lock_unlock(&ctrl->_lock);
    if (tickQueue != nil) {
        dispatch_async(tickQueue, ^{
            os_unfair_lock_lock(&ctrl->_lock);
            BOOL stopped = !ctrl->_virtuallyRunning;
            os_unfair_lock_unlock(&ctrl->_lock);
            if (stopped) {
                ctrl->_assetReader = nil;
                ctrl->_assetOutput = nil;
            }
        });
    }
    ps_vcam_update_preview_layers(layers, NULL, NO);
}

__attribute__((visibility("hidden")))
@interface PSSwizzleHooks (PlayShadowVirtualCamFeed)
- (id) pm_ps_vcam_initWithSession:(id)session __attribute__((objc_method_family(init)));
@end

@implementation PSSwizzleHooks (PlayShadowVirtualCamFeed)

- (BOOL) pm_ps_vcam_canAddInput:(id)input {
    if (input != nil && object_getClass(input) == ps_vcam_get_input_class()) {
        return YES;
    }
    return [self pm_ps_vcam_canAddInput:input];
}

- (void) pm_ps_vcam_addInput:(id)input {
    if (input != nil && object_getClass(input) == ps_vcam_get_input_class()) {
        PSVirtualSessionController *ctrl = ps_vcam_session_ctrl(self, YES);
        os_unfair_lock_lock(&ctrl->_lock);
        if (![ctrl->_virtualInputs containsObject:input]) {
            [ctrl->_virtualInputs addObject:input];
        }
        os_unfair_lock_unlock(&ctrl->_lock);
        return;
    }
    [self pm_ps_vcam_addInput:input];
}

- (void) pm_ps_vcam_removeInput:(id)input {
    if (input != nil && object_getClass(input) == ps_vcam_get_input_class()) {
        PSVirtualSessionController *ctrl = ps_vcam_session_ctrl(self, NO);
        if (ctrl != nil) {
            os_unfair_lock_lock(&ctrl->_lock);
            [ctrl->_virtualInputs removeObject:input];
            os_unfair_lock_unlock(&ctrl->_lock);
        }
        return;
    }
    [self pm_ps_vcam_removeInput:input];
}

- (NSArray *) pm_ps_vcam_inputs {
    NSArray *orig = [self pm_ps_vcam_inputs];
    PSVirtualSessionController *ctrl = ps_vcam_session_ctrl(self, NO);
    if (ctrl == nil) {
        return orig;
    }
    os_unfair_lock_lock(&ctrl->_lock);
    NSArray *vInputs = [ctrl->_virtualInputs copy];
    os_unfair_lock_unlock(&ctrl->_lock);
    if (vInputs.count == 0) {
        return orig;
    }
    return orig.count > 0 ? [orig arrayByAddingObjectsFromArray:vInputs] : vInputs;
}

- (BOOL) pm_ps_vcam_canAddOutput:(id)output {
    if (output != nil && ps_vcam_session_should_intercept(self, ps_vcam_session_ctrl(self, NO))) {
        return YES;
    }
    return [self pm_ps_vcam_canAddOutput:output];
}

- (void) pm_ps_vcam_addOutput:(id)output {
    if (output != nil) {
        PSVirtualSessionController *ctrl = ps_vcam_session_ctrl(self, YES);
        os_unfair_lock_lock(&ctrl->_lock);
        if (![ctrl->_trackedOutputs containsObject:output]) {
            [ctrl->_trackedOutputs addObject:output];
        }
        BOOL hasVirtualInput = (ctrl->_virtualInputs.count > 0);
        os_unfair_lock_unlock(&ctrl->_lock);
        ps_vcam_set_weak_assoc(output, &kPSVCamOutputSessionKey, self);
        if (hasVirtualInput && !ps_vcam_is_audio_output(output)) {
            objc_setAssociatedObject(output, &kPSVCamOutputInRealSessionKey, @NO, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            return;
        }
        objc_setAssociatedObject(output, &kPSVCamOutputInRealSessionKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    [self pm_ps_vcam_addOutput:output];
}

- (void) pm_ps_vcam_removeOutput:(id)output {
    if (output != nil) {
        PSVirtualSessionController *ctrl = ps_vcam_session_ctrl(self, NO);
        BOOL hasVirtualInput = NO;
        if (ctrl != nil) {
            os_unfair_lock_lock(&ctrl->_lock);
            [ctrl->_trackedOutputs removeObject:output];
            hasVirtualInput = (ctrl->_virtualInputs.count > 0);
            os_unfair_lock_unlock(&ctrl->_lock);
        }
        NSNumber *inReal = objc_getAssociatedObject(output, &kPSVCamOutputInRealSessionKey);
        BOOL wasAddedReal = (inReal != nil) ? [inReal boolValue] : !(hasVirtualInput && !ps_vcam_is_audio_output(output));
        objc_setAssociatedObject(output, &kPSVCamOutputInRealSessionKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        ps_vcam_set_weak_assoc(output, &kPSVCamOutputSessionKey, nil);
        if (!wasAddedReal) {
            return;
        }
    }
    [self pm_ps_vcam_removeOutput:output];
}

- (NSArray *) pm_ps_vcam_outputs {
    NSArray *orig = [self pm_ps_vcam_outputs];
    PSVirtualSessionController *ctrl = ps_vcam_session_ctrl(self, NO);
    if (ctrl == nil) {
        return orig;
    }
    os_unfair_lock_lock(&ctrl->_lock);
    NSArray *tracked = [ctrl->_trackedOutputs copy];
    os_unfair_lock_unlock(&ctrl->_lock);
    if (tracked.count == 0) {
        return orig;
    }
    NSMutableArray *merged = orig ? [orig mutableCopy] : [NSMutableArray array];
    for (id o in tracked) {
        if (![merged containsObject:o]) {
            [merged addObject:o];
        }
    }
    return [merged copy];
}

static void ps_vcam_post_session_notification(const char *symName, NSString *fallbackName, id session) {
    NSString *name = fallbackName;
    NSString * __unsafe_unretained const *sym =
        (NSString * __unsafe_unretained const *)dlsym(RTLD_DEFAULT, symName);
    if (sym != NULL && *sym != nil && [*sym isKindOfClass:[NSString class]]) {
        name = *sym;
    }
    [[NSNotificationCenter defaultCenter] postNotificationName:name object:session];
}

- (void) pm_ps_vcam_startRunning {
    PSVirtualSessionController *ctrl = ps_vcam_session_ctrl(self, YES);
    if (ps_vcam_session_should_intercept(self, ctrl)) {
        BOOL hasAudio = ps_vcam_session_has_real_audio(self, ctrl);
        os_unfair_lock_lock(&ctrl->_lock);
        ctrl->_realRunningForAudio = hasAudio;
        os_unfair_lock_unlock(&ctrl->_lock);
        ps_vcam_start_session_timer(self, ctrl);
        if (hasAudio) {
            [self pm_ps_vcam_startRunning];
        } else {
            ps_vcam_post_session_notification("AVCaptureSessionDidStartRunningNotification",
                                               @"AVCaptureSessionDidStartRunningNotification", self);
        }
        return;
    }
    [self pm_ps_vcam_startRunning];
}

- (void) pm_ps_vcam_stopRunning {
    PSVirtualSessionController *ctrl = ps_vcam_session_ctrl(self, NO);
    BOOL wasVirtual = NO;
    BOOL wasAudio = NO;
    if (ctrl != nil) {
        os_unfair_lock_lock(&ctrl->_lock);
        wasVirtual = ctrl->_virtuallyRunning;
        wasAudio = ctrl->_realRunningForAudio;
        ctrl->_realRunningForAudio = NO;
        os_unfair_lock_unlock(&ctrl->_lock);
        ps_vcam_stop_session_timer(ctrl);
    }
    if (wasVirtual) {
        if (wasAudio) {
            [self pm_ps_vcam_stopRunning];
        } else {
            ps_vcam_post_session_notification("AVCaptureSessionDidStopRunningNotification",
                                               @"AVCaptureSessionDidStopRunningNotification", self);
        }
        return;
    }
    [self pm_ps_vcam_stopRunning];
}

- (BOOL) pm_ps_vcam_isRunning {
    PSVirtualSessionController *ctrl = ps_vcam_session_ctrl(self, NO);
    if (ctrl != nil) {
        os_unfair_lock_lock(&ctrl->_lock);
        BOOL running = ctrl->_virtuallyRunning;
        os_unfair_lock_unlock(&ctrl->_lock);
        if (running) {
            return YES;
        }
    }
    return [self pm_ps_vcam_isRunning];
}

- (void *) pm_ps_vcam_synchronizationClock {
    void *clk = [self pm_ps_vcam_synchronizationClock];
    if (clk == NULL && ps_vcam_session_should_intercept(self, ps_vcam_session_ctrl(self, NO))) {
        ps_vcam_ensure_cm_cv_api();
        if (s_cm_cv_api.clockGetHost != NULL) {
            return s_cm_cv_api.clockGetHost();
        }
    }
    return clk;
}

- (void *) pm_ps_vcam_masterClock {
    void *clk = [self pm_ps_vcam_masterClock];
    if (clk == NULL && ps_vcam_session_should_intercept(self, ps_vcam_session_ctrl(self, NO))) {
        ps_vcam_ensure_cm_cv_api();
        if (s_cm_cv_api.clockGetHost != NULL) {
            return s_cm_cv_api.clockGetHost();
        }
    }
    return clk;
}

static id ps_vcam_get_or_make_output_virtual_conn(id output, id sess, NSString *mediaType) {
    if (![mediaType isEqualToString:@"vide"] && ![mediaType isEqualToString:@"meta"]) {
        return nil;
    }
    os_unfair_lock_lock(&s_vcam_assoc_lock);
    NSMutableDictionary *map = objc_getAssociatedObject(output, &kPSVCamOutputConnMapKey);
    if (map == nil) {
        map = [NSMutableDictionary dictionary];
        objc_setAssociatedObject(output, &kPSVCamOutputConnMapKey, map, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    id conn = map[mediaType];
    os_unfair_lock_unlock(&s_vcam_assoc_lock);
    if (conn == nil) {
        id created = ps_vcam_create_virtual_connection(sess, output, nil);
        if (created != nil) {
            os_unfair_lock_lock(&s_vcam_assoc_lock);
            conn = map[mediaType];
            if (conn == nil) {
                map[mediaType] = created;
                conn = created;
            }
            os_unfair_lock_unlock(&s_vcam_assoc_lock);
        }
    }
    return conn;
}

- (id) pm_ps_vcam_output_connectionWithMediaType:(NSString *)mediaType {
    id sess = ps_vcam_get_weak_assoc(self, &kPSVCamOutputSessionKey);
    PSVirtualSessionController *ctrl = ps_vcam_session_ctrl(sess, NO);
    if (ps_vcam_ctrl_has_virtual_inputs(ctrl)) {
        return ps_vcam_get_or_make_output_virtual_conn(self, sess, mediaType);
    }
    id orig = [self pm_ps_vcam_output_connectionWithMediaType:mediaType];
    if (orig != nil) return orig;
    if (sess == nil || !ps_vcam_session_should_intercept(sess, ctrl)) {
        return nil;
    }
    return ps_vcam_get_or_make_output_virtual_conn(self, sess, mediaType);
}

- (NSArray *) pm_ps_vcam_output_connections {
    id sess = ps_vcam_get_weak_assoc(self, &kPSVCamOutputSessionKey);
    PSVirtualSessionController *ctrl = ps_vcam_session_ctrl(sess, NO);
    if (!ps_vcam_ctrl_has_virtual_inputs(ctrl)) {
        NSArray *orig = [self pm_ps_vcam_output_connections];
        if (orig.count > 0) return orig;
    }
    if (sess == nil || !ps_vcam_session_should_intercept(sess, ctrl)) {
        return @[];
    }
    if (ps_vcam_is_video_output(self)) {
        NSString *mt = [NSStringFromClass([self class]) rangeOfString:@"Metadata"].location != NSNotFound ? @"meta" : @"vide";
        id conn = ps_vcam_get_or_make_output_virtual_conn(self, sess, mt);
        return conn ? @[conn] : @[];
    }
    return @[];
}

- (void) pm_ps_vcam_setSampleBufferDelegate:(id)sampleBufferDelegate queue:(dispatch_queue_t)queue {
    ps_vcam_set_weak_assoc(self, &kPSVCamVideoDelegateKey, sampleBufferDelegate);
    objc_setAssociatedObject(self, &kPSVCamVideoQueueKey, queue, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    id forwardTarget = sampleBufferDelegate;
    if (sampleBufferDelegate != nil) {
        PSVCamRealDelegateFilter *proxy = [[PSVCamRealDelegateFilter alloc] init];
        proxy.output = self;
        proxy.realDelegate = sampleBufferDelegate;
        objc_setAssociatedObject(self, &kPSVCamRealFilterProxyKey, proxy, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        forwardTarget = proxy;
    } else {
        objc_setAssociatedObject(self, &kPSVCamRealFilterProxyKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    [self pm_ps_vcam_setSampleBufferDelegate:forwardTarget queue:queue];
}

- (id) pm_ps_vcam_sampleBufferDelegate {
    id orig = [self pm_ps_vcam_sampleBufferDelegate];
    if ([orig isKindOfClass:[PSVCamRealDelegateFilter class]]) {
        return ((PSVCamRealDelegateFilter *)orig).realDelegate;
    }
    return orig;
}

- (NSArray *) pm_ps_vcam_availableVideoCVPixelFormatTypes {
    NSArray *orig = [self pm_ps_vcam_availableVideoCVPixelFormatTypes];
    if (orig.count > 0) return orig;
    return @[ @(kPTPixelFormat420v), @(kPTPixelFormat420f), @(kPTPixelFormatBGRA) ];
}

- (void) pm_ps_vcam_setMetadataObjectsDelegate:(id)objectsDelegate queue:(dispatch_queue_t)objectsCallbackQueue {
    ps_vcam_set_weak_assoc(self, &kPSVCamMetaDelegateKey, objectsDelegate);
    objc_setAssociatedObject(self, &kPSVCamMetaQueueKey, objectsCallbackQueue, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    id forwardTarget = objectsDelegate;
    if (objectsDelegate != nil) {
        PSVCamRealDelegateFilter *proxy = [[PSVCamRealDelegateFilter alloc] init];
        proxy.output = self;
        proxy.realDelegate = objectsDelegate;
        objc_setAssociatedObject(self, &kPSVCamRealFilterProxyKey, proxy, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        forwardTarget = proxy;
    } else {
        objc_setAssociatedObject(self, &kPSVCamRealFilterProxyKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    [self pm_ps_vcam_setMetadataObjectsDelegate:forwardTarget queue:objectsCallbackQueue];
}

- (id) pm_ps_vcam_metadataObjectsDelegate {
    id orig = [self pm_ps_vcam_metadataObjectsDelegate];
    if ([orig isKindOfClass:[PSVCamRealDelegateFilter class]]) {
        return ((PSVCamRealDelegateFilter *)orig).realDelegate;
    }
    return orig;
}

- (NSArray *) pm_ps_vcam_availableMetadataObjectTypes {
    NSArray *orig = [self pm_ps_vcam_availableMetadataObjectTypes];
    id sess = ps_vcam_get_weak_assoc(self, &kPSVCamOutputSessionKey);
    PSVirtualSessionController *ctrl = ps_vcam_session_ctrl(sess, NO);
    if (orig.count > 0 && !ps_vcam_ctrl_has_virtual_inputs(ctrl)) {
        return orig;
    }
    pt_vcam_config_data_t cfg = ps_vcam_get_config();
    NSMutableArray *types = [NSMutableArray arrayWithArray:@[
        @"org.iso.QRCode", @"org.gs1.EAN-13", @"org.gs1.EAN-8", @"org.gs1.UPC-E",
        @"org.iso.Code128", @"org.iso.Code39", @"org.iso.PDF417", @"org.iso.Aztec", @"org.iso.DataMatrix"
    ]];
    if (cfg.detectedBarcodeType.length > 0 && ![types containsObject:cfg.detectedBarcodeType]) {
        [types addObject:cfg.detectedBarcodeType];
    }
    return orig.count > 0 ? orig : [types copy];
}

- (NSArray *) pm_ps_vcam_metadataObjectTypes {
    NSArray *stored = objc_getAssociatedObject(self, &kPSVCamMetaAllowedTypesKey);
    id sess = ps_vcam_get_weak_assoc(self, &kPSVCamOutputSessionKey);
    PSVirtualSessionController *ctrl = ps_vcam_session_ctrl(sess, NO);
    if (stored != nil && ctrl != nil) {
        os_unfair_lock_lock(&ctrl->_lock);
        BOOL intercepting = (ctrl->_virtualInputs.count > 0 || ctrl->_virtuallyRunning);
        os_unfair_lock_unlock(&ctrl->_lock);
        if (intercepting) {
            return stored;
        }
    }
    NSArray *orig = [self pm_ps_vcam_metadataObjectTypes];
    return orig ?: (stored ?: @[]);
}

- (void) pm_ps_vcam_setMetadataObjectTypes:(NSArray *)types {
    objc_setAssociatedObject(self, &kPSVCamMetaAllowedTypesKey, types ?: @[], OBJC_ASSOCIATION_COPY_NONATOMIC);
    id sess = ps_vcam_get_weak_assoc(self, &kPSVCamOutputSessionKey);
    PSVirtualSessionController *ctrl = ps_vcam_session_ctrl(sess, NO);
    if (ps_vcam_ctrl_has_virtual_inputs(ctrl)) {
        return; // Output wasn't added to real AVCaptureSession; calling real setter would throw
    }
    NSArray *realAvail = [self pm_ps_vcam_availableMetadataObjectTypes];
    NSMutableArray *subset = [NSMutableArray array];
    for (id t in types) {
        if ([realAvail containsObject:t]) [subset addObject:t];
    }
    @try {
        [self pm_ps_vcam_setMetadataObjectTypes:[subset copy]];
    } @catch (NSException *ex) {
        (void)ex;
    }
}

- (void) pm_ps_vcam_capturePhotoWithSettings:(id)settings delegate:(id)delegate {
    id session = ps_vcam_get_weak_assoc(self, &kPSVCamOutputSessionKey);
    PSVirtualSessionController *ctrl = ps_vcam_session_ctrl(session, NO);
    pt_vcam_config_data_t cfg = ps_vcam_get_config();
    if (![PTSafeMode isActive] && cfg.enabled &&
        (session == nil || ps_vcam_session_should_intercept(session, ctrl))) {
        ps_vcam_refresh_media_cache_if_needed(cfg);
        void *pb = NULL;
        CGImageRef cgImg = NULL;
        NSData *jpeg = nil;
        if (cfg.sourceType == 2 && ctrl != nil) {
            os_unfair_lock_lock(&ctrl->_lock);
            void *snap = ctrl->_latestVideoPB;
            if (snap != NULL && s_cm_cv_api.pbRetain != NULL) {
                pb = s_cm_cv_api.pbRetain(snap);
            }
            os_unfair_lock_unlock(&ctrl->_lock);
            if (pb != NULL) {
                cgImg = ps_vcam_create_cgimage_from_bgra_pixel_buffer(pb);
                if (cgImg != NULL) {
                    UIImage *ui = [UIImage imageWithCGImage:cgImg];
                    jpeg = ui ? UIImageJPEGRepresentation(ui, 0.92) : nil;
                }
            }
        }
        if (pb == NULL) {
            os_unfair_lock_lock(&s_vcam_media_lock);
            jpeg = s_vcam_cached_jpeg;
            cgImg = s_vcam_cached_cgimg != NULL ? CGImageRetain(s_vcam_cached_cgimg) : NULL;
            pb = (s_vcam_pb_bgra != NULL && s_cm_cv_api.pbRetain != NULL)
                ? s_cm_cv_api.pbRetain(s_vcam_pb_bgra)
                : NULL;
            os_unfair_lock_unlock(&s_vcam_media_lock);
        }

        int32_t w = (pb != NULL && s_cm_cv_api.pbWidth != NULL) ? (int32_t)s_cm_cv_api.pbWidth(pb) : 1280;
        int32_t h = (pb != NULL && s_cm_cv_api.pbHeight != NULL) ? (int32_t)s_cm_cv_api.pbHeight(pb) : 720;
        id resolved = ps_vcam_create_resolved_settings(settings, w, h);
        pt_cm_time_t pts = ps_vcam_next_host_pts(ctrl);
        id photo = ps_vcam_create_photo_object(resolved, jpeg, cgImg, pb, pts);
        if (cgImg != NULL) {
            CGImageRelease(cgImg);
        }
        ps_vcam_release_pb(&pb);
        if (delegate != nil && photo != nil) {
            id strongDelegate = delegate;
            dispatch_async(dispatch_get_main_queue(), ^{
                SEL willBeginSel = sel_registerName("captureOutput:willBeginCaptureForResolvedSettings:");
                SEL willCapSel = sel_registerName("captureOutput:willCapturePhotoForResolvedSettings:");
                SEL didCapSel = sel_registerName("captureOutput:didCapturePhotoForResolvedSettings:");
                SEL finProcSel = sel_registerName("captureOutput:didFinishProcessingPhoto:error:");
                SEL finCapSel = sel_registerName("captureOutput:didFinishCaptureForResolvedSettings:error:");
                if ([strongDelegate respondsToSelector:willBeginSel]) {
                    ((void (*)(id, SEL, id, id))objc_msgSend)(strongDelegate, willBeginSel, self, resolved);
                }
                if ([strongDelegate respondsToSelector:willCapSel]) {
                    ((void (*)(id, SEL, id, id))objc_msgSend)(strongDelegate, willCapSel, self, resolved);
                }
                if ([strongDelegate respondsToSelector:didCapSel]) {
                    ((void (*)(id, SEL, id, id))objc_msgSend)(strongDelegate, didCapSel, self, resolved);
                }
                if ([strongDelegate respondsToSelector:finProcSel]) {
                    ((void (*)(id, SEL, id, id, NSError *))objc_msgSend)(strongDelegate, finProcSel, self, photo, nil);
                }
                if ([strongDelegate respondsToSelector:finCapSel]) {
                    ((void (*)(id, SEL, id, id, NSError *))objc_msgSend)(strongDelegate, finCapSel, self, resolved, nil);
                }
            });
            return;
        }
    }
    [self pm_ps_vcam_capturePhotoWithSettings:settings delegate:delegate];
}

static void ps_vcam_track_preview_layer(id session, id layer) {
    if (layer != nil && session != nil) {
        PSVirtualSessionController *ctrl = ps_vcam_session_ctrl(session, YES);
        os_unfair_lock_lock(&ctrl->_lock);
        [ctrl->_previewLayers addObject:layer];
        os_unfair_lock_unlock(&ctrl->_lock);
    }
}

+ (id) pm_ps_vcam_layerWithSession:(id)session {
    id layer = [self pm_ps_vcam_layerWithSession:session];
    ps_vcam_track_preview_layer(session, layer);
    return layer;
}

- (id) pm_ps_vcam_initWithSession:(id)session __attribute__((objc_method_family(init))) {
    BOOL intercept = (session != nil &&
                      ps_vcam_session_should_intercept(session, ps_vcam_session_ctrl(session, NO)));
    if (intercept) {
        self = [self pm_ps_vcam_initWithSession:nil];
        if (self != nil) {
            ps_vcam_set_weak_assoc(self, &kPSVCamLayerSessionKey, session);
            ps_vcam_track_preview_layer(session, self);
        }
        return self;
    }
    self = [self pm_ps_vcam_initWithSession:session];
    ps_vcam_track_preview_layer(session, self);
    return self;
}

static void ps_vcam_untrack_preview_layer(id session, id layer) {
    if (layer == nil) {
        return;
    }
    if (session != nil) {
        PSVirtualSessionController *ctrl = ps_vcam_session_ctrl(session, NO);
        if (ctrl != nil) {
            os_unfair_lock_lock(&ctrl->_lock);
            [ctrl->_previewLayers removeObject:layer];
            os_unfair_lock_unlock(&ctrl->_lock);
        }
    }
    CALayer *overlay = objc_getAssociatedObject(layer, &kPSVCamPreviewOverlayKey);
    if (overlay != nil) {
        if ([NSThread isMainThread]) {
            overlay.hidden = YES;
        } else {
            dispatch_async(dispatch_get_main_queue(), ^{ overlay.hidden = YES; });
        }
    }
}

- (void) pm_ps_vcam_layer_setSession:(id)session {
    id prevVirt = ps_vcam_get_weak_assoc(self, &kPSVCamLayerSessionKey);
    id prevSess = prevVirt;
    if (prevSess == nil) {
        SEL sessSel = sel_registerName("session");
        if ([self respondsToSelector:sessSel]) {
            prevSess = [self pm_ps_vcam_layer_session];
        }
    }
    if (prevSess != nil && prevSess != session) {
        ps_vcam_untrack_preview_layer(prevSess, self);
    }
    BOOL intercept = (session != nil &&
                      ps_vcam_session_should_intercept(session, ps_vcam_session_ctrl(session, NO)));
    if (intercept) {
        ps_vcam_set_weak_assoc(self, &kPSVCamLayerSessionKey, session);
        [self pm_ps_vcam_layer_setSession:nil];
        ps_vcam_track_preview_layer(session, self);
        return;
    }
    ps_vcam_set_weak_assoc(self, &kPSVCamLayerSessionKey, nil);
    [self pm_ps_vcam_layer_setSession:session];
    ps_vcam_track_preview_layer(session, self);
}

- (id) pm_ps_vcam_layer_session {
    id virtSess = ps_vcam_get_weak_assoc(self, &kPSVCamLayerSessionKey);
    if (virtSess != nil) {
        return virtSess;
    }
    return [self pm_ps_vcam_layer_session];
}

- (id) pm_ps_vcam_layer_connection {
    id orig = [self pm_ps_vcam_layer_connection];
    if (orig != nil) return orig;
    SEL sessSel = sel_registerName("session");
    id sess = [self respondsToSelector:sessSel] ? ((id (*)(id, SEL))objc_msgSend)(self, sessSel) : nil;
    PSVirtualSessionController *ctrl = ps_vcam_session_ctrl(sess, NO);
    if (sess == nil || !ps_vcam_session_should_intercept(sess, ctrl)) {
        return nil;
    }
    id conn = objc_getAssociatedObject(self, &kPSVCamLayerConnKey);
    if (conn == nil) {
        conn = ps_vcam_create_virtual_connection(sess, nil, self);
        if (conn != nil) {
            objc_setAssociatedObject(self, &kPSVCamLayerConnKey, conn, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    }
    return conn;
}

- (id) pm_ps_vcam_layer_transformedMetadataObject:(id)metadataObject {
    if (metadataObject != nil && s_ps_vcam_meta_cls != Nil && object_getClass(metadataObject) == s_ps_vcam_meta_cls) {
        CGRect layerBounds = ((CALayer *)self).bounds;
        CGRect nb = ps_vcam_meta_bounds(metadataObject, NULL);
        CGRect mappedBounds = CGRectMake(nb.origin.x * layerBounds.size.width,
                                         nb.origin.y * layerBounds.size.height,
                                         nb.size.width * layerBounds.size.width,
                                         nb.size.height * layerBounds.size.height);
        NSArray *origCorners = ps_vcam_meta_corners(metadataObject, NULL);
        NSMutableArray *mappedCorners = [NSMutableArray arrayWithCapacity:origCorners.count];
        for (id item in origCorners) {
            CGPoint np = CGPointZero;
            if ([item isKindOfClass:[NSDictionary class]] &&
                CGPointMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)item, &np)) {
                CGPoint mp = CGPointMake(np.x * layerBounds.size.width, np.y * layerBounds.size.height);
                [mappedCorners addObject:(__bridge_transfer NSDictionary *)CGPointCreateDictionaryRepresentation(mp)];
            }
        }
        return ps_vcam_create_metadata_object(ps_vcam_meta_type(metadataObject, NULL),
                                              ps_vcam_meta_stringValue(metadataObject, NULL),
                                              mappedBounds,
                                              [mappedCorners copy],
                                              ps_vcam_meta_time(metadataObject, NULL));
    }
    return [self pm_ps_vcam_layer_transformedMetadataObject:metadataObject];
}

@end

static os_unfair_lock s_vcam_feed_hooks_lock = OS_UNFAIR_LOCK_INIT;
static uint8_t s_vcam_hooks_done_mask = 0;
static _Atomic bool s_vcam_all_feed_hooks_done = false;

__attribute__((visibility("hidden"))) void ps_install_vcam_feed_hooks_if_loaded(void) {
    if (atomic_load_explicit(&s_vcam_all_feed_hooks_done, memory_order_acquire)) {
        return;
    }
    static const ps_swizzle_entry_t kSessEntries[] = {
        { "canAddInput:", "pm_ps_vcam_canAddInput:", NO },
        { "addInput:", "pm_ps_vcam_addInput:", NO },
        { "removeInput:", "pm_ps_vcam_removeInput:", NO },
        { "inputs", "pm_ps_vcam_inputs", NO },
        { "canAddOutput:", "pm_ps_vcam_canAddOutput:", NO },
        { "addOutput:", "pm_ps_vcam_addOutput:", NO },
        { "removeOutput:", "pm_ps_vcam_removeOutput:", NO },
        { "outputs", "pm_ps_vcam_outputs", NO },
        { "startRunning", "pm_ps_vcam_startRunning", NO },
        { "stopRunning", "pm_ps_vcam_stopRunning", NO },
        { "isRunning", "pm_ps_vcam_isRunning", NO },
        { "synchronizationClock", "pm_ps_vcam_synchronizationClock", NO },
        { "masterClock", "pm_ps_vcam_masterClock", NO },
    };
    static const ps_swizzle_entry_t kOutBaseEntries[] = {
        { "connectionWithMediaType:", "pm_ps_vcam_output_connectionWithMediaType:", NO },
        { "connections", "pm_ps_vcam_output_connections", NO },
    };
    static const ps_swizzle_entry_t kVdoEntries[] = {
        { "setSampleBufferDelegate:queue:", "pm_ps_vcam_setSampleBufferDelegate:queue:", NO },
        { "sampleBufferDelegate", "pm_ps_vcam_sampleBufferDelegate", NO },
        { "availableVideoCVPixelFormatTypes", "pm_ps_vcam_availableVideoCVPixelFormatTypes", NO },
    };
    static const ps_swizzle_entry_t kMetaEntries[] = {
        { "setMetadataObjectsDelegate:queue:", "pm_ps_vcam_setMetadataObjectsDelegate:queue:", NO },
        { "metadataObjectsDelegate", "pm_ps_vcam_metadataObjectsDelegate", NO },
        { "availableMetadataObjectTypes", "pm_ps_vcam_availableMetadataObjectTypes", NO },
        { "metadataObjectTypes", "pm_ps_vcam_metadataObjectTypes", NO },
        { "setMetadataObjectTypes:", "pm_ps_vcam_setMetadataObjectTypes:", NO },
    };
    static const ps_swizzle_entry_t kPhotoEntries[] = {
        { "capturePhotoWithSettings:delegate:", "pm_ps_vcam_capturePhotoWithSettings:delegate:", NO },
    };
    static const ps_swizzle_entry_t kPrevEntries[] = {
        { "layerWithSession:", "pm_ps_vcam_layerWithSession:", YES },
        { "initWithSession:", "pm_ps_vcam_initWithSession:", NO },
        { "setSession:", "pm_ps_vcam_layer_setSession:", NO },
        { "session", "pm_ps_vcam_layer_session", NO },
        { "connection", "pm_ps_vcam_layer_connection", NO },
        { "transformedMetadataObjectForMetadataObject:", "pm_ps_vcam_layer_transformedMetadataObject:", NO },
    };
    static const struct {
        uint8_t bit;
        const char *clsName;
        const ps_swizzle_entry_t *entries;
        size_t count;
    } kGroups[] = {
        { 0x01, "AVCaptureSession", kSessEntries, sizeof(kSessEntries) / sizeof(kSessEntries[0]) },
        { 0x02, "AVCaptureOutput", kOutBaseEntries, sizeof(kOutBaseEntries) / sizeof(kOutBaseEntries[0]) },
        { 0x04, "AVCaptureVideoDataOutput", kVdoEntries, sizeof(kVdoEntries) / sizeof(kVdoEntries[0]) },
        { 0x08, "AVCaptureMetadataOutput", kMetaEntries, sizeof(kMetaEntries) / sizeof(kMetaEntries[0]) },
        { 0x10, "AVCapturePhotoOutput", kPhotoEntries, sizeof(kPhotoEntries) / sizeof(kPhotoEntries[0]) },
        { 0x20, "AVCaptureVideoPreviewLayer", kPrevEntries, sizeof(kPrevEntries) / sizeof(kPrevEntries[0]) },
    };

    os_unfair_lock_lock(&s_vcam_feed_hooks_lock);
    for (size_t i = 0; i < sizeof(kGroups) / sizeof(kGroups[0]); i++) {
        if ((s_vcam_hooks_done_mask & kGroups[i].bit) == 0 &&
            ps_swizzle_class_entries(kGroups[i].clsName, kGroups[i].entries, kGroups[i].count)) {
            s_vcam_hooks_done_mask |= kGroups[i].bit;
        }
    }
    BOOL allDone = (s_vcam_hooks_done_mask == 0x3F);
    os_unfair_lock_unlock(&s_vcam_feed_hooks_lock);
    if (allDone) {
        atomic_store_explicit(&s_vcam_all_feed_hooks_done, true, memory_order_release);
    }
}
