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
} pt_cm_cv_api_t;

static pt_cm_cv_api_t s_cm_cv_api;

static void ps_vcam_ensure_cm_cv_api(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        s_cm_cv_api.pbCreate = (pt_cv_pb_create_fn)dlsym(RTLD_DEFAULT, "CVPixelBufferCreate");
        s_cm_cv_api.pbLock = (pt_cv_pb_lock_fn)dlsym(RTLD_DEFAULT, "CVPixelBufferLockBaseAddress");
        s_cm_cv_api.pbUnlock = (pt_cv_pb_unlock_fn)dlsym(RTLD_DEFAULT, "CVPixelBufferUnlockBaseAddress");
        s_cm_cv_api.pbBase = (pt_cv_pb_base_fn)dlsym(RTLD_DEFAULT, "CVPixelBufferGetBaseAddress");
        s_cm_cv_api.pbBPR = (pt_cv_pb_bpr_fn)dlsym(RTLD_DEFAULT, "CVPixelBufferGetBytesPerRow");
        s_cm_cv_api.pbPlaneBase = (pt_cv_pb_plane_base_fn)dlsym(RTLD_DEFAULT, "CVPixelBufferGetBaseAddressOfPlane");
        s_cm_cv_api.pbPlaneBPR = (pt_cv_pb_plane_bpr_fn)dlsym(RTLD_DEFAULT, "CVPixelBufferGetBytesPerRowOfPlane");
        s_cm_cv_api.pbWidth = (pt_cv_pb_dim_fn)dlsym(RTLD_DEFAULT, "CVPixelBufferGetWidth");
        s_cm_cv_api.pbHeight = (pt_cv_pb_dim_fn)dlsym(RTLD_DEFAULT, "CVPixelBufferGetHeight");
        s_cm_cv_api.pbRelease = (pt_cv_pb_rel_fn)dlsym(RTLD_DEFAULT, "CVPixelBufferRelease");
        s_cm_cv_api.pbRetain = (pt_cv_pb_ret_fn)dlsym(RTLD_DEFAULT, "CVPixelBufferRetain");
        s_cm_cv_api.fmtCreate = (pt_cm_fmt_create_fn)dlsym(RTLD_DEFAULT, "CMVideoFormatDescriptionCreateForImageBuffer");
        s_cm_cv_api.sbCreate = (pt_cm_sb_create_fn)dlsym(RTLD_DEFAULT, "CMSampleBufferCreateReadyWithImageBuffer");
        s_cm_cv_api.sbInvalidate = (pt_cm_sb_invalidate_fn)dlsym(RTLD_DEFAULT, "CMSampleBufferInvalidate");
        s_cm_cv_api.sbImageBuffer = (pt_cm_sb_imgbuf_fn)dlsym(RTLD_DEFAULT, "CMSampleBufferGetImageBuffer");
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
static time_t s_vcam_last_check = 0;
static time_t s_vcam_last_mtime_sec = 0;
static long s_vcam_last_mtime_nsec = 0;
static BOOL s_vcam_last_exists = NO;

static pt_vcam_config_data_t ps_vcam_get_config(void) {
    if ([PTSafeMode isActive]) {
        pt_vcam_config_data_t empty = {0};
        return empty;
    }
    time_t now = time(NULL);
    os_unfair_lock_lock(&s_vcam_cfg_lock);
    pt_vcam_config_data_t cached = s_vcam_cfg;
    time_t lastCheck = s_vcam_last_check;
    os_unfair_lock_unlock(&s_vcam_cfg_lock);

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

    os_unfair_lock_lock(&s_vcam_cfg_lock);
    BOOL unchanged = (exists == s_vcam_last_exists &&
                      (!exists || (st.st_mtimespec.tv_sec == s_vcam_last_mtime_sec &&
                                   st.st_mtimespec.tv_nsec == s_vcam_last_mtime_nsec)));
    if (unchanged && s_vcam_cfg.generation > 0ULL) {
        s_vcam_last_check = now;
        cached = s_vcam_cfg;
        os_unfair_lock_unlock(&s_vcam_cfg_lock);
        return cached;
    }
    os_unfair_lock_unlock(&s_vcam_cfg_lock);

    NSDictionary *dict = nil;
    if (exists) {
        pt_enter_internal_scope();
        dict = [NSDictionary dictionaryWithContentsOfFile:plistPath];
        pt_leave_internal_scope();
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
    s_vcam_last_exists = exists;
    if (exists) {
        s_vcam_last_mtime_sec = st.st_mtimespec.tv_sec;
        s_vcam_last_mtime_nsec = st.st_mtimespec.tv_nsec;
    } else {
        s_vcam_last_mtime_sec = 0;
        s_vcam_last_mtime_nsec = 0;
    }
    s_vcam_last_check = now;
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
        @"CGBitmapContextCompatibility": @YES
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
    void *dstPB = NULL;
    if (s_cm_cv_api.pbCreate(NULL, w, h, targetFmt, NULL, &dstPB) != 0 || dstPB == NULL) {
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
                        int b = sRow[c * 4U + 0U];
                        int g = sRow[c * 4U + 1U];
                        int r = sRow[c * 4U + 2U];
                        int u = videoRange
                            ? (((-38 * r - 74 * g + 112 * b + 128) >> 8) + 128)
                            : (((-43 * r - 84 * g + 127 * b + 128) >> 8) + 128);
                        int v = videoRange
                            ? (((112 * r - 94 * g - 18 * b + 128) >> 8) + 128)
                            : (((127 * r - 106 * g - 21 * b + 128) >> 8) + 128);
                        uvRow[c] = ps_clamp_u8(u);
                        uvRow[c + 1U] = ps_clamp_u8(v);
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
                    int u = videoRange
                        ? (((-38 * r - 74 * g + 112 * b + 128) >> 8) + 128)
                        : (((-43 * r - 84 * g + 127 * b + 128) >> 8) + 128);
                    int v = videoRange
                        ? (((112 * r - 94 * g - 18 * b + 128) >> 8) + 128)
                        : (((127 * r - 106 * g - 21 * b + 128) >> 8) + 128);
                    uvRow[col] = ps_clamp_u8(u);
                    uvRow[col + 1U] = ps_clamp_u8(v);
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
    if (s_vcam_pb_bgra != NULL && s_cm_cv_api.pbRelease != NULL) {
        s_cm_cv_api.pbRelease(s_vcam_pb_bgra);
    }
    s_vcam_pb_bgra = bgraPB;
    if (s_vcam_pb_420f != NULL && s_cm_cv_api.pbRelease != NULL) {
        s_cm_cv_api.pbRelease(s_vcam_pb_420f);
    }
    s_vcam_pb_420f = NULL;
    if (s_vcam_pb_420v != NULL && s_cm_cv_api.pbRelease != NULL) {
        s_cm_cv_api.pbRelease(s_vcam_pb_420v);
    }
    s_vcam_pb_420v = NULL;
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
    if (fmt == kPTPixelFormat420f) {
        if (s_vcam_pb_420f == NULL && s_vcam_pb_bgra != NULL) {
            s_vcam_pb_420f = ps_vcam_create_420_from_bgra(s_vcam_pb_bgra, kPTPixelFormat420f);
        }
        if (s_vcam_pb_420f != NULL) {
            selected = s_vcam_pb_420f;
            resolvedFmt = kPTPixelFormat420f;
        }
    } else if (fmt == kPTPixelFormat420v) {
        if (s_vcam_pb_420v == NULL && s_vcam_pb_bgra != NULL) {
            s_vcam_pb_420v = ps_vcam_create_420_from_bgra(s_vcam_pb_bgra, kPTPixelFormat420v);
        }
        if (s_vcam_pb_420v != NULL) {
            selected = s_vcam_pb_420v;
            resolvedFmt = kPTPixelFormat420v;
        }
    }
    void *retained = (selected != NULL) ? s_cm_cv_api.pbRetain(selected) : NULL;
    os_unfair_lock_unlock(&s_vcam_media_lock);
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

// Hidden helper ObjC classes for AVCaptureDeviceInput / Metadata / Photo
static const char kPSVCamInputDeviceKey = 0;
static const char kPSVCamMetaPayloadKey = 0;
static const char kPSVCamMetaTypeKey = 0;
static const char kPSVCamPhotoJPEGKey = 0;
static const char kPSVCamPhotoCGKey = 0;
static const char kPSVCamPhotoPBKey = 0;
static const char kPSVCamPhotoSettingsKey = 0;

static Class s_ps_vcam_input_cls = Nil;
static Class s_ps_vcam_meta_cls = Nil;
static Class s_ps_vcam_photo_cls = Nil;

static id ps_vcam_input_device(id self, SEL _cmd) {
    (void)_cmd;
    return objc_getAssociatedObject(self, &kPSVCamInputDeviceKey);
}

static NSArray *ps_vcam_input_ports(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return @[];
}

extern __attribute__((visibility("hidden"))) void pt_register_hidden_runtime_class_ptr(Class cls);

static Class ps_vcam_input_class(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    Class inputCls = objc_getClass("AVCaptureDeviceInput");
    if (inputCls == Nil) {
        inputCls = objc_getClass("AVCaptureInput");
    }
    return (inputCls != Nil) ? inputCls : [NSObject class];
}

static Class ps_vcam_get_input_class(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class baseCls = objc_getClass("AVCaptureInput");
        if (baseCls == Nil) {
            baseCls = [NSObject class];
        }
        Class cls = objc_allocateClassPair(baseCls, "PSVirtualCaptureDeviceInput", 0);
        if (cls == Nil) {
            s_ps_vcam_input_cls = objc_getClass("PSVirtualCaptureDeviceInput");
            if (s_ps_vcam_input_cls != Nil) {
                pt_register_hidden_runtime_class_ptr(s_ps_vcam_input_cls);
            }
            return;
        }
        IMP initIMP = class_getMethodImplementation([NSObject class], @selector(init));
        if (initIMP != NULL) {
            class_addMethod(cls, @selector(init), initIMP, "@@:");
        }
        class_addMethod(cls, @selector(class), (IMP)ps_vcam_input_class, "#@:");
        class_addMethod(cls, sel_registerName("device"), (IMP)ps_vcam_input_device, "@@:");
        class_addMethod(cls, sel_registerName("ports"), (IMP)ps_vcam_input_ports, "@@:");
        objc_registerClassPair(cls);
        pt_register_hidden_class("PSVirtualCaptureDeviceInput");
        pt_register_hidden_runtime_class_ptr(cls);
        s_ps_vcam_input_cls = cls;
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
    (void)self; (void)_cmd;
    return CGRectMake(0.2, 0.2, 0.6, 0.6);
}

static NSArray *ps_vcam_meta_corners(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return @[
        [NSValue valueWithCGPoint:CGPointMake(0.2, 0.2)],
        [NSValue valueWithCGPoint:CGPointMake(0.8, 0.2)],
        [NSValue valueWithCGPoint:CGPointMake(0.8, 0.8)],
        [NSValue valueWithCGPoint:CGPointMake(0.2, 0.8)]
    ];
}

static pt_cm_time_t ps_vcam_meta_time(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    pt_cm_time_t t = { 0, 1, 1U, 0 };
    return t;
}

static Class ps_vcam_meta_class(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    Class metaCls = objc_getClass("AVMetadataMachineReadableCodeObject");
    if (metaCls == Nil) {
        metaCls = objc_getClass("AVMetadataObject");
    }
    return (metaCls != Nil) ? metaCls : [NSObject class];
}

static Class ps_vcam_get_meta_class(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class baseCls = objc_getClass("AVMetadataMachineReadableCodeObject");
        if (baseCls == Nil) {
            baseCls = objc_getClass("AVMetadataObject");
        }
        if (baseCls == Nil) {
            baseCls = [NSObject class];
        }
        Class cls = objc_allocateClassPair(baseCls, "PSVirtualMetadataObject", 0);
        if (cls == Nil) {
            s_ps_vcam_meta_cls = objc_getClass("PSVirtualMetadataObject");
            if (s_ps_vcam_meta_cls != Nil) {
                pt_register_hidden_runtime_class_ptr(s_ps_vcam_meta_cls);
            }
            return;
        }
        IMP initIMP = class_getMethodImplementation([NSObject class], @selector(init));
        if (initIMP != NULL) {
            class_addMethod(cls, @selector(init), initIMP, "@@:");
        }
        class_addMethod(cls, @selector(class), (IMP)ps_vcam_meta_class, "#@:");
        class_addMethod(cls, sel_registerName("type"), (IMP)ps_vcam_meta_type, "@@:");
        class_addMethod(cls, sel_registerName("stringValue"), (IMP)ps_vcam_meta_stringValue, "@@:");
        class_addMethod(cls, sel_registerName("bounds"), (IMP)ps_vcam_meta_bounds, "{CGRect={CGPoint=dd}{CGSize=dd}}@:");
        class_addMethod(cls, sel_registerName("corners"), (IMP)ps_vcam_meta_corners, "@@:");
        class_addMethod(cls, sel_registerName("time"), (IMP)ps_vcam_meta_time, "{CMTime=qiIq}@:");
        class_addMethod(cls, sel_registerName("duration"), (IMP)ps_vcam_meta_time, "{CMTime=qiIq}@:");
        objc_registerClassPair(cls);
        pt_register_hidden_class("PSVirtualMetadataObject");
        pt_register_hidden_runtime_class_ptr(cls);
        s_ps_vcam_meta_cls = cls;
    });
    return s_ps_vcam_meta_cls;
}

static id ps_vcam_create_metadata_object(NSString *type, NSString *payload) {
    Class cls = ps_vcam_get_meta_class();
    if (cls == Nil || payload.length == 0) {
        return nil;
    }
    id obj = [[cls alloc] init];
    if (obj != nil) {
        objc_setAssociatedObject(obj, &kPSVCamMetaTypeKey, type ?: @"org.iso.QRCode", OBJC_ASSOCIATION_COPY_NONATOMIC);
        objc_setAssociatedObject(obj, &kPSVCamMetaPayloadKey, payload, OBJC_ASSOCIATION_COPY_NONATOMIC);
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

static pt_cm_time_t ps_vcam_photo_timestamp(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    pt_cm_time_t t = { 0, 1, 1U, 0 };
    return t;
}

static Class ps_vcam_photo_class(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    Class photoCls = objc_getClass("AVCapturePhoto");
    return (photoCls != Nil) ? photoCls : [NSObject class];
}

static Class ps_vcam_get_photo_class(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class baseCls = objc_getClass("AVCapturePhoto");
        if (baseCls == Nil) {
            baseCls = [NSObject class];
        }
        Class cls = objc_allocateClassPair(baseCls, "PSVirtualCapturePhoto", 0);
        if (cls == Nil) {
            s_ps_vcam_photo_cls = objc_getClass("PSVirtualCapturePhoto");
            if (s_ps_vcam_photo_cls != Nil) {
                pt_register_hidden_runtime_class_ptr(s_ps_vcam_photo_cls);
            }
            return;
        }
        IMP initIMP = class_getMethodImplementation([NSObject class], @selector(init));
        if (initIMP != NULL) {
            class_addMethod(cls, @selector(init), initIMP, "@@:");
        }
        class_addMethod(cls, @selector(class), (IMP)ps_vcam_photo_class, "#@:");
        class_addMethod(cls, sel_registerName("fileDataRepresentation"), (IMP)ps_vcam_photo_fileData, "@@:");
        class_addMethod(cls, sel_registerName("CGImageRepresentation"), (IMP)ps_vcam_photo_cgImage, "^{CGImage=}@:");
        class_addMethod(cls, sel_registerName("previewCGImageRepresentation"), (IMP)ps_vcam_photo_cgImage, "^{CGImage=}@:");
        class_addMethod(cls, sel_registerName("pixelBuffer"), (IMP)ps_vcam_photo_pixelBuffer, "^{__CVBuffer=}@:");
        class_addMethod(cls, sel_registerName("previewPixelBuffer"), (IMP)ps_vcam_photo_pixelBuffer, "^{__CVBuffer=}@:");
        class_addMethod(cls, sel_registerName("metadata"), (IMP)ps_vcam_photo_metadata, "@@:");
        class_addMethod(cls, sel_registerName("resolvedSettings"), (IMP)ps_vcam_photo_resolvedSettings, "@@:");
        class_addMethod(cls, sel_registerName("isRawPhoto"), (IMP)ps_vcam_photo_isRaw, "B@:");
        class_addMethod(cls, sel_registerName("timestamp"), (IMP)ps_vcam_photo_timestamp, "{CMTime=qiIq}@:");
        objc_registerClassPair(cls);
        pt_register_hidden_class("PSVirtualCapturePhoto");
        pt_register_hidden_runtime_class_ptr(cls);
        s_ps_vcam_photo_cls = cls;
    });
    return s_ps_vcam_photo_cls;
}

static id ps_vcam_create_photo_object(id settings, NSData *jpegData, CGImageRef cgImg, void *pb) {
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
        if (settings != nil) {
            objc_setAssociatedObject(photo, &kPSVCamPhotoSettingsKey, settings, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    }
    return photo;
}

// Per-session controller + video reader state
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

static const char kPSVCamSessionCtrlKey = 0;
static const char kPSVCamVideoDelegateKey = 0;
static const char kPSVCamVideoQueueKey = 0;
static const char kPSVCamMetaDelegateKey = 0;
static const char kPSVCamMetaQueueKey = 0;
static const char kPSVCamPreviewOverlayKey = 0;
static const char kPSVCamOutputSessionKey = 0;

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
    uint64_t _frameCounter;
    NSInteger _currentFPS;
    // Video loop reader
    id _assetReader;
    id _assetOutput;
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
    if (_cachedFmtDesc != NULL) {
        CFRelease((CFTypeRef)_cachedFmtDesc);
        _cachedFmtDesc = NULL;
    }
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
        ctrl = [[PSVirtualSessionController alloc] init];
        objc_setAssociatedObject(session, &kPSVCamSessionCtrlKey, ctrl, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return ctrl;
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
    if (cfg.positionScope == 0) {
        return YES;
    }
    SEL inputsSel = sel_registerName("inputs");
    if ([session respondsToSelector:inputsSel]) {
        NSArray *inputs = ((NSArray *(*)(id, SEL))objc_msgSend)(session, inputsSel);
        SEL devSel = sel_registerName("device");
        SEL posSel = sel_registerName("position");
        for (id inp in inputs) {
            if ([inp respondsToSelector:devSel]) {
                id dev = ((id (*)(id, SEL))objc_msgSend)(inp, devSel);
                if (dev != nil && [dev respondsToSelector:posSel]) {
                    NSInteger pos = ((NSInteger (*)(id, SEL))objc_msgSend)(dev, posSel);
                    if (pos == 0 || pos == cfg.positionScope) {
                        return YES;
                    }
                }
            }
        }
    }
    return (cfg.positionScope == 1 || cfg.positionScope == 0);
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
            if ([val respondsToSelector:@selector(unsignedIntValue)]) {
                uint32_t fmt = [val unsignedIntValue];
                if (fmt == kPTPixelFormat420f || fmt == kPTPixelFormat420v || fmt == kPTPixelFormatBGRA) {
                    return fmt;
                }
            }
        }
    }
    return kPTPixelFormatBGRA;
}

static void ps_vcam_update_preview_layers(NSArray *layers, CGImageRef cgImg, BOOL active) {
    if (layers.count == 0) {
        return;
    }
    if (active && cgImg != NULL) {
        CGImageRetain(cgImg);
    }
    dispatch_async(dispatch_get_main_queue(), ^{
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
    pt_cm_timing_info_t timing;
    timing.duration.value = 600 / fps;
    timing.duration.timescale = 600;
    timing.duration.flags = 1U;
    timing.duration.epoch = 0;
    timing.presentationTimeStamp.value = (int64_t)frameSeq * (600 / fps);
    timing.presentationTimeStamp.timescale = 600;
    timing.presentationTimeStamp.flags = 1U;
    timing.presentationTimeStamp.epoch = 0;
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
            if (videoFramePB != NULL) {
                if (fmt == kPTPixelFormatBGRA) {
                    pb = s_cm_cv_api.pbRetain(videoFramePB);
                } else if (fmt == kPTPixelFormat420f) {
                    if (video420fPB == NULL) {
                        video420fPB = ps_vcam_create_420_from_bgra(videoFramePB, kPTPixelFormat420f);
                    }
                    if (video420fPB != NULL) {
                        pb = s_cm_cv_api.pbRetain(video420fPB);
                    }
                } else if (fmt == kPTPixelFormat420v) {
                    if (video420vPB == NULL) {
                        video420vPB = ps_vcam_create_420_from_bgra(videoFramePB, kPTPixelFormat420v);
                    }
                    if (video420vPB != NULL) {
                        pb = s_cm_cv_api.pbRetain(video420vPB);
                    }
                }
            }
            if (pb == NULL) {
                pb = ps_vcam_retain_pixel_buffer_for_format(fmt, NULL, &actualFmt);
            }
            if (pb == NULL && fallbackBGRA != NULL) {
                pb = s_cm_cv_api.pbRetain(fallbackBGRA);
                actualFmt = kPTPixelFormatBGRA;
            }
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
            if ((frameSeq % (uint64_t)metaMod) != 1ULL && frameSeq > 1ULL) {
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
            id metaObj = ps_vcam_create_metadata_object(bcType, payload);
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

    if (video420fPB != NULL && s_cm_cv_api.pbRelease != NULL) {
        s_cm_cv_api.pbRelease(video420fPB);
    }
    if (video420vPB != NULL && s_cm_cv_api.pbRelease != NULL) {
        s_cm_cv_api.pbRelease(video420vPB);
    }
    if (videoFramePB != NULL && s_cm_cv_api.pbRelease != NULL) {
        s_cm_cv_api.pbRelease(videoFramePB);
    }
    if (fallbackBGRA != NULL && s_cm_cv_api.pbRelease != NULL) {
        s_cm_cv_api.pbRelease(fallbackBGRA);
    }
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
        dispatch_source_set_timer(timer,
                                  dispatch_time(DISPATCH_TIME_NOW, (int64_t)(20 * NSEC_PER_MSEC)),
                                  intervalNs,
                                  intervalNs / 4ULL);
        dispatch_source_set_event_handler(timer, ^{
            id strongSession = weakSession;
            if (strongSession == nil) {
                return;
            }
            ps_vcam_emit_tick(strongSession, ctrl);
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
        if (hasVirtualInput) {
            return;
        }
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
        if (hasVirtualInput) {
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

- (void) pm_ps_vcam_startRunning {
    PSVirtualSessionController *ctrl = ps_vcam_session_ctrl(self, YES);
    if (ps_vcam_session_should_intercept(self, ctrl)) {
        ps_vcam_start_session_timer(self, ctrl);
        return;
    }
    [self pm_ps_vcam_startRunning];
}

- (void) pm_ps_vcam_stopRunning {
    PSVirtualSessionController *ctrl = ps_vcam_session_ctrl(self, NO);
    BOOL wasVirtual = NO;
    if (ctrl != nil) {
        os_unfair_lock_lock(&ctrl->_lock);
        wasVirtual = ctrl->_virtuallyRunning;
        os_unfair_lock_unlock(&ctrl->_lock);
        ps_vcam_stop_session_timer(ctrl);
    }
    if (wasVirtual) {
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

- (void) pm_ps_vcam_setSampleBufferDelegate:(id)sampleBufferDelegate queue:(dispatch_queue_t)queue {
    ps_vcam_set_weak_assoc(self, &kPSVCamVideoDelegateKey, sampleBufferDelegate);
    objc_setAssociatedObject(self, &kPSVCamVideoQueueKey, queue, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [self pm_ps_vcam_setSampleBufferDelegate:sampleBufferDelegate queue:queue];
}

- (void) pm_ps_vcam_setMetadataObjectsDelegate:(id)objectsDelegate queue:(dispatch_queue_t)objectsCallbackQueue {
    ps_vcam_set_weak_assoc(self, &kPSVCamMetaDelegateKey, objectsDelegate);
    objc_setAssociatedObject(self, &kPSVCamMetaQueueKey, objectsCallbackQueue, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [self pm_ps_vcam_setMetadataObjectsDelegate:objectsDelegate queue:objectsCallbackQueue];
}

- (void) pm_ps_vcam_capturePhotoWithSettings:(id)settings delegate:(id)delegate {
    id session = ps_vcam_get_weak_assoc(self, &kPSVCamOutputSessionKey);
    PSVirtualSessionController *ctrl = ps_vcam_session_ctrl(session, NO);
    pt_vcam_config_data_t cfg = ps_vcam_get_config();
    if (![PTSafeMode isActive] && cfg.enabled &&
        (session == nil || ps_vcam_session_should_intercept(session, ctrl))) {
        ps_vcam_refresh_media_cache_if_needed(cfg);
        os_unfair_lock_lock(&s_vcam_media_lock);
        NSData *jpeg = s_vcam_cached_jpeg;
        CGImageRef cgImg = s_vcam_cached_cgimg != NULL ? CGImageRetain(s_vcam_cached_cgimg) : NULL;
        void *pb = (s_vcam_pb_bgra != NULL && s_cm_cv_api.pbRetain != NULL)
            ? s_cm_cv_api.pbRetain(s_vcam_pb_bgra)
            : NULL;
        os_unfair_lock_unlock(&s_vcam_media_lock);

        id photo = ps_vcam_create_photo_object(settings, jpeg, cgImg, pb);
        if (cgImg != NULL) {
            CGImageRelease(cgImg);
        }
        if (pb != NULL && s_cm_cv_api.pbRelease != NULL) {
            s_cm_cv_api.pbRelease(pb);
        }
        SEL finSel = sel_registerName("captureOutput:didFinishProcessingPhoto:error:");
        if (delegate != nil && photo != nil && [delegate respondsToSelector:finSel]) {
            dispatch_async(dispatch_get_main_queue(), ^{
                ((void (*)(id, SEL, id, id, NSError *))objc_msgSend)(delegate, finSel, self, photo, nil);
            });
            return;
        }
    }
    [self pm_ps_vcam_capturePhotoWithSettings:settings delegate:delegate];
}

+ (id) pm_ps_vcam_layerWithSession:(id)session {
    id layer = [self pm_ps_vcam_layerWithSession:session];
    if (layer != nil && session != nil) {
        PSVirtualSessionController *ctrl = ps_vcam_session_ctrl(session, YES);
        os_unfair_lock_lock(&ctrl->_lock);
        [ctrl->_previewLayers addObject:layer];
        os_unfair_lock_unlock(&ctrl->_lock);
    }
    return layer;
}

- (id) pm_ps_vcam_initWithSession:(id)session __attribute__((objc_method_family(init))) {
    self = [self pm_ps_vcam_initWithSession:session];
    if (self != nil && session != nil) {
        PSVirtualSessionController *ctrl = ps_vcam_session_ctrl(session, YES);
        os_unfair_lock_lock(&ctrl->_lock);
        [ctrl->_previewLayers addObject:self];
        os_unfair_lock_unlock(&ctrl->_lock);
    }
    return self;
}

- (void) pm_ps_vcam_layer_setSession:(id)session {
    [self pm_ps_vcam_layer_setSession:session];
    if (session != nil) {
        PSVirtualSessionController *ctrl = ps_vcam_session_ctrl(session, YES);
        os_unfair_lock_lock(&ctrl->_lock);
        [ctrl->_previewLayers addObject:self];
        os_unfair_lock_unlock(&ctrl->_lock);
    }
}

@end

static os_unfair_lock s_vcam_feed_hooks_lock = OS_UNFAIR_LOCK_INIT;
static BOOL s_vcam_session_hooks_done = NO;
static BOOL s_vcam_vdo_hooks_done = NO;
static BOOL s_vcam_meta_hooks_done = NO;
static BOOL s_vcam_photo_hooks_done = NO;
static BOOL s_vcam_preview_hooks_done = NO;
static _Atomic bool s_vcam_all_feed_hooks_done = false;

__attribute__((visibility("hidden"))) void ps_install_vcam_feed_hooks_if_loaded(void) {
    if (atomic_load_explicit(&s_vcam_all_feed_hooks_done, memory_order_acquire)) {
        return;
    }
    os_unfair_lock_lock(&s_vcam_feed_hooks_lock);
    if (!s_vcam_session_hooks_done) {
        Class sessCls = objc_getClass("AVCaptureSession");
        if (sessCls != Nil) {
            SEL pairs[][2] = {
                { sel_registerName("canAddInput:"), @selector(pm_ps_vcam_canAddInput:) },
                { sel_registerName("addInput:"), @selector(pm_ps_vcam_addInput:) },
                { sel_registerName("removeInput:"), @selector(pm_ps_vcam_removeInput:) },
                { sel_registerName("inputs"), @selector(pm_ps_vcam_inputs) },
                { sel_registerName("canAddOutput:"), @selector(pm_ps_vcam_canAddOutput:) },
                { sel_registerName("addOutput:"), @selector(pm_ps_vcam_addOutput:) },
                { sel_registerName("removeOutput:"), @selector(pm_ps_vcam_removeOutput:) },
                { sel_registerName("outputs"), @selector(pm_ps_vcam_outputs) },
                { sel_registerName("startRunning"), @selector(pm_ps_vcam_startRunning) },
                { sel_registerName("stopRunning"), @selector(pm_ps_vcam_stopRunning) },
                { sel_registerName("isRunning"), @selector(pm_ps_vcam_isRunning) }
            };
            for (size_t i = 0; i < sizeof(pairs) / sizeof(pairs[0]); i++) {
                if (class_getInstanceMethod(sessCls, pairs[i][0]) != NULL) {
                    ps_swizzle_instance_method(sessCls, pairs[i][0], pairs[i][1]);
                }
            }
            s_vcam_session_hooks_done = YES;
        }
    }
    if (!s_vcam_vdo_hooks_done) {
        Class vdoCls = objc_getClass("AVCaptureVideoDataOutput");
        if (vdoCls != Nil) {
            SEL setDelSel = sel_registerName("setSampleBufferDelegate:queue:");
            if (class_getInstanceMethod(vdoCls, setDelSel) != NULL) {
                ps_swizzle_instance_method(vdoCls, setDelSel, @selector(pm_ps_vcam_setSampleBufferDelegate:queue:));
            }
            s_vcam_vdo_hooks_done = YES;
        }
    }
    if (!s_vcam_meta_hooks_done) {
        Class metaCls = objc_getClass("AVCaptureMetadataOutput");
        if (metaCls != Nil) {
            SEL setMetaSel = sel_registerName("setMetadataObjectsDelegate:queue:");
            if (class_getInstanceMethod(metaCls, setMetaSel) != NULL) {
                ps_swizzle_instance_method(metaCls, setMetaSel, @selector(pm_ps_vcam_setMetadataObjectsDelegate:queue:));
            }
            s_vcam_meta_hooks_done = YES;
        }
    }
    if (!s_vcam_photo_hooks_done) {
        Class photoCls = objc_getClass("AVCapturePhotoOutput");
        if (photoCls != Nil) {
            SEL capSel = sel_registerName("capturePhotoWithSettings:delegate:");
            if (class_getInstanceMethod(photoCls, capSel) != NULL) {
                ps_swizzle_instance_method(photoCls, capSel, @selector(pm_ps_vcam_capturePhotoWithSettings:delegate:));
            }
            s_vcam_photo_hooks_done = YES;
        }
    }
    if (!s_vcam_preview_hooks_done) {
        Class prevCls = objc_getClass("AVCaptureVideoPreviewLayer");
        if (prevCls != Nil) {
            SEL clsLaySel = sel_registerName("layerWithSession:");
            if (class_getClassMethod(prevCls, clsLaySel) != NULL) {
                ps_swizzle_class_method(prevCls, clsLaySel, @selector(pm_ps_vcam_layerWithSession:));
            }
            SEL initSessSel = sel_registerName("initWithSession:");
            if (class_getInstanceMethod(prevCls, initSessSel) != NULL) {
                ps_swizzle_instance_method(prevCls, initSessSel, @selector(pm_ps_vcam_initWithSession:));
            }
            SEL setSessSel = sel_registerName("setSession:");
            if (class_getInstanceMethod(prevCls, setSessSel) != NULL) {
                ps_swizzle_instance_method(prevCls, setSessSel, @selector(pm_ps_vcam_layer_setSession:));
            }
            s_vcam_preview_hooks_done = YES;
        }
    }
    BOOL allDone = (s_vcam_session_hooks_done && s_vcam_vdo_hooks_done &&
                    s_vcam_meta_hooks_done && s_vcam_photo_hooks_done &&
                    s_vcam_preview_hooks_done);
    os_unfair_lock_unlock(&s_vcam_feed_hooks_lock);
    if (allDone) {
        atomic_store_explicit(&s_vcam_all_feed_hooks_done, true, memory_order_release);
    }
}
