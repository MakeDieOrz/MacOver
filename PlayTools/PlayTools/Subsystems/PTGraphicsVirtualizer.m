//
//  PTGraphicsVirtualizer.m
//  PlayTools
//

#import "PSInternal.h"
#import "PTDetectionRules.h"
#import "PTInterposeRegistry.h"
#import "PTMetalLibRewriter.h"
#import <QuartzCore/QuartzCore.h>
#include <dirent.h>
#include <math.h>
#include <stdatomic.h>
#include <sys/sysctl.h>
#include <time.h>

typedef NS_ENUM(NSUInteger, PSMTLEncoderStage) {
    PSMTLEncoderStageCompute = 0,
    PSMTLEncoderStageFragment = 1,
    PSMTLEncoderStageVertex = 2,
};

static NSData *ps_mtl_load_or_build_nearest_metallib_for_path(NSString *resolvedPath, const struct stat *expectedStat);

__attribute__((visibility("hidden")))
@interface PSMTLLibrary32FInfo : NSObject {
@public
    __weak id _device;
    NSString *_nearestSource;
    NSString *_sourceMetallibPath;
    struct stat _sourceExpectedStat;
    BOOL _hasSourceExpectedStat;
    NSData *_nearestMetallibData;
    id _compileOptionsCopy;
    id _nearestLibrary;
    BOOL _attempted;
}
- (id) nearestLibrary;
@end

@implementation PSMTLLibrary32FInfo
- (id) nearestLibrary {
    @synchronized (self) {
        if (_attempted) {
            return _nearestLibrary;
        }
        _attempted = YES;
        id dev = _device;
        if (dev == nil) {
            _sourceMetallibPath = nil;
            _nearestMetallibData = nil;
            return nil;
        }
        if (_nearestMetallibData == nil && _sourceMetallibPath.length > 0) {
            _nearestMetallibData = ps_mtl_load_or_build_nearest_metallib_for_path(
                _sourceMetallibPath, _hasSourceExpectedStat ? &_sourceExpectedStat : NULL);
            _sourceMetallibPath = nil;
        }
        if (_nearestMetallibData != nil && _nearestMetallibData.length > 0) {
            SEL dataSel = sel_registerName("newLibraryWithData:error:");
            if ([dev respondsToSelector:dataSel]) {
                NSData *dataCopy = _nearestMetallibData;
                dispatch_data_t dd = dispatch_data_create(
                    dataCopy.bytes,
                    dataCopy.length,
                    dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0),
                    ^{
                        (void)dataCopy;
                    });
                if (dd != nil) {
                    NSError *err = nil;
                    typedef id (*PTMTLBuildLibDataFn)(id, SEL, id, NSError **) NS_RETURNS_RETAINED;
                    _nearestLibrary = ((PTMTLBuildLibDataFn)objc_msgSend)(dev, dataSel, dd, &err);
                }
            }
            _nearestMetallibData = nil;
            return _nearestLibrary;
        }
        _nearestMetallibData = nil;
        if (_nearestSource == nil) {
            return nil;
        }
        SEL sel = sel_registerName("newLibraryWithSource:options:error:");
        if ([dev respondsToSelector:sel]) {
            NSError *err = nil;
            typedef id (*PTMTLBuildLibFn)(id, SEL, NSString *, id, NSError **) NS_RETURNS_RETAINED;
            _nearestLibrary = ((PTMTLBuildLibFn)objc_msgSend)(dev, sel, _nearestSource, _compileOptionsCopy, &err);
        }
        return _nearestLibrary;
    }
}
@end

__attribute__((visibility("hidden")))
@interface PSMTLFunction32FInfo : NSObject {
@public
    PSMTLLibrary32FInfo *_libInfo;
    NSString *_name;
    id _constantValuesCopy;
    id _nearestFunction;
    BOOL _attempted;
}
- (id) nearestFunction;
@end

@implementation PSMTLFunction32FInfo
- (id) nearestFunction {
    @synchronized (self) {
        if (_attempted) {
            return _nearestFunction;
        }
        _attempted = YES;
        id lib = [_libInfo nearestLibrary];
        if (lib == nil || _name == nil) {
            return nil;
        }
        if (_constantValuesCopy != nil) {
            SEL sel = sel_registerName("newFunctionWithName:constantValues:error:");
            if ([lib respondsToSelector:sel]) {
                NSError *err = nil;
                typedef id (*PTMTLBuildFnConstFn)(id, SEL, NSString *, id, NSError **) NS_RETURNS_RETAINED;
                _nearestFunction = ((PTMTLBuildFnConstFn)objc_msgSend)(lib, sel, _name, _constantValuesCopy, &err);
            }
        } else {
            SEL sel = sel_registerName("newFunctionWithName:");
            if ([lib respondsToSelector:sel]) {
                typedef id (*PTMTLBuildFnFn)(id, SEL, NSString *) NS_RETURNS_RETAINED;
                _nearestFunction = ((PTMTLBuildFnFn)objc_msgSend)(lib, sel, _name);
            }
        }
        return _nearestFunction;
    }
}
@end

static id ps_mtl_copy_if_supported(id obj) {
    return (obj != nil && [obj respondsToSelector:@selector(copy)]) ? [obj copy] : nil;
}

typedef id (*PTMTLPipeOptsFn)(id, SEL, id, NSUInteger, id *, NSError **) NS_RETURNS_RETAINED;
typedef id (*PTMTLPipeFn)(id, SEL, id, NSError **) NS_RETURNS_RETAINED;

static id ps_mtl_build_nearest_pipeline(id dev, id targetObj, SEL optsSel, SEL plainSel, BOOL useOpts, NSUInteger opts) {
    NSError *err = nil;
    if (useOpts) {
        if ([dev respondsToSelector:optsSel]) {
            return ((PTMTLPipeOptsFn)objc_msgSend)(dev, optsSel, targetObj, opts, NULL, &err);
        }
    } else if (plainSel != NULL && [dev respondsToSelector:plainSel]) {
        return ((PTMTLPipeFn)objc_msgSend)(dev, plainSel, targetObj, &err);
    }
    return nil;
}

__attribute__((visibility("hidden")))
@interface PSMTLPipeline32FInfo : NSObject {
@public
    __weak id _device;
    BOOL _isRender;
    PSMTLFunction32FInfo *_computeFnInfo;
    PSMTLFunction32FInfo *_vertexFnInfo;
    PSMTLFunction32FInfo *_fragmentFnInfo;
    id _descriptorCopy;
    NSUInteger _options;
    BOOL _hasOptions;
    id _nearestPipeline;
    _Atomic BOOL _attempted;
}
- (id) nearestPipeline;
@end

@implementation PSMTLPipeline32FInfo
- (id) nearestPipeline {
    if (atomic_load_explicit(&_attempted, memory_order_acquire)) {
        return _nearestPipeline;
    }
    id computeFn = [_computeFnInfo nearestFunction];
    id vertexFn = [_vertexFnInfo nearestFunction];
    id fragmentFn = [_fragmentFnInfo nearestFunction];
    @synchronized (self) {
        if (atomic_load_explicit(&_attempted, memory_order_acquire)) {
            return _nearestPipeline;
        }
        id dev = _device;
        id built = nil;
        if (dev != nil) {
            if (_isRender) {
                id desc = ps_mtl_copy_if_supported(_descriptorCopy);
                if (desc != nil) {
                    if (vertexFn != nil && [desc respondsToSelector:sel_registerName("setVertexFunction:")]) {
                        ((void (*)(id, SEL, id))objc_msgSend)(desc, sel_registerName("setVertexFunction:"), vertexFn);
                    }
                    if (fragmentFn != nil && [desc respondsToSelector:sel_registerName("setFragmentFunction:")]) {
                        ((void (*)(id, SEL, id))objc_msgSend)(
                            desc, sel_registerName("setFragmentFunction:"), fragmentFn);
                    }
                    built = ps_mtl_build_nearest_pipeline(
                        dev, desc,
                        sel_registerName("newRenderPipelineStateWithDescriptor:options:reflection:error:"),
                        sel_registerName("newRenderPipelineStateWithDescriptor:error:"),
                        _hasOptions, _options);
                }
            } else {
                id desc = ps_mtl_copy_if_supported(_descriptorCopy);
                if (desc != nil) {
                    if (computeFn != nil && [desc respondsToSelector:sel_registerName("setComputeFunction:")]) {
                        ((void (*)(id, SEL, id))objc_msgSend)(
                            desc, sel_registerName("setComputeFunction:"), computeFn);
                    }
                    built = ps_mtl_build_nearest_pipeline(
                        dev, desc,
                        sel_registerName("newComputePipelineStateWithDescriptor:options:reflection:error:"),
                        NULL, YES, _hasOptions ? _options : 0U);
                } else if (computeFn != nil) {
                    built = ps_mtl_build_nearest_pipeline(
                        dev, computeFn,
                        sel_registerName("newComputePipelineStateWithFunction:options:reflection:error:"),
                        sel_registerName("newComputePipelineStateWithFunction:error:"),
                        _hasOptions, _options);
                }
            }
        }
        _nearestPipeline = built;
        atomic_store_explicit(&_attempted, YES, memory_order_release);
        return _nearestPipeline;
    }
}
@end

__attribute__((visibility("hidden")))
@interface PSMTLSamplerBindEntry : NSObject {
@public
    id _sampler;
    BOOL _hasLod;
    BOOL _isCompare;
    float _lodMin;
    float _lodMax;
}
@end

@implementation PSMTLSamplerBindEntry
@end

__attribute__((visibility("hidden")))
@interface PSMTLArgBufferBucket : NSObject {
@public
    __weak id _argEncoder;
    NSUInteger _startOffset;
    NSUInteger _arrayElement;
    BOOL _hasArrayElement;
    NSMutableSet<NSNumber *> *_encoded32FTexIndices;
    NSMutableDictionary<NSNumber *, id> *_encodedSamplersByIndex;
    NSMutableDictionary<NSNumber *, NSArray *> *_encodedBuffersByIndex;
    NSMutableDictionary<NSNumber *, id> *_encodedRenderPipelinesByIndex;
    NSMutableDictionary<NSNumber *, id> *_encodedComputePipelinesByIndex;
}
@end

@implementation PSMTLArgBufferBucket
- (instancetype) init {
    self = [super init];
    if (self != nil) {
        _encoded32FTexIndices = [[NSMutableSet alloc] init];
        _encodedSamplersByIndex = [[NSMutableDictionary alloc] init];
        _encodedBuffersByIndex = [[NSMutableDictionary alloc] init];
        _encodedRenderPipelinesByIndex = [[NSMutableDictionary alloc] init];
        _encodedComputePipelinesByIndex = [[NSMutableDictionary alloc] init];
    }
    return self;
}
@end

__attribute__((visibility("hidden")))
@interface PSMTLArgBuffer32FInfo : NSObject {
@public
    __weak id _device;
    id _nearestBuffer;
    NSUInteger _length;
    NSUInteger _resourceOptions;
    BOOL _contains32FTexture;
    BOOL _hasNested32FBuffer;
    NSMutableDictionary<NSString *, PSMTLArgBufferBucket *> *_bucketsByKey;
    NSMutableArray<NSString *> *_bucketOrder;
}
- (PSMTLArgBufferBucket *) bucketForStartOffset:(NSUInteger)startOffset
                                   arrayElement:(NSUInteger)arrayElement
                                hasArrayElement:(BOOL)hasArrayElement
                                         create:(BOOL)create;
- (BOOL) anyBucketHas32FTexture;
@end

@implementation PSMTLArgBuffer32FInfo
- (instancetype) init {
    self = [super init];
    if (self != nil) {
        _bucketsByKey = [[NSMutableDictionary alloc] init];
        _bucketOrder = [[NSMutableArray alloc] init];
    }
    return self;
}

- (PSMTLArgBufferBucket *) bucketForStartOffset:(NSUInteger)startOffset
                                   arrayElement:(NSUInteger)arrayElement
                                hasArrayElement:(BOOL)hasArrayElement
                                         create:(BOOL)create {
    NSString *key = [NSString stringWithFormat:@"%lu:%lu:%d",
                     (unsigned long)startOffset,
                     (unsigned long)(hasArrayElement ? arrayElement : 0U),
                     hasArrayElement ? 1 : 0];
    PSMTLArgBufferBucket *bucket = _bucketsByKey[key];
    if (bucket == nil && create) {
        bucket = [[PSMTLArgBufferBucket alloc] init];
        bucket->_startOffset = startOffset;
        bucket->_arrayElement = arrayElement;
        bucket->_hasArrayElement = hasArrayElement;
        _bucketsByKey[key] = bucket;
        [_bucketOrder addObject:key];
    }
    return bucket;
}

- (BOOL) anyBucketHas32FTexture {
    if (_hasNested32FBuffer) {
        return YES;
    }
    for (NSString *key in _bucketOrder) {
        if (_bucketsByKey[key]->_encoded32FTexIndices.count > 0) {
            return YES;
        }
    }
    return NO;
}
@end

__attribute__((visibility("hidden")))
@interface PSMTLArgEncoderState : NSObject {
@public
    __weak id _origBuffer;
    NSUInteger _startOffset;
    NSUInteger _arrayElement;
    BOOL _hasArrayElement;
}
@end

@implementation PSMTLArgEncoderState
@end

__attribute__((visibility("hidden")))
@interface PSMTLBufferBindEntry : NSObject {
@public
    id _buffer;
    NSUInteger _offset;
}
@end

@implementation PSMTLBufferBindEntry
@end

#define PS_MTL_INLINE_TEX_SLOTS 128U
#define PS_MTL_INLINE_SAMP_SLOTS 16U
#define PS_MTL_INLINE_BUF_SLOTS 32U

__attribute__((visibility("hidden")))
@interface PSMTLEncoderBindingState : NSObject {
@public
    os_unfair_lock _lock;
    uint64_t _tex32FColorMask[3][2];
    uint64_t _tex32FDepthMask[3][2];
    NSMutableSet<NSNumber *> *_tex32FColorOverflow;
    NSMutableSet<NSNumber *> *_tex32FDepthOverflow;
    uint32_t _tex32FColorCount[3];
    uint32_t _tex32FDepthCount[3];
    PSMTLSamplerBindEntry *_samplers[3][PS_MTL_INLINE_SAMP_SLOTS];
    uint16_t _samplerMask[3];
    uint16_t _samplerBoundMask[3];
    uint16_t _samplerCmpMask[3];
    NSMutableDictionary<NSNumber *, PSMTLSamplerBindEntry *> *_samplersOverflow;
    PSMTLBufferBindEntry *_buffers[3][PS_MTL_INLINE_BUF_SLOTS];
    uint32_t _bufferMask[3];
    NSMutableDictionary<NSNumber *, PSMTLBufferBindEntry *> *_buffersOverflow;
    id _currentPipeline;
}
@end

@implementation PSMTLEncoderBindingState
- (instancetype) init {
    self = [super init];
    if (self != nil) {
        _lock = OS_UNFAIR_LOCK_INIT;
    }
    return self;
}
@end

@implementation PSSwizzleHooks (PlayShadowGraphics)

typedef struct {
    NSUInteger width;
    NSUInteger height;
    NSUInteger depth;
} PSMTLSize;

static os_unfair_lock s_mtl_swizzle_lock = OS_UNFAIR_LOCK_INIT;
static os_unfair_lock s_mtl_host_fam_lock = OS_UNFAIR_LOCK_INIT;
static int32_t s_mtl_host_max_apple_family = 0;
static BOOL s_mtl_host_fam_from_device = NO;

typedef NS_ENUM(NSUInteger, pt_mtl_slot_t) {
    PT_MTL_SLOT_NAME = 0,
    PT_MTL_SLOT_DESCRIPTION,
    PT_MTL_SLOT_DEBUG_DESCRIPTION,
    PT_MTL_SLOT_FORMATTED_DESCRIPTION,
    PT_MTL_SLOT_WORKING_SET,
    PT_MTL_SLOT_MAX_BUF,
    PT_MTL_SLOT_SUPPORTS_FAMILY,
    PT_MTL_SLOT_SUPPORTS_FSET,
    PT_MTL_SLOT_SUPPORTS_BC,
    PT_MTL_SLOT_SUPPORTS_32F,
    PT_MTL_SLOT_SUPPORTS_32BIT_MSAA,
    PT_MTL_SLOT_ARG_BUFFERS,
    PT_MTL_SLOT_RW_TEX,
    PT_MTL_SLOT_IS_LOW_POWER,
    PT_MTL_SLOT_IS_HEADLESS,
    PT_MTL_SLOT_IS_REMOVABLE,
    PT_MTL_SLOT_LOCATION,
    PT_MTL_SLOT_LOCATION_NUMBER,
    PT_MTL_SLOT_PEER_GROUP_ID,
    PT_MTL_SLOT_PEER_INDEX,
    PT_MTL_SLOT_PEER_COUNT,
    PT_MTL_SLOT_REGISTRY_ID,
    PT_MTL_SLOT_SUPPORTS_RT,
    PT_MTL_SLOT_SUPPORTS_RT_RENDER,
    PT_MTL_SLOT_SUPPORTS_MOTION_BLUR,
    PT_MTL_SLOT_SUPPORTS_FN_PTR,
    PT_MTL_SLOT_SUPPORTS_FN_PTR_RENDER,
    PT_MTL_SLOT_SUPPORTS_DYN_LIB,
    PT_MTL_SLOT_SUPPORTS_RENDER_DYN_LIB,
    PT_MTL_SLOT_SUPPORTS_PULL_INTERP,
    PT_MTL_SLOT_SUPPORTS_BARYCENTRIC,
    PT_MTL_SLOT_ARE_BARYCENTRIC,
    PT_MTL_SLOT_SUPPORTS_QUERY_LOD,
    PT_MTL_SLOT_SUPPORTS_COUNTER_SAMPLING,
    PT_MTL_SLOT_COUNTER_SETS,
    PT_MTL_SLOT_SPARSE_TILE_SIZE,
    PT_MTL_SLOT_RASTER_ORDER_GROUPS,
    PT_MTL_SLOT_MAX_THREADS_TG,
    PT_MTL_SLOT_MAX_TG_MEM,
    PT_MTL_SLOT_ARCHITECTURE,
    PT_MTL_SLOT_ARCH_NAME,
    PT_MTL_SLOT_NEW_LIB_SYNC,
    PT_MTL_SLOT_NEW_LIB_ASYNC,
    PT_MTL_SLOT_NEW_LIB_DATA,
    PT_MTL_SLOT_NEW_LIB_URL,
    PT_MTL_SLOT_NEW_LIB_FILE,
    PT_MTL_SLOT_NEW_DEFAULT_LIB,
    PT_MTL_SLOT_NEW_DEFAULT_LIB_BUNDLE,
    PT_MTL_SLOT_LIB_NEW_FN,
    PT_MTL_SLOT_LIB_NEW_FN_CONST,
    PT_MTL_SLOT_LIB_NEW_FN_CONST_ASYNC,
    PT_MTL_SLOT_FN_NEW_ARG_ENC,
    PT_MTL_SLOT_FN_NEW_ARG_ENC_REFL,
    PT_MTL_SLOT_DEV_NEW_ARG_ENC_ARGS,
    PT_MTL_SLOT_ARGENC_SET_BUF,
    PT_MTL_SLOT_ARGENC_SET_BUF_ARR,
    PT_MTL_SLOT_ARGENC_SET_SAMP,
    PT_MTL_SLOT_ARGENC_SET_SAMPS,
    PT_MTL_SLOT_ARGENC_SET_TEX,
    PT_MTL_SLOT_ARGENC_SET_TEXS,
    PT_MTL_SLOT_ARGENC_SET_DBUF,
    PT_MTL_SLOT_ARGENC_SET_DBUFS,
    PT_MTL_SLOT_ARGENC_SET_RPIPE,
    PT_MTL_SLOT_ARGENC_SET_RPIPES,
    PT_MTL_SLOT_ARGENC_SET_CPIPE,
    PT_MTL_SLOT_ARGENC_SET_CPIPES,
    PT_MTL_SLOT_NEW_COMP_PIPE_FN,
    PT_MTL_SLOT_NEW_COMP_PIPE_FN_ASYNC,
    PT_MTL_SLOT_NEW_COMP_PIPE_FN_OPTS,
    PT_MTL_SLOT_NEW_COMP_PIPE_FN_OPTS_ASYNC,
    PT_MTL_SLOT_NEW_COMP_PIPE_DESC,
    PT_MTL_SLOT_NEW_COMP_PIPE_DESC_ASYNC,
    PT_MTL_SLOT_NEW_COMP_PIPE_DESC_OPTS,
    PT_MTL_SLOT_NEW_COMP_PIPE_DESC_OPTS_ASYNC,
    PT_MTL_SLOT_NEW_REND_PIPE_DESC,
    PT_MTL_SLOT_NEW_REND_PIPE_DESC_ASYNC,
    PT_MTL_SLOT_NEW_REND_PIPE_DESC_OPTS,
    PT_MTL_SLOT_NEW_REND_PIPE_DESC_OPTS_ASYNC,
    PT_MTL_SLOT_NEW_TEXTURE,
    PT_MTL_SLOT_NEW_SAMPLER,
    PT_MTL_SLOT_NEW_CMDQUEUE,
    PT_MTL_SLOT_NEW_CMDQUEUE_CNT,
    PT_MTL_SLOT_NEW_DYNLIB,
    PT_MTL_SLOT_NEW_DYNLIB_URL,
    PT_MTL_SLOT_NEW_BINARCH,
    PT_MTL_SLOT_NEW_ACCEL_STRUCT,
    PT_MTL_SLOT_NEW_ACCEL_STRUCT_SZ,
    PT_MTL_SLOT_NEW_COUNTER_BUF,
    PT_MTL_SLOT_NEW_INTERSECT_TBL,
    PT_MTL_SLOT_NEW_VIS_FN_TBL,
    PT_MTL_SLOT_NEW_STITCHED_LIB,
    PT_MTL_SLOT_NEW_STITCHED_LIB_ASYNC,
    PT_MTL_SLOT_CQ_CMDBUF,
    PT_MTL_SLOT_CQ_CMDBUF_UNRET,
    PT_MTL_SLOT_CB_COMP_ENC,
    PT_MTL_SLOT_CB_COMP_ENC_DESC,
    PT_MTL_SLOT_CB_COMP_ENC_DISP,
    PT_MTL_SLOT_CB_REND_ENC,
    PT_MTL_SLOT_CB_PRESENT,
    PT_MTL_SLOT_CB_PRESENT_AT,
    PT_MTL_SLOT_CB_PRESENT_AFTER,
    PT_MTL_SLOT_CENC_SET_PIPE,
    PT_MTL_SLOT_CENC_SET_TEX,
    PT_MTL_SLOT_CENC_SET_TEXS,
    PT_MTL_SLOT_CENC_SET_SAMP,
    PT_MTL_SLOT_CENC_SET_SAMP_LOD,
    PT_MTL_SLOT_CENC_SET_SAMPS,
    PT_MTL_SLOT_CENC_SET_SAMPS_LOD,
    PT_MTL_SLOT_CENC_SET_BUF,
    PT_MTL_SLOT_CENC_SET_BUF_OFF,
    PT_MTL_SLOT_CENC_SET_BUFS,
    PT_MTL_SLOT_CENC_SET_BYTES,
    PT_MTL_SLOT_RENC_SET_PIPE,
    PT_MTL_SLOT_RENC_SET_FTEX,
    PT_MTL_SLOT_RENC_SET_FTEXS,
    PT_MTL_SLOT_RENC_SET_FSAMP,
    PT_MTL_SLOT_RENC_SET_FSAMP_LOD,
    PT_MTL_SLOT_RENC_SET_FSAMPS,
    PT_MTL_SLOT_RENC_SET_FSAMPS_LOD,
    PT_MTL_SLOT_RENC_SET_FBUF,
    PT_MTL_SLOT_RENC_SET_FBUF_OFF,
    PT_MTL_SLOT_RENC_SET_FBUFS,
    PT_MTL_SLOT_RENC_SET_FBYTES,
    PT_MTL_SLOT_RENC_SET_VTEX,
    PT_MTL_SLOT_RENC_SET_VTEXS,
    PT_MTL_SLOT_RENC_SET_VSAMP,
    PT_MTL_SLOT_RENC_SET_VSAMP_LOD,
    PT_MTL_SLOT_RENC_SET_VSAMPS,
    PT_MTL_SLOT_RENC_SET_VSAMPS_LOD,
    PT_MTL_SLOT_RENC_SET_VBUF,
    PT_MTL_SLOT_RENC_SET_VBUF_OFF,
    PT_MTL_SLOT_RENC_SET_VBUFS,
    PT_MTL_SLOT_RENC_SET_VBYTES,
    PT_MTL_SLOT_OPTS_LANGVER,
    PT_MTL_SLOT_OPTS_SET_LANGVER,
    PT_MTL_SLOT_OPTS_COPY_ZONE,
    PT_MTL_SLOT_SPARSE_TILE_TEX,
    PT_MTL_SLOT_SPARSE_TILE_PAGE_BYTES,
    PT_MTL_SLOT_SPARSE_TILE_TEX_PAGE,
    PT_MTL_SLOT_MTL4_ALLOC,
    PT_MTL_SLOT_MTL4_ALLOC_DESC,
    PT_MTL_SLOT_MTL4_QUEUE,
    PT_MTL_SLOT_MTL4_QUEUE_DESC,
    PT_MTL_SLOT_MTL4_CMDBUF,
    PT_MTL_SLOT_MTL4_ARGTBL,
    PT_MTL_SLOT_MTL4_COMP,
    PT_MTL_SLOT_MTL4_ARCH,
    PT_MTL_SLOT_MTL4_HEAP,
    PT_MTL_SLOT_MTL4_VIEWPOOL,
    PT_MTL_SLOT_COUNT
};

typedef struct {
    CFMutableDictionaryRef dict;
    ps_imp_inline_cache_t cache;
} pt_mtl_imp_slot_t;

static pt_mtl_imp_slot_t s_mtl_slots[PT_MTL_SLOT_COUNT] = {{0}};
static CFMutableSetRef s_mtl_swizzled_classes = NULL;
static CFMutableSetRef s_mtl_cb_enc_swizzled_classes = NULL;
#define PS_MTL_SWIZZLED_FAST_SLOTS 256U
static _Atomic(uintptr_t) s_mtl_swizzled_fast[PS_MTL_SWIZZLED_FAST_SLOTS];

typedef id (*ps_mtl_ret_void_fn)(id, SEL) NS_RETURNS_RETAINED;
typedef id (*ps_mtl_ret_id_fn)(id, SEL, id) NS_RETURNS_RETAINED;
typedef id (*ps_mtl_ret_nsu_fn)(id, SEL, NSUInteger) NS_RETURNS_RETAINED;
typedef id (*ps_mtl_ret_zone_fn)(id, SEL, NSZone *) NS_RETURNS_RETAINED;
typedef id (*ps_mtl_ret_nsu_idptr_fn)(id, SEL, NSUInteger, id __autoreleasing *) NS_RETURNS_RETAINED;
typedef id (*ps_mtl_ret_id_err_fn)(id, SEL, id, NSError **) NS_RETURNS_RETAINED;
typedef id (*ps_mtl_ret_id_id_err_fn)(id, SEL, id, id, NSError **) NS_RETURNS_RETAINED;
typedef id (*ps_mtl_ret_id_opts_refl_err_fn)(id, SEL, id, NSUInteger, id __autoreleasing *, NSError **) NS_RETURNS_RETAINED;

#define PS_MTL_LOOKUP_IMP(slot, obj, pushedVar) \
    ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_slots[(slot)].dict, (obj), &(pushedVar))

#define PS_MTL_LOOKUP_IMP_CACHED(slot, obj, pushedVar) \
    ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_slots[(slot)].dict, &s_mtl_slots[(slot)].cache, (obj), &(pushedVar))

#define PS_MTL_CALL_ORIG_VOID_EX(cached, slot, obj, fnType, ...) \
    do { \
        id _ps_mtl_obj = (obj); \
        BOOL _ps_mtl_pushed = NO; \
        IMP _ps_mtl_imp = (cached) \
            ? PS_MTL_LOOKUP_IMP_CACHED((slot), _ps_mtl_obj, _ps_mtl_pushed) \
            : PS_MTL_LOOKUP_IMP((slot), _ps_mtl_obj, _ps_mtl_pushed); \
        if (_ps_mtl_imp != NULL) { \
            @try { \
                ((fnType)_ps_mtl_imp)(_ps_mtl_obj, __VA_ARGS__); \
            } @finally { \
                ps_pop_orig_imp_frame(_ps_mtl_pushed); \
            } \
        } \
    } while (0)

#define PS_MTL_CALL_ORIG_INTO_EX(cached, outVar, slot, obj, fnType, ...) \
    do { \
        id _ps_mtl_obj = (obj); \
        BOOL _ps_mtl_pushed = NO; \
        IMP _ps_mtl_imp = (cached) \
            ? PS_MTL_LOOKUP_IMP_CACHED((slot), _ps_mtl_obj, _ps_mtl_pushed) \
            : PS_MTL_LOOKUP_IMP((slot), _ps_mtl_obj, _ps_mtl_pushed); \
        if (_ps_mtl_imp != NULL) { \
            @try { \
                (outVar) = ((fnType)_ps_mtl_imp)(_ps_mtl_obj, __VA_ARGS__); \
            } @finally { \
                ps_pop_orig_imp_frame(_ps_mtl_pushed); \
            } \
        } \
    } while (0)

#define PS_MTL_RETURN_ORIG_EX(cached, slot, obj, fnType, fallbackExpr, ...) \
    do { \
        id _ps_mtl_obj = (obj); \
        BOOL _ps_mtl_pushed = NO; \
        IMP _ps_mtl_imp = (cached) \
            ? PS_MTL_LOOKUP_IMP_CACHED((slot), _ps_mtl_obj, _ps_mtl_pushed) \
            : PS_MTL_LOOKUP_IMP((slot), _ps_mtl_obj, _ps_mtl_pushed); \
        if (_ps_mtl_imp != NULL) { \
            @try { \
                return ((fnType)_ps_mtl_imp)(_ps_mtl_obj, __VA_ARGS__); \
            } @finally { \
                ps_pop_orig_imp_frame(_ps_mtl_pushed); \
            } \
        } \
        return (fallbackExpr); \
    } while (0)

#define PS_MTL_CALL_ORIG_VOID(slot, obj, fnType, ...) PS_MTL_CALL_ORIG_VOID_EX(NO, slot, obj, fnType, __VA_ARGS__)
#define PS_MTL_CALL_ORIG_VOID_CACHED(slot, obj, fnType, ...) PS_MTL_CALL_ORIG_VOID_EX(YES, slot, obj, fnType, __VA_ARGS__)
#define PS_MTL_CALL_ORIG_INTO(outVar, slot, obj, fnType, ...) PS_MTL_CALL_ORIG_INTO_EX(NO, outVar, slot, obj, fnType, __VA_ARGS__)
#define PS_MTL_CALL_ORIG_INTO_CACHED(outVar, slot, obj, fnType, ...) PS_MTL_CALL_ORIG_INTO_EX(YES, outVar, slot, obj, fnType, __VA_ARGS__)
#define PS_MTL_RETURN_ORIG(slot, obj, fnType, fallbackExpr, ...) PS_MTL_RETURN_ORIG_EX(NO, slot, obj, fnType, fallbackExpr, __VA_ARGS__)
#define PS_MTL_RETURN_ORIG_CACHED(slot, obj, fnType, fallbackExpr, ...) PS_MTL_RETURN_ORIG_EX(YES, slot, obj, fnType, fallbackExpr, __VA_ARGS__)

static _Atomic uint32_t s_mtl_has_32f_arg_buffers = 0U;

static inline BOOL ps_mtl_needs_32f_emulation(void) {
    int32_t fam = pt_get_effective_max_apple_gpu_family();
    return pt_is_bypass_enabled() &&
           (pt_is_compat13_7_active() || fam < 1007 || (!pt_get_spoofed_device_is_ipad() && fam < 1009));
}
static const char kPSMTLCompileOptionsExplicitLangVerKey = 0;
static const char kPSMTLTextureIs32FKey = 0;
static const char kPSMTLSamplerNearestFallbackKey = 0;
static const char kPSMTLSamplerCompareKey = 0;
static const char kPSMTLEncoderStateKey = 0;
static const char kPSMTLLibrary32FInfoKey = 0;
static const char kPSMTLFunction32FInfoKey = 0;
static const char kPSMTLPipeline32FInfoKey = 0;
static const char kPSMTLArgBuffer32FInfoKey = 0;
static const char kPSMTLArgEncoderStateKey = 0;

// Returns 0 = not 32F, 1 = 32F color (R/RG/RGBA32Float), 2 = 32F depth (Depth32Float/Depth32Float_Stencil8).
static inline uint8_t ps_mtl_32f_format_kind(NSUInteger pf) {
    if (pf == 55U || pf == 105U || pf == 125U) {
        return 1U;
    }
    if (pf == 252U || pf == 260U) {
        return 2U;
    }
    return 0U;
}

static inline BOOL ps_mtl_is_32f_float_format(NSUInteger pf) {
    return ps_mtl_32f_format_kind(pf) != 0U;
}

typedef NSUInteger (*ps_mtl_pf_imp_t)(id, SEL);
typedef struct {
    _Atomic(uintptr_t) cls;
    _Atomic(uintptr_t) imp;
} ps_mtl_pf_cache_slot_t;
#define PS_MTL_PF_CACHE_SLOTS 16U
static ps_mtl_pf_cache_slot_t s_mtl_pf_cache[PS_MTL_PF_CACHE_SLOTS] = {{0}};
static os_unfair_lock s_mtl_pf_cache_lock = OS_UNFAIR_LOCK_INIT;

static inline uint8_t ps_mtl_texture_32f_kind(id tex) {
    if (tex == nil) {
        return 0U;
    }
    Class cls = object_getClass(tex);
    if (cls != Nil) {
        uintptr_t cval = (uintptr_t)(__bridge const void *)cls;
        size_t slot = ((cval >> 4U) * UINT64_C(2654435761)) & (PS_MTL_PF_CACHE_SLOTS - 1U);
        for (size_t probe = 0; probe < PS_MTL_PF_CACHE_SLOTS; probe++) {
            size_t idx = (slot + probe) & (PS_MTL_PF_CACHE_SLOTS - 1U);
            uintptr_t k = atomic_load_explicit(&s_mtl_pf_cache[idx].cls, memory_order_acquire);
            if (k == 0U) {
                break;
            }
            if (k == cval) {
                uintptr_t ival = atomic_load_explicit(&s_mtl_pf_cache[idx].imp, memory_order_relaxed);
                if (ival != 0U) {
                    return ps_mtl_32f_format_kind(((ps_mtl_pf_imp_t)(const void *)ival)(tex, @selector(pixelFormat)));
                }
                goto fallback;
            }
        }
        IMP imp = [cls instancesRespondToSelector:@selector(pixelFormat)]
            ? class_getMethodImplementation(cls, @selector(pixelFormat))
            : NULL;
        os_unfair_lock_lock(&s_mtl_pf_cache_lock);
        for (size_t probe = 0; probe < PS_MTL_PF_CACHE_SLOTS; probe++) {
            size_t idx = (slot + probe) & (PS_MTL_PF_CACHE_SLOTS - 1U);
            uintptr_t cur = atomic_load_explicit(&s_mtl_pf_cache[idx].cls, memory_order_relaxed);
            if (cur == cval) {
                break;
            }
            if (cur == 0U) {
                atomic_store_explicit(&s_mtl_pf_cache[idx].imp, (uintptr_t)(const void *)imp, memory_order_relaxed);
                atomic_store_explicit(&s_mtl_pf_cache[idx].cls, cval, memory_order_release);
                break;
            }
        }
        os_unfair_lock_unlock(&s_mtl_pf_cache_lock);
        if (imp != NULL) {
            return ps_mtl_32f_format_kind(((ps_mtl_pf_imp_t)(const void *)imp)(tex, @selector(pixelFormat)));
        }
    }
fallback:
    if ([tex respondsToSelector:@selector(pixelFormat)]) {
        return ps_mtl_32f_format_kind(((ps_mtl_pf_imp_t)objc_msgSend)(tex, @selector(pixelFormat)));
    }
    NSNumber *tag = objc_getAssociatedObject(tex, &kPSMTLTextureIs32FKey);
    return (tag != nil) ? (uint8_t)tag.unsignedIntegerValue : 0U;
}

static inline BOOL ps_mtl_texture_is_32f(id tex) {
    return ps_mtl_texture_32f_kind(tex) != 0U;
}

static NSString *pt_mtl_mask_comments_preserving_offsets(NSString *source) {
    if (source == nil || source.length == 0U) {
        return source;
    }
    NSUInteger len = source.length;
    unichar *heapChars = malloc(len * sizeof(unichar));
    if (heapChars == NULL) {
        return source;
    }
    [source getCharacters:heapChars range:NSMakeRange(0, len)];

    // Blank // and /* */ comments with spaces while preserving '\n' and exact UTF-16 character offsets.
    BOOL inLineComment = NO;
    BOOL inBlockComment = NO;
    BOOL inString = NO;
    for (NSUInteger i = 0; i < len; i++) {
        unichar c = heapChars[i];
        unichar next = (i + 1U < len) ? heapChars[i + 1U] : 0;
        if (inLineComment) {
            if (c == '\n') {
                inLineComment = NO;
            } else {
                heapChars[i] = ' ';
            }
            continue;
        }
        if (inBlockComment) {
            if (c == '*' && next == '/') {
                heapChars[i] = ' ';
                heapChars[i + 1U] = ' ';
                i++;
                inBlockComment = NO;
            } else if (c != '\n') {
                heapChars[i] = ' ';
            }
            continue;
        }
        if (inString) {
            if (c == '\\' && i + 1U < len) {
                i++;
            } else if (c == '"') {
                inString = NO;
            }
            continue;
        }
        if (c == '"') {
            inString = YES;
        } else if (c == '/' && next == '/') {
            inLineComment = YES;
            heapChars[i] = ' ';
            heapChars[i + 1U] = ' ';
            i++;
        } else if (c == '/' && next == '*') {
            inBlockComment = YES;
            heapChars[i] = ' ';
            heapChars[i + 1U] = ' ';
            i++;
        }
    }
    NSString *masked = [NSString stringWithCharacters:heapChars length:len];
    free(heapChars);
    return masked ?: source;
}

static void pt_mtl_line_and_col_for_location(NSString *source, NSUInteger loc, NSUInteger *outLine, NSUInteger *outCol) {
    NSUInteger line = 1;
    NSUInteger lineStart = 0;
    NSUInteger limit = (loc < source.length) ? loc : source.length;
    for (NSUInteger i = 0; i < limit; i++) {
        if ([source characterAtIndex:i] == '\n') {
            line++;
            lineStart = i + 1;
        }
    }
    if (outLine != NULL) {
        *outLine = line;
    }
    if (outCol != NULL) {
        *outCol = (limit - lineStart) + 1;
    }
}

static void ps_swizzle_mtl_arch_class(Class archCls);

static NSUInteger pt_mtl_default_compile_language_version(void) {
    static NSUInteger s_default_lang_ver = 0;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class optsCls = NSClassFromString(@"MTLCompileOptions");
        SEL langSel = sel_registerName("languageVersion");
        id opts = (optsCls != Nil) ? [optsCls new] : nil;
        if (opts != nil && [opts respondsToSelector:langSel]) {
            s_default_lang_ver = ((NSUInteger (*)(id, SEL))objc_msgSend)(opts, langSel);
        }
    });
    return s_default_lang_ver;
}

static NSString *pt_mtl_format_missing_header_diagnostic(NSString *source, NSString *headerName) {
    NSString *bracketed = [NSString stringWithFormat:@"<%@>", headerName];
    NSRange hdrRange = [source rangeOfString:bracketed];
    if (hdrRange.location == NSNotFound) {
        hdrRange = [source rangeOfString:headerName];
    }
    if (hdrRange.location == NSNotFound) {
        return nil;
    }
    NSUInteger line = 1, col = 10;
    pt_mtl_line_and_col_for_location(source, hdrRange.location, &line, &col);
    NSRange lineRange = [source lineRangeForRange:NSMakeRange(hdrRange.location, 0)];
    NSString *srcLine = [[source substringWithRange:lineRange]
        stringByTrimmingCharactersInSet:[NSCharacterSet newlineCharacterSet]];
    NSMutableString *caret = [NSMutableString stringWithCapacity:(col + hdrRange.length + 1)];
    NSUInteger col0 = (col > 0) ? (col - 1) : 0;
    for (NSUInteger i = 0; i < col0; i++) {
        unichar ch = (i < srcLine.length) ? [srcLine characterAtIndex:i] : ' ';
        [caret appendString:(ch == '\t') ? @"\t" : @" "];
    }
    [caret appendString:@"^"];
    NSUInteger tildes = (hdrRange.length > 1) ? (hdrRange.length - 1) : (headerName.length + 1);
    for (NSUInteger i = 0; i < tildes; i++) {
        [caret appendString:@"~"];
    }
    return [NSString stringWithFormat:
            @"program_source:%lu:%lu: fatal error: '%@' file not found\n%@\n%@",
            (unsigned long)line,
            (unsigned long)col,
            headerName,
            srcLine.length > 0 ? srcLine : [NSString stringWithFormat:@"#include %@", bracketed],
            caret];
}

typedef NS_ENUM(NSInteger, PSMTLIfState) {
    PSMTLIfStateUnknown = 0,
    PSMTLIfStateActive = 1,
    PSMTLIfStateInactive = 2,
};

typedef struct {
    PSMTLIfState state;
    BOOL seenActive;
    BOOL seenUnknown;
} PSMTLIfFrame;

static BOOL pt_mtl_parse_strict_integer(NSString *s, long long *outVal) {
    if (s.length == 0) {
        return NO;
    }
    const char *cstr = [s UTF8String];
    if (cstr == NULL || cstr[0] == '\0') {
        return NO;
    }
    char *endPtr = NULL;
    long long v = strtoll(cstr, &endPtr, 0);
    if (endPtr == cstr) {
        return NO;
    }
    while (*endPtr == 'u' || *endPtr == 'U' || *endPtr == 'l' || *endPtr == 'L') {
        endPtr++;
    }
    if (*endPtr != '\0') {
        return NO;
    }
    if (outVal != NULL) {
        *outVal = v;
    }
    return YES;
}

static NSUInteger pt_mtl_find_top_level_op2(NSString *s, unichar ch) {
    int depth = 0;
    for (NSUInteger i = 0; i + 1 < s.length; i++) {
        unichar c = [s characterAtIndex:i];
        if (c == '(') depth++;
        else if (c == ')') { if (depth > 0) depth--; }
        else if (depth == 0 && c == ch && [s characterAtIndex:i + 1] == ch) {
            return i;
        }
    }
    return NSNotFound;
}

static BOOL pt_mtl_eval_operand(NSString *tok, long long *outVal) {
    if ([tok isEqualToString:@"__METAL_VERSION__"]) {
        if (outVal != NULL) {
            *outVal = 220;
        }
        return YES;
    }
    return pt_mtl_parse_strict_integer(tok, outVal);
}

static PSMTLIfState pt_mtl_eval_compat13_expr(NSString *expr) {
    if (expr == nil) {
        return PSMTLIfStateUnknown;
    }
    NSString *s = [expr stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    while (s.length >= 2 && [s characterAtIndex:0] == '(' && [s characterAtIndex:s.length - 1] == ')') {
        int depth = 0;
        BOOL wrapsAll = YES;
        for (NSUInteger i = 0; i < s.length; i++) {
            unichar ch = [s characterAtIndex:i];
            if (ch == '(') depth++;
            else if (ch == ')') depth--;
            if (depth == 0 && i + 1 < s.length) {
                wrapsAll = NO;
                break;
            }
        }
        if (!wrapsAll) {
            break;
        }
        s = [[s substringWithRange:NSMakeRange(1, s.length - 2)]
             stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    }
    if (s.length == 0) {
        return PSMTLIfStateUnknown;
    }

    NSUInteger orIdx = pt_mtl_find_top_level_op2(s, '|');
    if (orIdx != NSNotFound) {
        PSMTLIfState lhs = pt_mtl_eval_compat13_expr([s substringToIndex:orIdx]);
        PSMTLIfState rhs = pt_mtl_eval_compat13_expr([s substringFromIndex:orIdx + 2]);
        if (lhs == PSMTLIfStateActive || rhs == PSMTLIfStateActive) return PSMTLIfStateActive;
        if (lhs == PSMTLIfStateInactive && rhs == PSMTLIfStateInactive) return PSMTLIfStateInactive;
        return PSMTLIfStateUnknown;
    }
    NSUInteger andIdx = pt_mtl_find_top_level_op2(s, '&');
    if (andIdx != NSNotFound) {
        PSMTLIfState lhs = pt_mtl_eval_compat13_expr([s substringToIndex:andIdx]);
        PSMTLIfState rhs = pt_mtl_eval_compat13_expr([s substringFromIndex:andIdx + 2]);
        if (lhs == PSMTLIfStateInactive || rhs == PSMTLIfStateInactive) return PSMTLIfStateInactive;
        if (lhs == PSMTLIfStateActive && rhs == PSMTLIfStateActive) return PSMTLIfStateActive;
        return PSMTLIfStateUnknown;
    }

    if ([s characterAtIndex:0] == '!' && (s.length < 2 || [s characterAtIndex:1] != '=')) {
        PSMTLIfState inner = pt_mtl_eval_compat13_expr([s substringFromIndex:1]);
        if (inner == PSMTLIfStateActive) return PSMTLIfStateInactive;
        if (inner == PSMTLIfStateInactive) return PSMTLIfStateActive;
        return PSMTLIfStateUnknown;
    }

    NSString *compact = [[s componentsSeparatedByCharactersInSet:[NSCharacterSet whitespaceCharacterSet]]
                         componentsJoinedByString:@""];
    if ([compact isEqualToString:@"defined(__METAL_MACOS__)"] ||
        [compact isEqualToString:@"defined__METAL_MACOS__"]) {
        return PSMTLIfStateInactive;
    }
    if ([compact isEqualToString:@"defined(__METAL_IOS__)"] ||
        [compact isEqualToString:@"defined__METAL_IOS__"]) {
        return PSMTLIfStateActive;
    }

    long long literalVal = 0;
    if (pt_mtl_parse_strict_integer(compact, &literalVal)) {
        return (literalVal != 0) ? PSMTLIfStateActive : PSMTLIfStateInactive;
    }

    static const char * const kOps[] = { ">=", "<=", "==", "!=", ">", "<" };
    for (size_t k = 0; k < sizeof(kOps) / sizeof(kOps[0]); k++) {
        NSString *op = [NSString stringWithUTF8String:kOps[k]];
        NSRange r = [compact rangeOfString:op];
        if (r.location != NSNotFound) {
            long long lhsVal = 0, rhsVal = 0;
            if (pt_mtl_eval_operand([compact substringToIndex:r.location], &lhsVal) &&
                pt_mtl_eval_operand([compact substringFromIndex:r.location + r.length], &rhsVal)) {
                BOOL result = (k == 0) ? (lhsVal >= rhsVal)
                            : (k == 1) ? (lhsVal <= rhsVal)
                            : (k == 2) ? (lhsVal == rhsVal)
                            : (k == 3) ? (lhsVal != rhsVal)
                            : (k == 4) ? (lhsVal > rhsVal)
                                       : (lhsVal < rhsVal);
                return result ? PSMTLIfStateActive : PSMTLIfStateInactive;
            }
            return PSMTLIfStateUnknown;
        }
    }

    return PSMTLIfStateUnknown;
}

static void pt_mtl_push_if_frame(PSMTLIfFrame stack[128], NSUInteger *depth, NSUInteger *overflow, PSMTLIfState st) {
    if (*depth < 128U) {
        stack[(*depth)++] = (PSMTLIfFrame){ st, (st == PSMTLIfStateActive), (st == PSMTLIfStateUnknown) };
    } else {
        (*overflow)++;
    }
}

static NSString *pt_mtl_strip_comments_and_inactive_guard_blocks(NSString *source) {
    if (source == nil || source.length == 0U) {
        return source;
    }
    NSString *masked = pt_mtl_mask_comments_preserving_offsets(source);
    NSArray<NSString *> *lines = [masked componentsSeparatedByString:@"\n"];
    NSMutableArray<NSString *> *outLines = [NSMutableArray arrayWithCapacity:lines.count];
    PSMTLIfFrame ifStack[128];
    NSUInteger stackDepth = 0;
    NSUInteger overflowDepth = 0;
    NSCharacterSet *ws = [NSCharacterSet whitespaceAndNewlineCharacterSet];
    for (NSString *line in lines) {
        NSString *trimmed = [line stringByTrimmingCharactersInSet:ws];
        if ([trimmed hasPrefix:@"#"]) {
            NSString *afterHash = [[trimmed substringFromIndex:1] stringByTrimmingCharactersInSet:ws];
            BOOL isIfndef = [afterHash hasPrefix:@"ifndef"];
            NSUInteger kwLen = isIfndef ? 6U : 5U;
            if ((isIfndef || [afterHash hasPrefix:@"ifdef"]) &&
                (afterHash.length == kwLen || [ws characterIsMember:[afterHash characterAtIndex:kwLen]])) {
                NSString *sym = [[afterHash substringFromIndex:kwLen] stringByTrimmingCharactersInSet:ws];
                NSRange sp = [sym rangeOfCharacterFromSet:ws];
                if (sp.location != NSNotFound) sym = [sym substringToIndex:sp.location];
                PSMTLIfState st = PSMTLIfStateUnknown;
                if ([sym isEqualToString:@"__METAL_MACOS__"]) st = isIfndef ? PSMTLIfStateActive : PSMTLIfStateInactive;
                else if ([sym isEqualToString:@"__METAL_IOS__"]) st = isIfndef ? PSMTLIfStateInactive : PSMTLIfStateActive;
                pt_mtl_push_if_frame(ifStack, &stackDepth, &overflowDepth, st);
                [outLines addObject:line];
                continue;
            }
            if ([afterHash hasPrefix:@"if"] &&
                (afterHash.length == 2 || [ws characterIsMember:[afterHash characterAtIndex:2]] || [afterHash characterAtIndex:2] == '(' || [afterHash characterAtIndex:2] == '!')) {
                pt_mtl_push_if_frame(ifStack, &stackDepth, &overflowDepth, pt_mtl_eval_compat13_expr([afterHash substringFromIndex:2]));
                [outLines addObject:line];
                continue;
            }
            if ([afterHash hasPrefix:@"elif"] &&
                (afterHash.length == 4 || [ws characterIsMember:[afterHash characterAtIndex:4]] || [afterHash characterAtIndex:4] == '(' || [afterHash characterAtIndex:4] == '!')) {
                if (overflowDepth == 0 && stackDepth > 0) {
                    PSMTLIfFrame *top = &ifStack[stackDepth - 1];
                    if (top->seenActive) {
                        top->state = PSMTLIfStateInactive;
                    } else {
                        PSMTLIfState st = pt_mtl_eval_compat13_expr([afterHash substringFromIndex:4]);
                        if (st == PSMTLIfStateInactive) {
                            top->state = PSMTLIfStateInactive;
                        } else if (st == PSMTLIfStateActive) {
                            top->state = top->seenUnknown ? PSMTLIfStateUnknown : PSMTLIfStateActive;
                            top->seenActive = YES;
                        } else {
                            top->state = PSMTLIfStateUnknown;
                            top->seenUnknown = YES;
                        }
                    }
                }
                [outLines addObject:line];
                continue;
            }
            if ([afterHash hasPrefix:@"else"] &&
                (afterHash.length == 4 || [ws characterIsMember:[afterHash characterAtIndex:4]])) {
                if (overflowDepth == 0 && stackDepth > 0) {
                    PSMTLIfFrame *top = &ifStack[stackDepth - 1];
                    if (top->seenActive) {
                        top->state = PSMTLIfStateInactive;
                    } else if (top->seenUnknown) {
                        top->state = PSMTLIfStateUnknown;
                    } else {
                        top->state = PSMTLIfStateActive;
                        top->seenActive = YES;
                    }
                }
                [outLines addObject:line];
                continue;
            }
            if ([afterHash hasPrefix:@"endif"] &&
                (afterHash.length == 5 || [ws characterIsMember:[afterHash characterAtIndex:5]])) {
                if (overflowDepth > 0) {
                    overflowDepth--;
                } else if (stackDepth > 0) {
                    stackDepth--;
                }
                [outLines addObject:line];
                continue;
            }
        }
        BOOL insideInactive = NO;
        for (NSUInteger idx = 0; idx < stackDepth; idx++) {
            if (ifStack[idx].state == PSMTLIfStateInactive) {
                insideInactive = YES;
                break;
            }
        }
        if (insideInactive) {
            [outLines addObject:[@"" stringByPaddingToLength:line.length withString:@" " startingAtIndex:0]];
        } else {
            [outLines addObject:line];
        }
    }
    return [outLines componentsJoinedByString:@"\n"];
}

static BOOL pt_mtl_source_contains_barycentric_attr(NSString *source, NSRange *outRange) {
    if (source.length == 0 || [source rangeOfString:@"barycentric_coord"].location == NSNotFound) {
        return NO;
    }
    static NSRegularExpression *s_baryRe = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        s_baryRe = [NSRegularExpression regularExpressionWithPattern:@"\\[\\[\\s*barycentric_coord\\s*\\]\\]"
                                                             options:0
                                                               error:nil];
    });
    if (s_baryRe == nil) {
        return NO;
    }
    NSTextCheckingResult *m = [s_baryRe firstMatchInString:source options:0 range:NSMakeRange(0, source.length)];
    if (m != nil && m.range.location != NSNotFound) {
        if (outRange != NULL) {
            *outRange = m.range;
        }
        return YES;
    }
    return NO;
}

static NSUInteger pt_mtl_compat_max_language_version(void) {
    if (pt_is_compat13_7_active()) {
        return ((2U << 16) | 2U);
    }
    if (pt_get_reported_ios_version_override(NULL) != NULL) {
        return ((3U << 16) | 2U);
    }
    return 0U;
}

static BOOL pt_mtl_should_reject_source_for_compat13(NSString *source, id options, NSError **outError) {
    if (!pt_is_bypass_enabled()) {
        return NO;
    }
    NSUInteger maxLangVer = pt_mtl_compat_max_language_version();
    if (maxLangVer == 0U) {
        return NO;
    }
    BOOL reject = NO;
    if (options != nil) {
        NSNumber *explicitVer = objc_getAssociatedObject(options, &kPSMTLCompileOptionsExplicitLangVerKey);
        if (explicitVer != nil) {
            if (explicitVer.unsignedIntegerValue > maxLangVer) {
                reject = YES;
            }
        } else {
            os_unfair_lock_lock(&s_mtl_swizzle_lock);
            BOOL hasOptsSetterHook = (s_mtl_slots[PT_MTL_SLOT_OPTS_SET_LANGVER].dict != NULL);
            os_unfair_lock_unlock(&s_mtl_swizzle_lock);
            if (!hasOptsSetterHook) {
                SEL langSel = sel_registerName("languageVersion");
                if ([options respondsToSelector:langSel]) {
                    NSUInteger langVer = ((NSUInteger (*)(id, SEL))objc_msgSend)(options, langSel);
                    NSUInteger defaultVer = pt_mtl_default_compile_language_version();
                    if (langVer > maxLangVer && (defaultVer == 0 || langVer != defaultVer)) {
                        reject = YES;
                    }
                }
            }
        }
    }
    NSString *effectiveSource = nil;
    NSRange baryRange = NSMakeRange(NSNotFound, 0);
    if (!reject && pt_is_compat13_7_active() && source != nil && [source isKindOfClass:[NSString class]] &&
        ([source containsString:@"metal_simdgroup"] ||
         [source containsString:@"simdgroup_multiply"] ||
         [source containsString:@"metal_raytracing"] ||
         [source containsString:@"raytracing::"] ||
         [source containsString:@"barycentric"])) {
        effectiveSource = pt_mtl_strip_comments_and_inactive_guard_blocks(source);
        if ([effectiveSource containsString:@"metal_simdgroup_matrix"] ||
            [effectiveSource containsString:@"simdgroup_multiply_accumulate"] ||
            [effectiveSource containsString:@"metal_raytracing"] ||
            [effectiveSource containsString:@"raytracing::intersector"] ||
            pt_mtl_source_contains_barycentric_attr(effectiveSource, &baryRange)) {
            reject = YES;
        }
    }
    if (!reject) {
        return NO;
    }
    if (outError != NULL) {
        NSString *msg = @"Compilation failed:\nInvalid languageVersion";
        if (effectiveSource != nil && [effectiveSource isKindOfClass:[NSString class]]) {
            NSString *simdMsg = [effectiveSource containsString:@"metal_simdgroup_matrix"]
                ? pt_mtl_format_missing_header_diagnostic(effectiveSource, @"metal_simdgroup_matrix")
                : nil;
            NSString *rtMsg = [effectiveSource containsString:@"metal_raytracing"]
                ? pt_mtl_format_missing_header_diagnostic(effectiveSource, @"metal_raytracing")
                : nil;
            if (simdMsg != nil) {
                msg = simdMsg;
            } else if (rtMsg != nil) {
                msg = rtMsg;
            } else {
                static const struct {
                    const char *needle;
                    const char *diag;
                    BOOL useBary;
                } kDiagCases[] = {
                    { "simdgroup_multiply_accumulate", "error: use of undeclared identifier 'simdgroup_multiply_accumulate'", NO },
                    { "raytracing::intersector", "error: use of undeclared identifier 'raytracing'", NO },
                    { NULL, "error: unknown attribute 'barycentric_coord'", YES },
                };
                for (size_t i = 0; i < sizeof(kDiagCases) / sizeof(kDiagCases[0]); i++) {
                    NSRange r = kDiagCases[i].useBary
                        ? baryRange
                        : [effectiveSource rangeOfString:[NSString stringWithUTF8String:kDiagCases[i].needle]];
                    if (r.location != NSNotFound) {
                        NSUInteger line = 1, col = 1;
                        pt_mtl_line_and_col_for_location(effectiveSource, r.location, &line, &col);
                        msg = [NSString stringWithFormat:@"program_source:%lu:%lu: %s",
                               (unsigned long)line, (unsigned long)col, kDiagCases[i].diag];
                        break;
                    }
                }
            }
        }
        *outError = [NSError errorWithDomain:@"MTLLibraryErrorDomain"
                                        code:3
                                    userInfo:@{
                                        NSLocalizedDescriptionKey : msg
                                    }];
    }
    return YES;
}

static inline uint16_t pt_mtl_read_le16(const uint8_t *p) {
    return (uint16_t)((uint16_t)p[0] | ((uint16_t)p[1] << 8));
}

static inline uint32_t pt_mtl_read_le32(const uint8_t *p) {
    return (uint32_t)p[0] |
           ((uint32_t)p[1] << 8) |
           ((uint32_t)p[2] << 16) |
           ((uint32_t)p[3] << 24);
}

static inline uint64_t pt_mtl_read_le64(const uint8_t *p) {
    return (uint64_t)pt_mtl_read_le32(p) | ((uint64_t)pt_mtl_read_le32(p + 4) << 32);
}

static BOOL pt_mtl_should_reject_metallib_bytes_for_compat13(const uint8_t *bytes, size_t len, NSError **outError) {
    if (!pt_is_bypass_enabled() || !pt_is_compat13_7_active()) {
        return NO;
    }
    if (bytes == NULL || len < 40U || memcmp(bytes, "MTLB", 4) != 0) {
        return NO;
    }
    BOOL reject = NO;
    // Dynamic Metal libraries (fileType == 2) require Metal 2.3 / iOS 14+
    uint8_t fileType = bytes[10];
    if (fileType == 2U) {
        reject = YES;
    }
    if (!reject) {
        uint64_t flOff = pt_mtl_read_le64(bytes + 24);
        uint64_t flSize = pt_mtl_read_le64(bytes + 32);
        if (flOff >= 40ULL && flOff <= (uint64_t)len - 4ULL && flSize >= 4ULL) {
            uint64_t maxEnd = (uint64_t)len;
            uint64_t entriesStart = flOff + 4ULL;
            uint64_t entriesEnd = (flSize <= maxEnd - entriesStart) ? (entriesStart + flSize) : maxEnd;
            uint32_t entryCount = pt_mtl_read_le32(bytes + flOff);
            uint64_t pos = entriesStart;
            for (uint32_t e = 0; e < entryCount && e < 4096U && pos + 4ULL <= entriesEnd; e++) {
                uint32_t entrySize = pt_mtl_read_le32(bytes + pos);
                if (entrySize < 4U || (uint64_t)entrySize > entriesEnd - pos) {
                    break;
                }
                uint64_t tagPos = pos + 4ULL;
                uint64_t entryEnd = pos + (uint64_t)entrySize;
                while (tagPos + 4ULL <= entryEnd) {
                    if (memcmp(bytes + tagPos, "ENDT", 4) == 0) {
                        break;
                    }
                    if (tagPos + 6ULL > entryEnd) {
                        break;
                    }
                    uint16_t tagLen = pt_mtl_read_le16(bytes + tagPos + 4ULL);
                    if (tagPos + 6ULL + (uint64_t)tagLen > entryEnd) {
                        break;
                    }
                    if (memcmp(bytes + tagPos, "VERS", 4) == 0 && tagLen >= 8U) {
                        uint16_t langMaj = pt_mtl_read_le16(bytes + tagPos + 10ULL);
                        uint16_t langMin = pt_mtl_read_le16(bytes + tagPos + 12ULL);
                        if (langMaj > 2U || (langMaj == 2U && langMin > 2U)) {
                            reject = YES;
                            break;
                        }
                    }
                    tagPos += 6ULL + (uint64_t)tagLen;
                }
                if (reject) {
                    break;
                }
                pos = entryEnd;
            }
        }
    }
    if (reject && outError != NULL) {
        *outError = [NSError errorWithDomain:@"MTLLibraryErrorDomain"
                                        code:1
                                    userInfo:@{
                                        NSLocalizedDescriptionKey : @"Unsupported Metal library version"
                                    }];
    }
    return reject;
}

static size_t pt_mtl_metallib_metadata_extent(const uint8_t hdr[40], uint64_t total) {
    uint64_t flOff = pt_mtl_read_le64(hdr + 24);
    uint64_t flSize = pt_mtl_read_le64(hdr + 32);
    size_t need = 40U;
    if (flOff >= 40ULL && flOff < total && flSize <= (2ULL * 1024ULL * 1024ULL)) {
        uint64_t end = flOff + 4ULL + flSize;
        if (end > total) {
            end = total;
        }
        if (end <= (2ULL * 1024ULL * 1024ULL)) {
            need = (size_t)end;
        }
    }
    return need;
}

static size_t pt_mtl_copy_dispatch_data_prefix(dispatch_data_t ddata, uint8_t *dst, size_t maxBytes) {
    __block size_t copied = 0;
    dispatch_data_apply(ddata, ^bool(dispatch_data_t region, size_t offset, const void *buffer, size_t size) {
        (void)region;
        if (offset >= maxBytes) {
            return false;
        }
        size_t take = (offset + size > maxBytes) ? (maxBytes - offset) : size;
        memcpy(dst + offset, buffer, take);
        if (offset + take > copied) {
            copied = offset + take;
        }
        return copied < maxBytes;
    });
    return copied;
}

static BOOL pt_mtl_should_reject_metallib_dispatch_data_for_compat13(id dataObj, NSError **outError) {
    if (!pt_is_bypass_enabled() || !pt_is_compat13_7_active() || dataObj == nil) {
        return NO;
    }
    dispatch_data_t ddata = (dispatch_data_t)dataObj;
    size_t total = dispatch_data_get_size(ddata);
    if (total < 40U) {
        return NO;
    }
    uint8_t hdr[40];
    size_t copied = pt_mtl_copy_dispatch_data_prefix(ddata, hdr, sizeof(hdr));
    if (copied < sizeof(hdr) || memcmp(hdr, "MTLB", 4) != 0) {
        return NO;
    }
    if (hdr[10] == 2U) {
        return pt_mtl_should_reject_metallib_bytes_for_compat13(hdr, sizeof(hdr), outError);
    }
    size_t need = pt_mtl_metallib_metadata_extent(hdr, (uint64_t)total);
    uint8_t *buf = malloc(need);
    if (buf == NULL) {
        return NO;
    }
    size_t got = pt_mtl_copy_dispatch_data_prefix(ddata, buf, need);
    BOOL reject = pt_mtl_should_reject_metallib_bytes_for_compat13(buf, got, outError);
    free(buf);
    return reject;
}

static BOOL pt_mtl_should_reject_metallib_path_for_compat13(NSString *path, NSError **outError) {
    if (!pt_is_bypass_enabled() || !pt_is_compat13_7_active() || path.length == 0) {
        return NO;
    }
    NSString *resolved = ps_resolve_virtual_nsstring_path(path);
    const char *cpath = [resolved fileSystemRepresentation];
    if (cpath == NULL || cpath[0] == '\0') {
        return NO;
    }
    int fd = open(cpath, O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        return NO;
    }
    uint8_t hdr[40];
    ssize_t n = pread(fd, hdr, sizeof(hdr), 0);
    if (n < (ssize_t)sizeof(hdr) || memcmp(hdr, "MTLB", 4) != 0) {
        close(fd);
        return NO;
    }
    if (hdr[10] == 2U) {
        close(fd);
        return pt_mtl_should_reject_metallib_bytes_for_compat13(hdr, sizeof(hdr), outError);
    }
    struct stat st;
    uint64_t total = (fstat(fd, &st) == 0 && st.st_size > 0) ? (uint64_t)st.st_size : (uint64_t)n;
    size_t need = pt_mtl_metallib_metadata_extent(hdr, total);
    uint8_t *buf = malloc(need);
    if (buf == NULL) {
        close(fd);
        return NO;
    }
    size_t filled = 0;
    while (filled < need) {
        ssize_t r = pread(fd, buf + filled, need - filled, (off_t)filled);
        if (r < 0 && errno == EINTR) continue;
        if (r <= 0) break;
        filled += (size_t)r;
    }
    close(fd);
    BOOL reject = pt_mtl_should_reject_metallib_bytes_for_compat13(buf, filled, outError);
    free(buf);
    return reject;
}

static void ps_swizzle_mtl_library_class(Class cls);
static void ps_swizzle_mtl_function_class(Class cls);
static void ps_swizzle_mtl_argument_encoder_class(Class cls);
static void ps_swizzle_mtl_command_queue_class(Class cls);
static void ps_swizzle_mtl_command_buffer_class(Class cls);
static void ps_swizzle_mtl_compute_encoder_class(Class cls);
static void ps_swizzle_mtl_render_encoder_class(Class cls);

static BOOL pt_mtl_class_already_swizzled(Class cls) {
    if (cls == Nil) {
        return YES;
    }
    uintptr_t cptr = (uintptr_t)(__bridge const void *)cls;
    size_t start = (size_t)(((uint64_t)(cptr >> 3) * 11400714819323198485ULL) >> 56) & (PS_MTL_SWIZZLED_FAST_SLOTS - 1U);
    for (size_t probe = 0; probe < PS_MTL_SWIZZLED_FAST_SLOTS; probe++) {
        size_t idx = (start + probe) & (PS_MTL_SWIZZLED_FAST_SLOTS - 1U);
        uintptr_t cur = atomic_load_explicit(&s_mtl_swizzled_fast[idx], memory_order_acquire);
        if (cur == cptr) {
            return YES;
        }
        if (cur == 0U) {
            break;
        }
    }
    os_unfair_lock_lock(&s_mtl_swizzle_lock);
    if (s_mtl_swizzled_classes == NULL) {
        s_mtl_swizzled_classes = CFSetCreateMutable(kCFAllocatorDefault, 0, NULL);
    }
    BOOL seen = (s_mtl_swizzled_classes != NULL && CFSetContainsValue(s_mtl_swizzled_classes, (__bridge const void *)cls));
    if (!seen && s_mtl_swizzled_classes != NULL) {
        CFSetAddValue(s_mtl_swizzled_classes, (__bridge const void *)cls);
    }
    os_unfair_lock_unlock(&s_mtl_swizzle_lock);
    for (size_t probe = 0; probe < PS_MTL_SWIZZLED_FAST_SLOTS; probe++) {
        size_t idx = (start + probe) & (PS_MTL_SWIZZLED_FAST_SLOTS - 1U);
        uintptr_t expected = 0U;
        uintptr_t cur = atomic_load_explicit(&s_mtl_swizzled_fast[idx], memory_order_acquire);
        if (cur == cptr) {
            break;
        }
        if (cur == 0U &&
            atomic_compare_exchange_strong_explicit(&s_mtl_swizzled_fast[idx], &expected, cptr,
                                                    memory_order_release, memory_order_relaxed)) {
            break;
        }
    }
    return seen;
}

#define PT_MTL_CB_FAST_SLOTS 16U
static _Atomic(uintptr_t) s_mtl_cb_swizzled_fast[PT_MTL_CB_FAST_SLOTS] = {0};

static BOOL pt_mtl_cb_encoder_swizzle_needed_once(Class cls) {
    if (cls == Nil) {
        return NO;
    }
    uintptr_t cptr = (uintptr_t)(__bridge const void *)cls;
    size_t fast_slot = ((cptr >> 4U) * UINT64_C(2654435761)) & (PT_MTL_CB_FAST_SLOTS - 1U);
    if (atomic_load_explicit(&s_mtl_cb_swizzled_fast[fast_slot], memory_order_acquire) == cptr) {
        return NO;
    }
    os_unfair_lock_lock(&s_mtl_swizzle_lock);
    if (s_mtl_cb_enc_swizzled_classes == NULL) {
        s_mtl_cb_enc_swizzled_classes = CFSetCreateMutable(kCFAllocatorDefault, 0, NULL);
    }
    BOOL seen = (s_mtl_cb_enc_swizzled_classes != NULL &&
                 CFSetContainsValue(s_mtl_cb_enc_swizzled_classes, (__bridge const void *)cls));
    if (!seen && s_mtl_cb_enc_swizzled_classes != NULL) {
        CFSetAddValue(s_mtl_cb_enc_swizzled_classes, (__bridge const void *)cls);
    }
    os_unfair_lock_unlock(&s_mtl_swizzle_lock);
    if (seen) {
        atomic_store_explicit(&s_mtl_cb_swizzled_fast[fast_slot], cptr, memory_order_release);
    }
    return !seen;
}

static NSString *pt_mtl_apply_ios_source_prefix(NSString *source) {
    if (source == nil || ![source isKindOfClass:[NSString class]]) {
        return source;
    }
    if ([source hasPrefix:@"\uFEFF"]) {
        source = [source substringFromIndex:1];
    }
    if ([source hasPrefix:@"#undef __METAL_MACOS__\n"]) {
        return source;
    }
    return [@"#undef __METAL_MACOS__\n#define __METAL_IOS__ 1\n#line 1\n" stringByAppendingString:source];
}

static NSString *pt_mtl_rewrite_source_for_apple5_32f(NSString *source, const void *caller) {
    if (source == nil || ![source isKindOfClass:[NSString class]] ||
        !ps_mtl_needs_32f_emulation() ||
        ps_is_effective_system_or_playtools_caller(caller) ||
        ![source containsString:@"<float"] ||
        ![source containsString:@"constexpr"] ||
        (![source containsString:@"linear"] && ![source containsString:@"max_anisotropy"])) {
        return nil;
    }
    static NSRegularExpression *s_constexprSamplerRegex = nil;
    static NSRegularExpression *s_linearFilterRegex = nil;
    static NSRegularExpression *s_maxAnisoRegex = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        s_constexprSamplerRegex = [NSRegularExpression
            regularExpressionWithPattern:@"constexpr\\s+sampler\\b[^;]*;"
                                 options:NSRegularExpressionDotMatchesLineSeparators
                                   error:nil];
        s_linearFilterRegex = [NSRegularExpression
            regularExpressionWithPattern:@"\\b(min_filter|mag_filter|mip_filter|filter)\\s*::\\s*linear\\b"
                                 options:0
                                   error:nil];
        s_maxAnisoRegex = [NSRegularExpression
            regularExpressionWithPattern:@"\\bmax_anisotropy\\s*\\(\\s*([^)]+)\\)"
                                 options:0
                                   error:nil];
    });
    if (s_constexprSamplerRegex == nil || s_linearFilterRegex == nil || s_maxAnisoRegex == nil) {
        return nil;
    }
    NSString *masked = pt_mtl_mask_comments_preserving_offsets(source);
    if (masked == nil || ![masked containsString:@"<float"]) {
        return nil;
    }
    NSArray<NSTextCheckingResult *> *matches =
        [s_constexprSamplerRegex matchesInString:masked options:0 range:NSMakeRange(0, masked.length)];
    if (matches.count == 0) {
        return nil;
    }
    NSMutableString *rewritten = nil;
    for (NSInteger i = (NSInteger)matches.count - 1; i >= 0; i--) {
        NSRange declRange = matches[(NSUInteger)i].range;
        NSString *maskedDecl = [masked substringWithRange:declRange];
        NSArray<NSTextCheckingResult *> *filterMatches =
            [s_linearFilterRegex matchesInString:maskedDecl options:0 range:NSMakeRange(0, maskedDecl.length)];
        NSArray<NSTextCheckingResult *> *anisoMatches =
            [s_maxAnisoRegex matchesInString:maskedDecl options:0 range:NSMakeRange(0, maskedDecl.length)];
        if (filterMatches.count == 0 && anisoMatches.count == 0) {
            continue;
        }
        NSMutableArray<NSArray *> *edits = [NSMutableArray arrayWithCapacity:(filterMatches.count + anisoMatches.count)];
        for (NSTextCheckingResult *fm in filterMatches) {
            NSRange filterKindRange = [fm rangeAtIndex:1];
            if (filterKindRange.location == NSNotFound) {
                continue;
            }
            NSString *filterKind = [maskedDecl substringWithRange:filterKindRange];
            NSRange absRange = NSMakeRange(declRange.location + fm.range.location, fm.range.length);
            [edits addObject:@[ [NSValue valueWithRange:absRange], [filterKind stringByAppendingString:@"::nearest"] ]];
        }
        for (NSTextCheckingResult *am in anisoMatches) {
            NSRange argRange = [am rangeAtIndex:1];
            if (argRange.location == NSNotFound) {
                continue;
            }
            NSString *argVal = [[maskedDecl substringWithRange:argRange]
                stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if ([argVal isEqualToString:@"1"] || [argVal isEqualToString:@"1u"] || [argVal isEqualToString:@"1U"]) {
                continue;
            }
            NSRange absRange = NSMakeRange(declRange.location + am.range.location, am.range.length);
            [edits addObject:@[ [NSValue valueWithRange:absRange], @"max_anisotropy(1)" ]];
        }
        [edits sortUsingComparator:^NSComparisonResult(NSArray *a, NSArray *b) {
            NSUInteger locA = ((NSValue *)a[0]).rangeValue.location;
            NSUInteger locB = ((NSValue *)b[0]).rangeValue.location;
            if (locA > locB) return NSOrderedAscending;
            if (locA < locB) return NSOrderedDescending;
            return NSOrderedSame;
        }];
        for (NSArray *ed in edits) {
            if (rewritten == nil) {
                rewritten = [source mutableCopy];
            }
            [rewritten replaceCharactersInRange:((NSValue *)ed[0]).rangeValue withString:(NSString *)ed[1]];
        }
    }
    return rewritten;
}

static void pt_mtl_prepare_options_and_source(NSString *source,
                                              id options,
                                              const void *caller,
                                              NSString **outSource,
                                              id *outOptions,
                                              NSString **outNearestSource) {
    NSString *finalSource = source;
    NSString *nearestSource = nil;
    id finalOptions = options;
    if (pt_is_bypass_enabled() && !ps_is_effective_system_or_playtools_caller(caller)) {
        if (finalSource != nil && [finalSource isKindOfClass:[NSString class]]) {
            NSString *rewrittenNearest = pt_mtl_rewrite_source_for_apple5_32f(finalSource, caller);
            finalSource = pt_mtl_apply_ios_source_prefix(finalSource);
            if (rewrittenNearest != nil) {
                nearestSource = pt_mtl_apply_ios_source_prefix(rewrittenNearest);
            }
        }
        NSUInteger maxLangVer = pt_mtl_compat_max_language_version();
        if (maxLangVer != 0U) {
            if (finalOptions == nil) {
                Class optsCls = NSClassFromString(@"MTLCompileOptions");
                if (optsCls != Nil) {
                    finalOptions = [optsCls new];
                }
            } else if (objc_getAssociatedObject(finalOptions, &kPSMTLCompileOptionsExplicitLangVerKey) == nil &&
                       [finalOptions respondsToSelector:@selector(copy)]) {
                finalOptions = [finalOptions copy];
            }
            if (finalOptions != nil &&
                objc_getAssociatedObject(options ?: finalOptions, &kPSMTLCompileOptionsExplicitLangVerKey) == nil) {
                SEL setLangSel = sel_registerName("setLanguageVersion:");
                if ([finalOptions respondsToSelector:setLangSel]) {
                    ((void (*)(id, SEL, NSUInteger))objc_msgSend)(finalOptions, setLangSel, maxLangVer);
                }
            }
        }
    }
    if (outSource != NULL) {
        *outSource = finalSource;
    }
    if (outOptions != NULL) {
        *outOptions = finalOptions;
    }
    if (outNearestSource != NULL) {
        *outNearestSource = nearestSource;
    }
}

static void ps_mtl_attach_library_32f_info(id library, id device, NSString *nearestSource, id compileOptions) {
    if (library == nil) {
        return;
    }
    ps_swizzle_mtl_library_class(object_getClass(library));
    if (device == nil || nearestSource == nil) {
        return;
    }
    PSMTLLibrary32FInfo *info = [[PSMTLLibrary32FInfo alloc] init];
    info->_device = device;
    info->_nearestSource = [nearestSource copy];
    info->_compileOptionsCopy = ps_mtl_copy_if_supported(compileOptions);
    objc_setAssociatedObject(library, &kPSMTLLibrary32FInfoKey, info, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static NSData *ps_mtl_owned_data(uint8_t *bytes, size_t len) {
    if (bytes == NULL || len == 0U) {
        free(bytes);
        return nil;
    }
    return [[NSData alloc] initWithBytesNoCopy:bytes
                                        length:len
                                   deallocator:^(void *mem, NSUInteger length) {
                                       (void)length;
                                       free(mem);
                                   }];
}

static void ps_mtl_hash_fnv1a_bytes(uint64_t *h1, uint64_t *h2, const void *data, size_t len) {
    const uint8_t *p = (const uint8_t *)data;
    for (size_t i = 0; i < len; i++) {
        uint64_t b = (uint64_t)p[i];
        *h1 = (*h1 ^ b) * UINT64_C(1099511628211);
        *h2 = (*h2 ^ (b + 0x9eU)) * UINT64_C(1099511628211);
    }
}

static os_unfair_lock s_mtl_cache_dir_lock = OS_UNFAIR_LOCK_INIT;
static char s_mtl_cached_data_root[PATH_MAX] = {0};
static char s_mtl_cached_cache_dir[PATH_MAX] = {0};
static BOOL s_mtl_cached_dir_ready = NO;

static BOOL ps_mtl_ensure_cache_dir(char *out_dir, size_t out_cap) {
    if (!pt_ensure_data_container_map() || s_real_data_container_len == 0U || s_real_data_container_dir[0] != '/') {
        return NO;
    }
    os_unfair_lock_lock(&s_mtl_cache_dir_lock);
    if (s_mtl_cached_dir_ready &&
        strcmp(s_mtl_cached_data_root, s_real_data_container_dir) == 0 &&
        strlcpy(out_dir, s_mtl_cached_cache_dir, out_cap) < out_cap) {
        os_unfair_lock_unlock(&s_mtl_cache_dir_lock);
        return YES;
    }
    os_unfair_lock_unlock(&s_mtl_cache_dir_lock);

    char lib_dir[PATH_MAX];
    char caches_dir[PATH_MAX];
    if (snprintf(lib_dir, sizeof(lib_dir), "%s/Library", s_real_data_container_dir) <= 0 ||
        snprintf(caches_dir, sizeof(caches_dir), "%s/Library/Caches", s_real_data_container_dir) <= 0) {
        return NO;
    }
    int dn = snprintf(out_dir, out_cap, "%s/Library/Caches/.pt_metallib_cache", s_real_data_container_dir);
    if (dn <= 0 || (size_t)dn >= out_cap) {
        return NO;
    }
    (void)mkdir(lib_dir, 0755);
    (void)mkdir(caches_dir, 0755);
    (void)mkdir(out_dir, 0700);
    struct stat cst;
    BOOL ok = (lstat(out_dir, &cst) == 0 && S_ISDIR(cst.st_mode));
    if (ok) {
        os_unfair_lock_lock(&s_mtl_cache_dir_lock);
        strlcpy(s_mtl_cached_data_root, s_real_data_container_dir, sizeof(s_mtl_cached_data_root));
        strlcpy(s_mtl_cached_cache_dir, out_dir, sizeof(s_mtl_cached_cache_dir));
        s_mtl_cached_dir_ready = YES;
        os_unfair_lock_unlock(&s_mtl_cache_dir_lock);
    }
    return ok;
}

typedef struct {
    char name[NAME_MAX + 1];
    time_t mtime;
    off_t size;
} ps_mtl_cache_entry_t;

static void ps_mtl_prune_cache_dir_if_needed(const char *cache_dir, const char *keep_basename) {
    if (cache_dir == NULL || cache_dir[0] == '\0') {
        return;
    }
    DIR *dp = opendir(cache_dir);
    if (dp == NULL) {
        return;
    }
    const size_t kMaxList = 128U;
    ps_mtl_cache_entry_t *entries = (ps_mtl_cache_entry_t *)calloc(kMaxList, sizeof(ps_mtl_cache_entry_t));
    size_t count = 0U;
    uint64_t total_bytes = 0ULL;
    time_t now = time(NULL);
    struct dirent *de = NULL;
    char full[PATH_MAX];
    while ((de = readdir(dp)) != NULL) {
        const char *nm = de->d_name;
        if (nm[0] == '\0' || strcmp(nm, ".") == 0 || strcmp(nm, "..") == 0) {
            continue;
        }
        int n = snprintf(full, sizeof(full), "%s/%s", cache_dir, nm);
        if (n <= 0 || (size_t)n >= sizeof(full)) {
            continue;
        }
        struct stat st;
        if (lstat(full, &st) != 0 || !S_ISREG(st.st_mode)) {
            continue;
        }
        if (strncmp(nm, ".pt_metallib_tmp_", 17) == 0) {
            if (now > st.st_mtimespec.tv_sec && (now - st.st_mtimespec.tv_sec) > 300) {
                (void)unlink(full);
            }
            continue;
        }
        if (strncmp(nm, ".pt_metallib_", 13) != 0) {
            continue;
        }
        total_bytes += (uint64_t)st.st_size;
        if (entries != NULL && count < kMaxList &&
            (keep_basename == NULL || strcmp(nm, keep_basename) != 0)) {
            strlcpy(entries[count].name, nm, sizeof(entries[count].name));
            entries[count].mtime = st.st_mtimespec.tv_sec;
            entries[count].size = st.st_size;
            count++;
        }
    }
    (void)closedir(dp);
    if (entries == NULL) {
        return;
    }
    const uint64_t kMaxBytes = 256ULL * 1024ULL * 1024ULL;
    const size_t kMaxFiles = 16U;
    size_t live_files = count + ((keep_basename != NULL) ? 1U : 0U);
    if (live_files > kMaxFiles || total_bytes > kMaxBytes) {
        for (size_t i = 0; i < count; i++) {
            for (size_t j = i + 1; j < count; j++) {
                if (entries[j].mtime < entries[i].mtime) {
                    ps_mtl_cache_entry_t tmp = entries[i];
                    entries[i] = entries[j];
                    entries[j] = tmp;
                }
            }
        }
        for (size_t i = 0; i < count && (live_files > kMaxFiles || total_bytes > kMaxBytes); i++) {
            int n = snprintf(full, sizeof(full), "%s/%s", cache_dir, entries[i].name);
            if (n > 0 && (size_t)n < sizeof(full) && unlink(full) == 0) {
                live_files--;
                if (total_bytes >= (uint64_t)entries[i].size) {
                    total_bytes -= (uint64_t)entries[i].size;
                } else {
                    total_bytes = 0ULL;
                }
            }
        }
    }
    free(entries);
}

static BOOL ps_mtl_write_cache_file_atomic(const char *cache_dir,
                                           const char *target_path,
                                           const char *key_hex,
                                           const uint8_t *bytes,
                                           size_t len) {
    static _Atomic uint64_t s_tmp_seq = 0;
    uint64_t seq = atomic_fetch_add_explicit(&s_tmp_seq, 1ULL, memory_order_relaxed);
    char tmp_path[PATH_MAX];
    int tn = snprintf(tmp_path, sizeof(tmp_path), "%s/.pt_metallib_tmp_%d_%llu_%s.tmp",
                      cache_dir, (int)getpid(), (unsigned long long)seq, key_hex);
    if (tn <= 0 || (size_t)tn >= sizeof(tmp_path)) {
        return NO;
    }
    int fd = open(tmp_path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (fd < 0) {
        return NO;
    }
    size_t written = 0U;
    BOOL ok = YES;
    while (written < len) {
        ssize_t n = write(fd, bytes + written, len - written);
        if (n > 0) {
            written += (size_t)n;
        } else if (n < 0 && errno == EINTR) {
            continue;
        } else {
            ok = NO;
            break;
        }
    }
    (void)close(fd);
    if (!ok || rename(tmp_path, target_path) != 0) {
        (void)unlink(tmp_path);
        return NO;
    }
    return YES;
}

static dispatch_queue_t ps_mtl_cache_io_queue(void) {
    static dispatch_queue_t s_q = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        s_q = dispatch_queue_create(NULL, DISPATCH_QUEUE_SERIAL);
    });
    return s_q;
}

static NSData *ps_mtl_load_or_build_nearest_metallib_for_path(NSString *resolvedPath, const struct stat *expectedStat) {
    if (resolvedPath.length == 0) {
        return nil;
    }
    const char *cpath = [resolvedPath fileSystemRepresentation];
    if (cpath == NULL || cpath[0] == '\0') {
        return nil;
    }
#define PT_MTLB_MAX_SIZE (256U * 1024U * 1024U)
    pt_enter_internal_scope();
    struct stat st;
    if (stat(cpath, &st) != 0 || st.st_size <= 0 || st.st_size > (off_t)PT_MTLB_MAX_SIZE) {
        pt_leave_internal_scope();
        return nil;
    }
    if (expectedStat != NULL &&
        (st.st_ino != expectedStat->st_ino ||
         st.st_size != expectedStat->st_size ||
         st.st_mtimespec.tv_sec != expectedStat->st_mtimespec.tv_sec ||
         st.st_mtimespec.tv_nsec != expectedStat->st_mtimespec.tv_nsec)) {
        pt_leave_internal_scope();
        return nil;
    }

    uint64_t h1 = UINT64_C(14695981039346656037);
    uint64_t h2 = UINT64_C(0x517cc1b727220a95);
    uint64_t meta[5] = {
        2ULL,
        (uint64_t)st.st_size,
        (uint64_t)st.st_mtimespec.tv_sec,
        (uint64_t)st.st_mtimespec.tv_nsec,
        (uint64_t)st.st_ino
    };
    ps_mtl_hash_fnv1a_bytes(&h1, &h2, meta, sizeof(meta));
    ps_mtl_hash_fnv1a_bytes(&h1, &h2, cpath, strlen(cpath));
    char key_hex[33];
    snprintf(key_hex, sizeof(key_hex), "%016llx%016llx", (unsigned long long)h1, (unsigned long long)h2);

    char cache_dir[PATH_MAX];
    char nochange_path[PATH_MAX];
    char cached_lib_path[PATH_MAX];
    char cached_lib_name[96];
    BOOL has_cache_dir = ps_mtl_ensure_cache_dir(cache_dir, sizeof(cache_dir));
    nochange_path[0] = '\0';
    cached_lib_path[0] = '\0';
    cached_lib_name[0] = '\0';
    if (has_cache_dir) {
        int n1 = snprintf(nochange_path, sizeof(nochange_path), "%s/.pt_metallib_%s.nochange", cache_dir, key_hex);
        int n2 = snprintf(cached_lib_path, sizeof(cached_lib_path), "%s/.pt_metallib_%s.metallib", cache_dir, key_hex);
        snprintf(cached_lib_name, sizeof(cached_lib_name), ".pt_metallib_%s.metallib", key_hex);
        if (n1 <= 0 || (size_t)n1 >= sizeof(nochange_path) || n2 <= 0 || (size_t)n2 >= sizeof(cached_lib_path)) {
            has_cache_dir = NO;
        }
    }

    if (has_cache_dir) {
        struct stat chk;
        if (stat(nochange_path, &chk) == 0) {
            pt_leave_internal_scope();
            return nil;
        }
        if (stat(cached_lib_path, &chk) == 0 && chk.st_size == st.st_size) {
            NSString *cacheLibStr = [NSString stringWithUTF8String:cached_lib_path];
            NSData *mappedCached = (cacheLibStr.length > 0)
                ? [NSData dataWithContentsOfFile:cacheLibStr options:NSDataReadingMappedIfSafe error:nil]
                : nil;
            if (mappedCached.length == (NSUInteger)st.st_size) {
                pt_leave_internal_scope();
                return mappedCached;
            }
        }
    }

    NSData *raw = [NSData dataWithContentsOfFile:resolvedPath options:NSDataReadingMappedIfSafe error:nil];
    if (raw.length == 0 || raw.bytes == NULL) {
        pt_leave_internal_scope();
        return nil;
    }

    uint8_t *patched = NULL;
    size_t patchedLen = 0U;
    BOOL changed = pt_metallib_rewrite_constexpr_samplers_nearest(
        (const uint8_t *)raw.bytes, raw.length, &patched, &patchedLen);
    if (!changed || patched == NULL || patchedLen == 0U) {
        free(patched);
        if (has_cache_dir) {
            NSString *dirObj = [NSString stringWithUTF8String:cache_dir];
            NSString *targetObj = [NSString stringWithUTF8String:nochange_path];
            NSString *keyObj = [NSString stringWithUTF8String:key_hex];
            dispatch_async(ps_mtl_cache_io_queue(), ^{
                static const uint8_t kSentinel = 1U;
                pt_enter_internal_scope();
                (void)ps_mtl_write_cache_file_atomic(
                    dirObj.fileSystemRepresentation,
                    targetObj.fileSystemRepresentation,
                    keyObj.UTF8String,
                    &kSentinel,
                    1U);
                pt_leave_internal_scope();
            });
        }
        pt_leave_internal_scope();
        return nil;
    }

    NSData *patchedData = ps_mtl_owned_data(patched, patchedLen);
    if (has_cache_dir && patchedData != nil) {
        NSString *dirObj = [NSString stringWithUTF8String:cache_dir];
        NSString *targetObj = [NSString stringWithUTF8String:cached_lib_path];
        NSString *keyObj = [NSString stringWithUTF8String:key_hex];
        NSString *keepObj = [NSString stringWithUTF8String:cached_lib_name];
        dispatch_async(ps_mtl_cache_io_queue(), ^{
            pt_enter_internal_scope();
            const char *cdir = dirObj.fileSystemRepresentation;
            const char *ctarget = targetObj.fileSystemRepresentation;
            if (ps_mtl_write_cache_file_atomic(
                    cdir, ctarget, keyObj.UTF8String, (const uint8_t *)patchedData.bytes, patchedData.length)) {
                ps_mtl_prune_cache_dir_if_needed(cdir, keepObj.UTF8String);
            }
            pt_leave_internal_scope();
        });
    }
    pt_leave_internal_scope();
    return patchedData;
}

static void ps_mtl_attach_library_32f_dispatch_data_if_needed(id library, id device, id ddataObj) {
    if (library == nil) {
        return;
    }
    ps_swizzle_mtl_library_class(object_getClass(library));
    if (device == nil || ddataObj == nil || !ps_mtl_needs_32f_emulation()) {
        return;
    }
    dispatch_data_t ddata = (dispatch_data_t)ddataObj;
    size_t total = dispatch_data_get_size(ddata);
    if (total == 0U || total > PT_MTLB_MAX_SIZE) {
        return;
    }
    const void *mappedPtr = NULL;
    size_t mappedSize = 0U;
    dispatch_data_t contig = dispatch_data_create_map(ddata, &mappedPtr, &mappedSize);
    if (contig == nil || mappedPtr == NULL || mappedSize == 0U || mappedSize > PT_MTLB_MAX_SIZE) {
        (void)contig;
        return;
    }
    uint8_t *patched = NULL;
    size_t patchedLen = 0U;
    BOOL changed = pt_metallib_rewrite_constexpr_samplers_nearest(
        (const uint8_t *)mappedPtr, mappedSize, &patched, &patchedLen);
    (void)contig;
    if (!changed || patched == NULL || patchedLen == 0U) {
        free(patched);
        return;
    }
    NSData *patchedData = ps_mtl_owned_data(patched, patchedLen);
    PSMTLLibrary32FInfo *info = [[PSMTLLibrary32FInfo alloc] init];
    info->_device = device;
    info->_nearestMetallibData = patchedData;
    objc_setAssociatedObject(library, &kPSMTLLibrary32FInfoKey, info, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void ps_mtl_attach_library_32f_path_if_needed(id library, id device, NSString *path) {
    if (library == nil) {
        return;
    }
    ps_swizzle_mtl_library_class(object_getClass(library));
    if (device == nil || path.length == 0 || !ps_mtl_needs_32f_emulation()) {
        return;
    }
    NSString *resolved = ps_resolve_virtual_nsstring_path(path);
    if (resolved.length == 0) {
        return;
    }
    pt_ensure_bundle_path_map();
    const char *cpath = [resolved fileSystemRepresentation];
    BOOL inBundle = NO;
    if (cpath != NULL && s_real_app_bundle_len > 0U && s_real_app_bundle_dir[0] == '/') {
        const char *work = cpath;
        if (strncasecmp(work, "/System/Volumes/Data/", 21) == 0) {
            work += 20;
        }
        inBundle = (pt_match_prefix_modulo_private(work, s_real_app_bundle_dir, s_real_app_bundle_len) != NULL);
    }
    if (inBundle && cpath != NULL) {
        struct stat st;
        pt_enter_internal_scope();
        int sret = stat(cpath, &st);
        pt_leave_internal_scope();
        if (sret == 0 && st.st_size > 0 && st.st_size <= (off_t)PT_MTLB_MAX_SIZE) {
            PSMTLLibrary32FInfo *info = [[PSMTLLibrary32FInfo alloc] init];
            info->_device = device;
            info->_sourceMetallibPath = [resolved copy];
            info->_sourceExpectedStat = st;
            info->_hasSourceExpectedStat = YES;
            objc_setAssociatedObject(library, &kPSMTLLibrary32FInfoKey, info, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            return;
        }
    }
    NSData *patchedData = ps_mtl_load_or_build_nearest_metallib_for_path(resolved, NULL);
    if (patchedData == nil || patchedData.length == 0) {
        return;
    }
    PSMTLLibrary32FInfo *info = [[PSMTLLibrary32FInfo alloc] init];
    info->_device = device;
    info->_nearestMetallibData = patchedData;
    objc_setAssociatedObject(library, &kPSMTLLibrary32FInfoKey, info, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void ps_mtl_attach_function_32f_info(id fn, id library, NSString *name, id constantValues) {
    if (fn == nil) {
        return;
    }
    ps_swizzle_mtl_function_class(object_getClass(fn));
    if (library == nil || name == nil) {
        return;
    }
    PSMTLLibrary32FInfo *libInfo = objc_getAssociatedObject(library, &kPSMTLLibrary32FInfoKey);
    if (libInfo == nil) {
        return;
    }
    PSMTLFunction32FInfo *info = [[PSMTLFunction32FInfo alloc] init];
    info->_libInfo = libInfo;
    info->_name = [name copy];
    info->_constantValuesCopy = ps_mtl_copy_if_supported(constantValues);
    objc_setAssociatedObject(fn, &kPSMTLFunction32FInfoKey, info, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void ps_mtl_attach_pipeline_32f_info(id pipeline,
                                            id device,
                                            BOOL isRender,
                                            PSMTLFunction32FInfo *computeFnInfo,
                                            PSMTLFunction32FInfo *vertexFnInfo,
                                            PSMTLFunction32FInfo *fragmentFnInfo,
                                            id descriptor,
                                            BOOL hasOptions,
                                            NSUInteger options) {
    PSMTLPipeline32FInfo *info = [[PSMTLPipeline32FInfo alloc] init];
    info->_device = device;
    info->_isRender = isRender;
    info->_computeFnInfo = computeFnInfo;
    info->_vertexFnInfo = vertexFnInfo;
    info->_fragmentFnInfo = fragmentFnInfo;
    info->_descriptorCopy = ps_mtl_copy_if_supported(descriptor);
    info->_hasOptions = hasOptions;
    info->_options = options;
    objc_setAssociatedObject(pipeline, &kPSMTLPipeline32FInfoKey, info, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void ps_mtl_attach_compute_pipeline_32f_info(id pipeline, id device, id function, id descriptor, BOOL hasOptions, NSUInteger options) {
    if (pipeline == nil || device == nil) {
        return;
    }
    id effectiveFn = function;
    if (effectiveFn == nil && descriptor != nil && [descriptor respondsToSelector:sel_registerName("computeFunction")]) {
        effectiveFn = ((id (*)(id, SEL))objc_msgSend)(descriptor, sel_registerName("computeFunction"));
    }
    PSMTLFunction32FInfo *fnInfo = (effectiveFn != nil) ? objc_getAssociatedObject(effectiveFn, &kPSMTLFunction32FInfoKey) : nil;
    if (fnInfo != nil) {
        ps_mtl_attach_pipeline_32f_info(pipeline, device, NO, fnInfo, nil, nil, descriptor, hasOptions, options);
    }
}

static void ps_mtl_attach_render_pipeline_32f_info(id pipeline, id device, id descriptor, BOOL hasOptions, NSUInteger options) {
    if (pipeline == nil || device == nil || descriptor == nil) {
        return;
    }
    id vFn = [descriptor respondsToSelector:sel_registerName("vertexFunction")]
        ? ((id (*)(id, SEL))objc_msgSend)(descriptor, sel_registerName("vertexFunction"))
        : nil;
    id fFn = [descriptor respondsToSelector:sel_registerName("fragmentFunction")]
        ? ((id (*)(id, SEL))objc_msgSend)(descriptor, sel_registerName("fragmentFunction"))
        : nil;
    PSMTLFunction32FInfo *vInfo = (vFn != nil) ? objc_getAssociatedObject(vFn, &kPSMTLFunction32FInfoKey) : nil;
    PSMTLFunction32FInfo *fInfo = (fFn != nil) ? objc_getAssociatedObject(fFn, &kPSMTLFunction32FInfoKey) : nil;
    if (vInfo != nil || fInfo != nil) {
        ps_mtl_attach_pipeline_32f_info(pipeline, device, YES, nil, vInfo, fInfo, descriptor, hasOptions, options);
    }
}

static NSError *pt_mtl_make_compat13_unsupported_error(NSString *domain, NSInteger code, NSString *feature) {
    return [NSError errorWithDomain:domain
                                code:code
                            userInfo:@{
                                NSLocalizedDescriptionKey : [NSString stringWithFormat:@"%@ is unsupported on this device", feature]
                            }];
}

static inline uint64_t ps_mtl_stage_slot_key(PSMTLEncoderStage stage, NSUInteger index) {
    return (((uint64_t)stage & 0xFULL) << 32) | ((uint64_t)index & 0xFFFFFFFFULL);
}

static PSMTLEncoderBindingState *ps_mtl_encoder_state(id encoder, BOOL createIfMissing) {
    if (encoder == nil) {
        return nil;
    }
    PSMTLEncoderBindingState *state = objc_getAssociatedObject(encoder, &kPSMTLEncoderStateKey);
    if (state == nil && createIfMissing) {
        state = [[PSMTLEncoderBindingState alloc] init];
        objc_setAssociatedObject(encoder, &kPSMTLEncoderStateKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return state;
}

static void ps_mtl_encoder_apply_pipeline(id encoder, PSMTLEncoderStage stage, id pipelineToBind) {
    if (encoder == nil || pipelineToBind == nil) {
        return;
    }
    BOOL isComp = (stage == PSMTLEncoderStageCompute);
    pt_mtl_slot_t slot = isComp ? PT_MTL_SLOT_CENC_SET_PIPE : PT_MTL_SLOT_RENC_SET_PIPE;
    SEL sel = isComp ? sel_registerName("setComputePipelineState:") : sel_registerName("setRenderPipelineState:");
    PS_MTL_CALL_ORIG_VOID_CACHED(slot, encoder, void (*)(id, SEL, id), sel, pipelineToBind);
}

static void ps_mtl_encoder_apply_sampler(id encoder,
                                         PSMTLEncoderStage stage,
                                         NSUInteger index,
                                         PSMTLSamplerBindEntry *entry,
                                         id samplerToBind) {
    if (encoder == nil || entry == nil || stage > PSMTLEncoderStageVertex) {
        return;
    }
    static const struct {
        pt_mtl_slot_t plainSlot;
        pt_mtl_slot_t lodSlot;
        const char *plainSel;
        const char *lodSel;
    } kStageSampMap[3] = {
        { PT_MTL_SLOT_CENC_SET_SAMP, PT_MTL_SLOT_CENC_SET_SAMP_LOD,
          "setSamplerState:atIndex:", "setSamplerState:lodMinClamp:lodMaxClamp:atIndex:" },
        { PT_MTL_SLOT_RENC_SET_FSAMP, PT_MTL_SLOT_RENC_SET_FSAMP_LOD,
          "setFragmentSamplerState:atIndex:", "setFragmentSamplerState:lodMinClamp:lodMaxClamp:atIndex:" },
        { PT_MTL_SLOT_RENC_SET_VSAMP, PT_MTL_SLOT_RENC_SET_VSAMP_LOD,
          "setVertexSamplerState:atIndex:", "setVertexSamplerState:lodMinClamp:lodMaxClamp:atIndex:" },
    };
    const typeof(kStageSampMap[0]) *cfg = &kStageSampMap[(NSUInteger)stage];
    if (entry->_hasLod) {
        PS_MTL_CALL_ORIG_VOID_CACHED(cfg->lodSlot, encoder, void (*)(id, SEL, id, float, float, NSUInteger),
                                     sel_registerName(cfg->lodSel), samplerToBind, entry->_lodMin, entry->_lodMax, index);
    } else {
        PS_MTL_CALL_ORIG_VOID_CACHED(cfg->plainSlot, encoder, void (*)(id, SEL, id, NSUInteger),
                                     sel_registerName(cfg->plainSel), samplerToBind, index);
    }
}

static void ps_mtl_encoder_apply_buffer(id encoder,
                                        PSMTLEncoderStage stage,
                                        NSUInteger index,
                                        PSMTLBufferBindEntry *entry,
                                        id bufferToBind) {
    if (encoder == nil || entry == nil || stage > PSMTLEncoderStageVertex) {
        return;
    }
    static const struct {
        pt_mtl_slot_t slot;
        const char *selName;
    } kStageBufMap[3] = {
        { PT_MTL_SLOT_CENC_SET_BUF, "setBuffer:offset:atIndex:" },
        { PT_MTL_SLOT_RENC_SET_FBUF, "setFragmentBuffer:offset:atIndex:" },
        { PT_MTL_SLOT_RENC_SET_VBUF, "setVertexBuffer:offset:atIndex:" },
    };
    const typeof(kStageBufMap[0]) *cfg = &kStageBufMap[(NSUInteger)stage];
    PS_MTL_CALL_ORIG_VOID_CACHED(cfg->slot, encoder, void (*)(id, SEL, id, NSUInteger, NSUInteger),
                                 sel_registerName(cfg->selName), bufferToBind, entry->_offset, index);
}

static id ps_mtl_arg_buffer_sync_from_orig(id origBuffer, PSMTLArgBuffer32FInfo *binfo, int depth);

static inline BOOL ps_mtl_stage_has_any_32f(PSMTLEncoderBindingState *state, NSUInteger stageIdx) {
    if (state == nil || stageIdx >= 3U) {
        return NO;
    }
    return (state->_tex32FColorCount[stageIdx] > 0U || state->_tex32FDepthCount[stageIdx] > 0U);
}

static inline BOOL ps_mtl_stage_sampler_needs_fallback(PSMTLEncoderBindingState *state,
                                                       NSUInteger stageIdx,
                                                       NSUInteger sampIdx,
                                                       BOOL sampIsCmp) {
    if (state == nil || stageIdx >= 3U) {
        return NO;
    }
    BOOL hasColor = (state->_tex32FColorCount[stageIdx] > 0U);
    BOOL hasDepth = (state->_tex32FDepthCount[stageIdx] > 0U);
    if (!hasColor && !hasDepth) {
        return NO;
    }
    uint64_t c0 = state->_tex32FColorMask[stageIdx][0];
    uint64_t d0 = state->_tex32FDepthMask[stageIdx][0];
    uint32_t colorLoPop = (uint32_t)__builtin_popcountll(c0 & 0xFFFFULL);
    uint32_t depthLoPop = (uint32_t)__builtin_popcountll(d0 & 0xFFFFULL);
    BOOL hasColorHi = (state->_tex32FColorCount[stageIdx] > colorLoPop);
    BOOL hasDepthHi = (state->_tex32FDepthCount[stageIdx] > depthLoPop);
    uint16_t colorLo = (uint16_t)(c0 & 0xFFFFULL);
    uint16_t depthLo = (uint16_t)(d0 & 0xFFFFULL);
    uint16_t bound = state->_samplerBoundMask[stageIdx];
    BOOL oneToOne = !hasColorHi && !hasDepthHi && (((colorLo | depthLo) & bound) == (colorLo | depthLo));
    if (sampIdx >= PS_MTL_INLINE_SAMP_SLOTS) {
        if (oneToOne) {
            return NO;
        }
        return hasColor || (hasDepth && !sampIsCmp);
    }
    if (oneToOne) {
        uint16_t bit = (uint16_t)(1U << sampIdx);
        return ((colorLo & bit) != 0U) || (((depthLo & bit) != 0U) && !sampIsCmp);
    }
    return hasColor || (hasDepth && !sampIsCmp);
}

static inline uint16_t ps_mtl_stage_downgrade_mask(PSMTLEncoderBindingState *state, NSUInteger stageIdx) {
    if (state == nil || stageIdx >= 3U) {
        return 0U;
    }
    uint16_t smask = state->_samplerMask[stageIdx];
    uint16_t out = 0U;
    while (smask != 0U) {
        unsigned bitIdx = (unsigned)__builtin_ctz((unsigned)smask);
        smask &= (uint16_t)(smask - 1U);
        BOOL isCmp = ((state->_samplerCmpMask[stageIdx] & (uint16_t)(1U << bitIdx)) != 0U);
        if (ps_mtl_stage_sampler_needs_fallback(state, stageIdx, bitIdx, isCmp)) {
            out |= (uint16_t)(1U << bitIdx);
        }
    }
    return out;
}

static inline BOOL ps_mtl_pipeline_needs_32f(PSMTLEncoderBindingState *state, PSMTLEncoderStage stage) {
    if (state == nil) {
        return NO;
    }
    if (stage == PSMTLEncoderStageCompute) {
        return ps_mtl_stage_has_any_32f(state, (NSUInteger)PSMTLEncoderStageCompute);
    }
    return ps_mtl_stage_has_any_32f(state, (NSUInteger)PSMTLEncoderStageFragment) ||
           ps_mtl_stage_has_any_32f(state, (NSUInteger)PSMTLEncoderStageVertex);
}

static void ps_mtl_encoder_sync_and_apply_buffer(id encoder,
                                                 PSMTLEncoderStage stage,
                                                 NSUInteger idx,
                                                 PSMTLBufferBindEntry *entry,
                                                 BOOL has32F) {
    PSMTLArgBuffer32FInfo *binfo = objc_getAssociatedObject(entry->_buffer, &kPSMTLArgBuffer32FInfoKey);
    BOOL useNearest = (binfo != nil) && (has32F || binfo->_contains32FTexture);
    id target = useNearest
        ? (ps_mtl_arg_buffer_sync_from_orig(entry->_buffer, binfo, 0) ?: entry->_buffer)
        : entry->_buffer;
    ps_mtl_encoder_apply_buffer(encoder, stage, idx, entry, target);
}

__attribute__((noinline))
static void ps_mtl_encoder_collect_and_apply_32f_switch(id encoder,
                                                        PSMTLEncoderBindingState *state,
                                                        PSMTLEncoderStage stage,
                                                        BOOL stageHas32F,
                                                        BOOL pipeHas32F,
                                                        BOOL updateSamplers,
                                                        BOOL updateBuffers,
                                                        BOOL updatePipeline) {
    PSMTLSamplerBindEntry *sampEntries[PS_MTL_INLINE_SAMP_SLOTS];
    id sampTargets[PS_MTL_INLINE_SAMP_SLOTS];
    NSUInteger sampIndices[PS_MTL_INLINE_SAMP_SLOTS];
    NSUInteger inlineSampCount = 0U;
    NSMutableArray *overflowSampUpdates = nil;

    PSMTLBufferBindEntry *bufEntries[PS_MTL_INLINE_BUF_SLOTS];
    NSUInteger bufIndices[PS_MTL_INLINE_BUF_SLOTS];
    NSUInteger inlineBufCount = 0U;
    NSMutableArray *overflowBufUpdates = nil;

    NSUInteger stageIdx = (stage <= PSMTLEncoderStageVertex) ? (NSUInteger)stage : 0U;
    id currentPipeline = updatePipeline ? state->_currentPipeline : nil;
    if (updateSamplers) {
        uint16_t smask = state->_samplerMask[stageIdx];
        while (smask != 0U) {
            unsigned bitIdx = (unsigned)__builtin_ctz((unsigned)smask);
            smask &= (uint16_t)(smask - 1U);
            PSMTLSamplerBindEntry *entry = state->_samplers[stageIdx][bitIdx];
            if (entry != nil) {
                BOOL isCmp = ((state->_samplerCmpMask[stageIdx] & (uint16_t)(1U << bitIdx)) != 0U) || entry->_isCompare;
                BOOL useFallback = ps_mtl_stage_sampler_needs_fallback(state, stageIdx, bitIdx, isCmp);
                id fallback = objc_getAssociatedObject(entry->_sampler, &kPSMTLSamplerNearestFallbackKey);
                id target = useFallback ? (fallback ?: entry->_sampler) : entry->_sampler;
                if (target != nil) {
                    sampEntries[inlineSampCount] = entry;
                    sampTargets[inlineSampCount] = target;
                    sampIndices[inlineSampCount] = (NSUInteger)bitIdx;
                    inlineSampCount++;
                }
            }
        }
        if (state->_samplersOverflow != nil && state->_samplersOverflow.count > 0) {
            overflowSampUpdates = [NSMutableArray arrayWithCapacity:state->_samplersOverflow.count * 3];
            [state->_samplersOverflow enumerateKeysAndObjectsUsingBlock:^(NSNumber *key, PSMTLSamplerBindEntry *entry, BOOL *stop) {
                (void)stop;
                uint64_t kv = key.unsignedLongLongValue;
                PSMTLEncoderStage s = (PSMTLEncoderStage)((kv >> 32) & 0xFULL);
                if (s != stage) {
                    return;
                }
                NSUInteger idx = (NSUInteger)(kv & 0xFFFFFFFFULL);
                BOOL useFallback = ps_mtl_stage_sampler_needs_fallback(state, stageIdx, idx, entry->_isCompare);
                id fallback = objc_getAssociatedObject(entry->_sampler, &kPSMTLSamplerNearestFallbackKey);
                id target = useFallback ? (fallback ?: entry->_sampler) : entry->_sampler;
                if (target != nil) {
                    [overflowSampUpdates addObject:key];
                    [overflowSampUpdates addObject:entry];
                    [overflowSampUpdates addObject:target];
                }
            }];
        }
    }
    if (updateBuffers) {
        uint32_t bmask = state->_bufferMask[stageIdx];
        while (bmask != 0U) {
            unsigned bitIdx = (unsigned)__builtin_ctz(bmask);
            bmask &= (bmask - 1U);
            PSMTLBufferBindEntry *entry = state->_buffers[stageIdx][bitIdx];
            if (entry != nil && entry->_buffer != nil) {
                bufEntries[inlineBufCount] = entry;
                bufIndices[inlineBufCount] = (NSUInteger)bitIdx;
                inlineBufCount++;
            }
        }
        if (state->_buffersOverflow != nil && state->_buffersOverflow.count > 0) {
            overflowBufUpdates = [NSMutableArray arrayWithCapacity:state->_buffersOverflow.count * 2];
            [state->_buffersOverflow enumerateKeysAndObjectsUsingBlock:^(NSNumber *key, PSMTLBufferBindEntry *entry, BOOL *stop) {
                (void)stop;
                uint64_t kv = key.unsignedLongLongValue;
                PSMTLEncoderStage s = (PSMTLEncoderStage)((kv >> 32) & 0xFULL);
                if (s != stage || entry->_buffer == nil) {
                    return;
                }
                [overflowBufUpdates addObject:key];
                [overflowBufUpdates addObject:entry];
            }];
        }
    }
    os_unfair_lock_unlock(&state->_lock);

    for (NSUInteger i = 0; i < inlineSampCount; i++) {
        ps_mtl_encoder_apply_sampler(encoder, stage, sampIndices[i], sampEntries[i], sampTargets[i]);
    }
    for (NSUInteger i = 0; i + 2 < overflowSampUpdates.count; i += 3) {
        uint64_t k = ((NSNumber *)overflowSampUpdates[i]).unsignedLongLongValue;
        NSUInteger idx = (NSUInteger)(k & 0xFFFFFFFFULL);
        ps_mtl_encoder_apply_sampler(encoder, stage, idx, overflowSampUpdates[i + 1], overflowSampUpdates[i + 2]);
    }
    for (NSUInteger i = 0; i < inlineBufCount; i++) {
        ps_mtl_encoder_sync_and_apply_buffer(encoder, stage, bufIndices[i], bufEntries[i], stageHas32F);
    }
    for (NSUInteger i = 0; i + 1 < overflowBufUpdates.count; i += 2) {
        uint64_t k = ((NSNumber *)overflowBufUpdates[i]).unsignedLongLongValue;
        NSUInteger idx = (NSUInteger)(k & 0xFFFFFFFFULL);
        ps_mtl_encoder_sync_and_apply_buffer(encoder, stage, idx, overflowBufUpdates[i + 1], stageHas32F);
    }
    if (updatePipeline && currentPipeline != nil) {
        PSMTLPipeline32FInfo *pinfo = objc_getAssociatedObject(currentPipeline, &kPSMTLPipeline32FInfoKey);
        if (pinfo != nil) {
            id targetPipeline = pipeHas32F ? ([pinfo nearestPipeline] ?: currentPipeline) : currentPipeline;
            ps_mtl_encoder_apply_pipeline(encoder, stage, targetPipeline);
        }
    }
}

static inline void ps_mtl_update_stage_tex_kind_slot(uint64_t mask[2],
                                                     NSMutableSet<NSNumber *> * __strong *overflowPtr,
                                                     uint32_t *countPtr,
                                                     PSMTLEncoderStage stage,
                                                     NSUInteger idx,
                                                     BOOL set) {
    if (idx < PS_MTL_INLINE_TEX_SLOTS) {
        uint64_t bit = (1ULL << (idx & 63U));
        uint64_t *word = &mask[idx >> 6U];
        BOOL wasSet = ((*word & bit) != 0ULL);
        if (set && !wasSet) {
            *word |= bit;
            (*countPtr)++;
        } else if (!set && wasSet) {
            *word &= ~bit;
            (*countPtr)--;
        }
    } else {
        NSNumber *slotKey = @(ps_mtl_stage_slot_key(stage, idx));
        if (set) {
            if (*overflowPtr == nil) {
                *overflowPtr = [[NSMutableSet alloc] init];
            }
            if (![*overflowPtr containsObject:slotKey]) {
                [*overflowPtr addObject:slotKey];
                (*countPtr)++;
            }
        } else if (*overflowPtr != nil && [*overflowPtr containsObject:slotKey]) {
            [*overflowPtr removeObject:slotKey];
            (*countPtr)--;
        }
    }
}

static void ps_mtl_encoder_record_textures(id encoder,
                                           PSMTLEncoderStage stage,
                                           const id __unsafe_unretained *textures,
                                           NSRange range) {
    if (encoder == nil || !ps_mtl_needs_32f_emulation()) {
        return;
    }
    PSMTLEncoderBindingState *state = ps_mtl_encoder_state(encoder, YES);
    NSUInteger stageIdx = (stage <= PSMTLEncoderStageVertex) ? (NSUInteger)stage : 0U;

    os_unfair_lock_lock(&state->_lock);
    BOOL hadStage32F = ps_mtl_stage_has_any_32f(state, stageIdx);
    BOOL hadPipe32F = ps_mtl_pipeline_needs_32f(state, stage);
    uint16_t oldDowngradeMask = ps_mtl_stage_downgrade_mask(state, stageIdx);
    for (NSUInteger i = 0; i < range.length; i++) {
        id tex = (textures != NULL) ? textures[i] : nil;
        uint8_t kind = ps_mtl_texture_32f_kind(tex);
        NSUInteger idx = range.location + i;
        ps_mtl_update_stage_tex_kind_slot(state->_tex32FColorMask[stageIdx], &state->_tex32FColorOverflow,
                                          &state->_tex32FColorCount[stageIdx], stage, idx, (kind == 1U));
        ps_mtl_update_stage_tex_kind_slot(state->_tex32FDepthMask[stageIdx], &state->_tex32FDepthOverflow,
                                          &state->_tex32FDepthCount[stageIdx], stage, idx, (kind == 2U));
    }
    BOOL hasStage32F = ps_mtl_stage_has_any_32f(state, stageIdx);
    BOOL hasPipe32F = ps_mtl_pipeline_needs_32f(state, stage);
    uint16_t newDowngradeMask = ps_mtl_stage_downgrade_mask(state, stageIdx);
    BOOL updateSamplers = (oldDowngradeMask != newDowngradeMask) ||
                          (state->_samplersOverflow != nil && state->_samplersOverflow.count > 0 && hadStage32F != hasStage32F);
    BOOL updateBuffers = (hadStage32F != hasStage32F) &&
                         (state->_bufferMask[stageIdx] != 0U || (state->_buffersOverflow != nil && state->_buffersOverflow.count > 0));
    BOOL updatePipeline = (hadPipe32F != hasPipe32F) && (state->_currentPipeline != nil);
    if (updateSamplers || updateBuffers || updatePipeline) {
        ps_mtl_encoder_collect_and_apply_32f_switch(
            encoder, state, stage, hasStage32F, hasPipe32F, updateSamplers, updateBuffers, updatePipeline);
        return;
    }
    os_unfair_lock_unlock(&state->_lock);
}

static id ps_mtl_encoder_record_buffer(id encoder,
                                       PSMTLEncoderStage stage,
                                       id buffer,
                                       NSUInteger offset,
                                       NSUInteger index) {
    if (encoder == nil || !ps_mtl_needs_32f_emulation()) {
        return buffer;
    }
    PSMTLArgBuffer32FInfo *binfo =
        (buffer != nil && atomic_load_explicit(&s_mtl_has_32f_arg_buffers, memory_order_acquire) != 0U)
            ? objc_getAssociatedObject(buffer, &kPSMTLArgBuffer32FInfoKey)
            : nil;
    PSMTLEncoderBindingState *state = ps_mtl_encoder_state(encoder, (binfo != nil));
    if (state == nil) {
        return buffer;
    }
    NSUInteger stageIdx = (stage <= PSMTLEncoderStageVertex) ? (NSUInteger)stage : 0U;
    BOOL encHas32F = NO;
    os_unfair_lock_lock(&state->_lock);
    if (binfo != nil) {
        PSMTLBufferBindEntry *entry = [[PSMTLBufferBindEntry alloc] init];
        entry->_buffer = buffer;
        entry->_offset = offset;
        if (index < PS_MTL_INLINE_BUF_SLOTS) {
            state->_buffers[stageIdx][index] = entry;
            state->_bufferMask[stageIdx] |= (1U << index);
        } else {
            if (state->_buffersOverflow == nil) {
                state->_buffersOverflow = [[NSMutableDictionary alloc] init];
            }
            state->_buffersOverflow[@(ps_mtl_stage_slot_key(stage, index))] = entry;
        }
        encHas32F = ps_mtl_stage_has_any_32f(state, stageIdx);
    } else {
        if (index < PS_MTL_INLINE_BUF_SLOTS) {
            state->_buffers[stageIdx][index] = nil;
            state->_bufferMask[stageIdx] &= ~(1U << index);
        } else if (state->_buffersOverflow != nil) {
            [state->_buffersOverflow removeObjectForKey:@(ps_mtl_stage_slot_key(stage, index))];
        }
    }
    os_unfair_lock_unlock(&state->_lock);
    if (binfo != nil) {
        BOOL bufHas32F = NO;
        @synchronized (buffer) {
            bufHas32F = binfo->_contains32FTexture;
        }
        if (encHas32F || bufHas32F) {
            id synced = ps_mtl_arg_buffer_sync_from_orig(buffer, binfo, 0);
            if (synced != nil) {
                return synced;
            }
        }
    }
    return buffer;
}

static void ps_mtl_encoder_record_buffer_offset(id encoder,
                                                PSMTLEncoderStage stage,
                                                NSUInteger offset,
                                                NSUInteger index) {
    if (encoder == nil || !ps_mtl_needs_32f_emulation()) {
        return;
    }
    PSMTLEncoderBindingState *state = ps_mtl_encoder_state(encoder, NO);
    if (state == nil) {
        return;
    }
    NSUInteger stageIdx = (stage <= PSMTLEncoderStageVertex) ? (NSUInteger)stage : 0U;
    os_unfair_lock_lock(&state->_lock);
    PSMTLBufferBindEntry *entry = nil;
    if (index < PS_MTL_INLINE_BUF_SLOTS) {
        entry = state->_buffers[stageIdx][index];
    } else if (state->_buffersOverflow != nil) {
        entry = state->_buffersOverflow[@(ps_mtl_stage_slot_key(stage, index))];
    }
    if (entry != nil) {
        entry->_offset = offset;
    }
    os_unfair_lock_unlock(&state->_lock);
}

static PSMTLArgEncoderState *ps_mtl_arg_encoder_state(id argEncoder, BOOL createIfMissing) {
    if (argEncoder == nil) {
        return nil;
    }
    PSMTLArgEncoderState *state = objc_getAssociatedObject(argEncoder, &kPSMTLArgEncoderStateKey);
    if (state == nil && createIfMissing) {
        state = [[PSMTLArgEncoderState alloc] init];
        objc_setAssociatedObject(argEncoder, &kPSMTLArgEncoderStateKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return state;
}

static id ps_mtl_arg_buffer_ensure_nearest_locked(id origBuffer, PSMTLArgBuffer32FInfo *info) {
    if (origBuffer == nil || info == nil) {
        return nil;
    }
    if (info->_nearestBuffer != nil) {
        return info->_nearestBuffer;
    }
    SEL devSel = sel_registerName("device");
    SEL lenSel = sel_registerName("length");
    SEL optsSel = sel_registerName("resourceOptions");
    if (![origBuffer respondsToSelector:devSel] || ![origBuffer respondsToSelector:lenSel]) {
        return nil;
    }
    id dev = ((id (*)(id, SEL))objc_msgSend)(origBuffer, devSel);
    NSUInteger len = ((NSUInteger (*)(id, SEL))objc_msgSend)(origBuffer, lenSel);
    if (dev == nil || len == 0U) {
        return nil;
    }
    NSUInteger opts = [origBuffer respondsToSelector:optsSel]
        ? ((NSUInteger (*)(id, SEL))objc_msgSend)(origBuffer, optsSel)
        : 0U;
    SEL newBufSel = sel_registerName("newBufferWithLength:options:");
    if (![dev respondsToSelector:newBufSel]) {
        return nil;
    }
    typedef id (*PTMTLNewBufFn)(id, SEL, NSUInteger, NSUInteger) NS_RETURNS_RETAINED;
    id nearest = ((PTMTLNewBufFn)objc_msgSend)(dev, newBufSel, len, opts);
    if (nearest == nil) {
        return nil;
    }
    info->_device = dev;
    info->_nearestBuffer = nearest;
    info->_length = len;
    info->_resourceOptions = opts;
    return nearest;
}

static PSMTLArgBuffer32FInfo *ps_mtl_arg_buffer_info(id origBuffer, BOOL createIfMissing) {
    if (origBuffer == nil) {
        return nil;
    }
    @synchronized (origBuffer) {
        PSMTLArgBuffer32FInfo *info = objc_getAssociatedObject(origBuffer, &kPSMTLArgBuffer32FInfoKey);
        if (info == nil && createIfMissing) {
            info = [[PSMTLArgBuffer32FInfo alloc] init];
            objc_setAssociatedObject(origBuffer, &kPSMTLArgBuffer32FInfoKey, info, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            atomic_store_explicit(&s_mtl_has_32f_arg_buffers, 1U, memory_order_release);
        }
        return info;
    }
}

static void ps_mtl_arg_encoder_bind_orig_imp(id argEncoder,
                                             id targetBuffer,
                                             NSUInteger startOffset,
                                             NSUInteger arrayElement,
                                             BOOL hasArrayElement) {
    if (argEncoder == nil) {
        return;
    }
    if (hasArrayElement) {
        PS_MTL_CALL_ORIG_VOID_CACHED(PT_MTL_SLOT_ARGENC_SET_BUF_ARR, argEncoder,
                                     void (*)(id, SEL, id, NSUInteger, NSUInteger),
                                     sel_registerName("setArgumentBuffer:startOffset:arrayElement:"),
                                     targetBuffer, startOffset, arrayElement);
    } else {
        PS_MTL_CALL_ORIG_VOID_CACHED(PT_MTL_SLOT_ARGENC_SET_BUF, argEncoder,
                                     void (*)(id, SEL, id, NSUInteger),
                                     sel_registerName("setArgumentBuffer:offset:"),
                                     targetBuffer, startOffset);
    }
}

static void ps_mtl_arg_encoder_replay_pipelines(id argEncoder,
                                                NSDictionary<NSNumber *, id> *pipes,
                                                pt_mtl_slot_t slot,
                                                const char *selName) {
    if (pipes.count == 0 || s_mtl_slots[slot].dict == NULL) {
        return;
    }
    SEL sel = sel_registerName(selName);
    BOOL pushed = NO;
    IMP origIMP = PS_MTL_LOOKUP_IMP_CACHED(slot, argEncoder, pushed);
    if (origIMP == NULL) {
        return;
    }
    @try {
        [pipes enumerateKeysAndObjectsUsingBlock:^(NSNumber *idxNum, id origPipe, BOOL *stop) {
            (void)stop;
            PSMTLPipeline32FInfo *pinfo = objc_getAssociatedObject(origPipe, &kPSMTLPipeline32FInfoKey);
            id targetPipe = (pinfo != nil) ? ([pinfo nearestPipeline] ?: origPipe) : origPipe;
            ((void (*)(id, SEL, id, NSUInteger))origIMP)(argEncoder, sel, targetPipe, idxNum.unsignedIntegerValue);
        }];
    } @finally {
        ps_pop_orig_imp_frame(pushed);
    }
}

static id ps_mtl_arg_buffer_sync_from_orig(id origBuffer, PSMTLArgBuffer32FInfo *binfo, int depth) {
    if (origBuffer == nil || binfo == nil || depth > 8) {
        return nil;
    }
    id nearest = nil;
    NSMutableArray<NSDictionary *> *bucketSnaps = [NSMutableArray array];

    @synchronized (origBuffer) {
        nearest = ps_mtl_arg_buffer_ensure_nearest_locked(origBuffer, binfo);
        if (nearest == nil) {
            return nil;
        }
        SEL contentsSel = sel_registerName("contents");
        SEL lenSel = sel_registerName("length");
        if ([origBuffer respondsToSelector:contentsSel] && [nearest respondsToSelector:contentsSel]) {
            const void *srcPtr = ((const void *(*)(id, SEL))objc_msgSend)(origBuffer, contentsSel);
            void *dstPtr = ((void *(*)(id, SEL))objc_msgSend)(nearest, contentsSel);
            NSUInteger srcLen = [origBuffer respondsToSelector:lenSel]
                ? ((NSUInteger (*)(id, SEL))objc_msgSend)(origBuffer, lenSel)
                : binfo->_length;
            NSUInteger dstLen = [nearest respondsToSelector:lenSel]
                ? ((NSUInteger (*)(id, SEL))objc_msgSend)(nearest, lenSel)
                : binfo->_length;
            NSUInteger copyLen = (srcLen < dstLen) ? srcLen : dstLen;
            if (srcPtr != NULL && dstPtr != NULL && copyLen > 0U) {
                memcpy(dstPtr, srcPtr, copyLen);
            }
        }
        for (NSString *bKey in binfo->_bucketOrder) {
            PSMTLArgBufferBucket *bucket = binfo->_bucketsByKey[bKey];
            id argEncoder = (bucket != nil) ? bucket->_argEncoder : nil;
            if (argEncoder == nil) {
                continue;
            }
            BOOL hasData = (bucket->_encodedSamplersByIndex.count > 0 ||
                            bucket->_encodedBuffersByIndex.count > 0 ||
                            bucket->_encodedRenderPipelinesByIndex.count > 0 ||
                            bucket->_encodedComputePipelinesByIndex.count > 0);
            if (!hasData) {
                continue;
            }
            [bucketSnaps addObject:@{
                @"enc": argEncoder,
                @"off": @(bucket->_startOffset),
                @"elem": @(bucket->_arrayElement),
                @"hasElem": @(bucket->_hasArrayElement),
                @"samplers": [bucket->_encodedSamplersByIndex copy] ?: @{},
                @"buffers": [bucket->_encodedBuffersByIndex copy] ?: @{},
                @"rpipes": [bucket->_encodedRenderPipelinesByIndex copy] ?: @{},
                @"cpipes": [bucket->_encodedComputePipelinesByIndex copy] ?: @{},
            }];
        }
    }

    // Collect and sync all nested argument buffers BEFORE acquiring @synchronized(argEncoder).
    NSMutableDictionary<NSValue *, id> *syncedNestedBuffers = [NSMutableDictionary dictionary];
    for (NSDictionary *snap in bucketSnaps) {
        NSDictionary<NSNumber *, NSArray *> *buffers = snap[@"buffers"];
        for (NSArray *pair in [buffers allValues]) {
            if (pair.count < 2) {
                continue;
            }
            id nestedBuf = pair[0];
            if (nestedBuf == nil || nestedBuf == origBuffer) {
                continue;
            }
            NSValue *ptrKey = [NSValue valueWithPointer:(__bridge const void *)nestedBuf];
            if (syncedNestedBuffers[ptrKey] != nil) {
                continue;
            }
            PSMTLArgBuffer32FInfo *nestedInfo = objc_getAssociatedObject(nestedBuf, &kPSMTLArgBuffer32FInfoKey);
            if (nestedInfo != nil) {
                id targetNested = ps_mtl_arg_buffer_sync_from_orig(nestedBuf, nestedInfo, depth + 1);
                if (targetNested != nil) {
                    syncedNestedBuffers[ptrKey] = targetNested;
                }
            }
        }
    }

    for (NSDictionary *snap in bucketSnaps) {
        id argEncoder = snap[@"enc"];
        NSUInteger startOffset = [snap[@"off"] unsignedIntegerValue];
        NSUInteger arrayElement = [snap[@"elem"] unsignedIntegerValue];
        BOOL hasArrayElement = [snap[@"hasElem"] boolValue];
        NSDictionary<NSNumber *, id> *samplers = snap[@"samplers"];
        NSDictionary<NSNumber *, NSArray *> *buffers = snap[@"buffers"];
        NSDictionary<NSNumber *, id> *renderPipes = snap[@"rpipes"];
        NSDictionary<NSNumber *, id> *computePipes = snap[@"cpipes"];

        @synchronized (argEncoder) {
            PSMTLArgEncoderState *savedState = objc_getAssociatedObject(argEncoder, &kPSMTLArgEncoderStateKey);
            id savedOrigBuf = (savedState != nil) ? savedState->_origBuffer : nil;
            NSUInteger savedOff = (savedState != nil) ? savedState->_startOffset : 0U;
            NSUInteger savedElem = (savedState != nil) ? savedState->_arrayElement : 0U;
            BOOL savedHasElem = (savedState != nil) ? savedState->_hasArrayElement : NO;

            ps_mtl_arg_encoder_bind_orig_imp(argEncoder, nearest, startOffset, arrayElement, hasArrayElement);

            if (samplers.count > 0 && s_mtl_slots[PT_MTL_SLOT_ARGENC_SET_SAMP].dict != NULL) {
                SEL sel = sel_registerName("setSamplerState:atIndex:");
                BOOL pushed = NO;
                IMP origIMP = PS_MTL_LOOKUP_IMP_CACHED(PT_MTL_SLOT_ARGENC_SET_SAMP, argEncoder, pushed);
                if (origIMP != NULL) {
                    @try {
                        [samplers enumerateKeysAndObjectsUsingBlock:^(NSNumber *idxNum, id origSampler, BOOL *stop) {
                            (void)stop;
                            id fallback = objc_getAssociatedObject(origSampler, &kPSMTLSamplerNearestFallbackKey);
                            id targetSampler = fallback ?: origSampler;
                            ((void (*)(id, SEL, id, NSUInteger))origIMP)(argEncoder, sel, targetSampler, idxNum.unsignedIntegerValue);
                        }];
                    } @finally {
                        ps_pop_orig_imp_frame(pushed);
                    }
                }
            }

            if (buffers.count > 0 && s_mtl_slots[PT_MTL_SLOT_ARGENC_SET_DBUF].dict != NULL) {
                SEL sel = sel_registerName("setBuffer:offset:atIndex:");
                BOOL pushed = NO;
                IMP origIMP = PS_MTL_LOOKUP_IMP_CACHED(PT_MTL_SLOT_ARGENC_SET_DBUF, argEncoder, pushed);
                if (origIMP != NULL) {
                    @try {
                        [buffers enumerateKeysAndObjectsUsingBlock:^(NSNumber *idxNum, NSArray *pair, BOOL *stop) {
                            (void)stop;
                            if (pair.count < 2) {
                                return;
                            }
                            id nestedBuf = pair[0];
                            NSUInteger nestedOff = ((NSNumber *)pair[1]).unsignedIntegerValue;
                            NSValue *ptrKey = [NSValue valueWithPointer:(__bridge const void *)nestedBuf];
                            id targetNested = syncedNestedBuffers[ptrKey] ?: nestedBuf;
                            ((void (*)(id, SEL, id, NSUInteger, NSUInteger))origIMP)(
                                argEncoder, sel, targetNested, nestedOff, idxNum.unsignedIntegerValue);
                        }];
                    } @finally {
                        ps_pop_orig_imp_frame(pushed);
                    }
                }
            }

            ps_mtl_arg_encoder_replay_pipelines(argEncoder, renderPipes, PT_MTL_SLOT_ARGENC_SET_RPIPE, "setRenderPipelineState:atIndex:");
            ps_mtl_arg_encoder_replay_pipelines(argEncoder, computePipes, PT_MTL_SLOT_ARGENC_SET_CPIPE, "setComputePipelineState:atIndex:");

            if (savedOrigBuf != nil) {
                ps_mtl_arg_encoder_bind_orig_imp(argEncoder, savedOrigBuf, savedOff, savedElem, savedHasElem);
            }
        }
    }

    SEL storageSel = sel_registerName("storageMode");
    SEL didModifySel = sel_registerName("didModifyRange:");
    if ([nearest respondsToSelector:storageSel] && [nearest respondsToSelector:didModifySel]) {
        NSUInteger storageMode = ((NSUInteger (*)(id, SEL))objc_msgSend)(nearest, storageSel);
        if (storageMode == 1U) {
            SEL lenSel = sel_registerName("length");
            NSUInteger nearestLen = [nearest respondsToSelector:lenSel]
                ? ((NSUInteger (*)(id, SEL))objc_msgSend)(nearest, lenSel)
                : binfo->_length;
            if (nearestLen > 0U) {
                ((void (*)(id, SEL, NSRange))objc_msgSend)(nearest, didModifySel, NSMakeRange(0U, nearestLen));
            }
        }
    }
    return nearest;
}

static id ps_mtl_arg_buffer_ensure_nearest(id origBuffer) {
    if (origBuffer == nil) {
        return nil;
    }
    PSMTLArgBuffer32FInfo *info = ps_mtl_arg_buffer_info(origBuffer, YES);
    if (info == nil) {
        return nil;
    }
    return ps_mtl_arg_buffer_sync_from_orig(origBuffer, info, 0);
}

static id ps_mtl_encoder_record_sampler(id encoder,
                                        PSMTLEncoderStage stage,
                                        id sampler,
                                        BOOL hasLod,
                                        float lodMin,
                                        float lodMax,
                                        NSUInteger index) {
    if (encoder == nil || !ps_mtl_needs_32f_emulation()) {
        return sampler;
    }
    id fallback = (sampler != nil) ? objc_getAssociatedObject(sampler, &kPSMTLSamplerNearestFallbackKey) : nil;
    BOOL isCompare = (sampler != nil && objc_getAssociatedObject(sampler, &kPSMTLSamplerCompareKey) != nil);
    PSMTLEncoderBindingState *state = ps_mtl_encoder_state(encoder, (sampler != nil));
    if (state == nil) {
        return sampler;
    }
    NSUInteger stageIdx = (stage <= PSMTLEncoderStageVertex) ? (NSUInteger)stage : 0U;
    BOOL needsFallback = NO;
    PSMTLSamplerBindEntry *reapplyEntries[PS_MTL_INLINE_SAMP_SLOTS];
    id reapplyTargets[PS_MTL_INLINE_SAMP_SLOTS];
    NSUInteger reapplyIndices[PS_MTL_INLINE_SAMP_SLOTS];
    NSUInteger reapplyCount = 0U;
    os_unfair_lock_lock(&state->_lock);
    uint16_t oldDowngradeMask = ps_mtl_stage_downgrade_mask(state, stageIdx);
    if (index < PS_MTL_INLINE_SAMP_SLOTS) {
        uint16_t bit = (uint16_t)(1U << index);
        if (sampler != nil) {
            state->_samplerBoundMask[stageIdx] |= bit;
        } else {
            state->_samplerBoundMask[stageIdx] &= (uint16_t)~bit;
        }
        if (isCompare) {
            state->_samplerCmpMask[stageIdx] |= bit;
        } else {
            state->_samplerCmpMask[stageIdx] &= (uint16_t)~bit;
        }
    }
    if (fallback != nil) {
        PSMTLSamplerBindEntry *entry = [[PSMTLSamplerBindEntry alloc] init];
        entry->_sampler = sampler;
        entry->_hasLod = hasLod;
        entry->_isCompare = isCompare;
        entry->_lodMin = lodMin;
        entry->_lodMax = lodMax;
        if (index < PS_MTL_INLINE_SAMP_SLOTS) {
            state->_samplers[stageIdx][index] = entry;
            state->_samplerMask[stageIdx] |= (uint16_t)(1U << index);
        } else {
            if (state->_samplersOverflow == nil) {
                state->_samplersOverflow = [[NSMutableDictionary alloc] init];
            }
            state->_samplersOverflow[@(ps_mtl_stage_slot_key(stage, index))] = entry;
        }
    } else {
        if (index < PS_MTL_INLINE_SAMP_SLOTS) {
            state->_samplers[stageIdx][index] = nil;
            state->_samplerMask[stageIdx] &= (uint16_t)~(1U << index);
        } else if (state->_samplersOverflow != nil) {
            [state->_samplersOverflow removeObjectForKey:@(ps_mtl_stage_slot_key(stage, index))];
        }
    }
    if (fallback != nil) {
        needsFallback = ps_mtl_stage_sampler_needs_fallback(state, stageIdx, index, isCompare);
    }
    uint16_t newDowngradeMask = ps_mtl_stage_downgrade_mask(state, stageIdx);
    uint16_t deltaMask = (uint16_t)((oldDowngradeMask ^ newDowngradeMask) & state->_samplerMask[stageIdx]);
    if (index < PS_MTL_INLINE_SAMP_SLOTS) {
        deltaMask &= (uint16_t)~(1U << index);
    }
    while (deltaMask != 0U) {
        unsigned bitIdx = (unsigned)__builtin_ctz((unsigned)deltaMask);
        deltaMask &= (uint16_t)(deltaMask - 1U);
        PSMTLSamplerBindEntry *e = state->_samplers[stageIdx][bitIdx];
        if (e != nil) {
            BOOL useFb = ((newDowngradeMask & (uint16_t)(1U << bitIdx)) != 0U);
            id fb = objc_getAssociatedObject(e->_sampler, &kPSMTLSamplerNearestFallbackKey);
            id target = useFb ? (fb ?: e->_sampler) : e->_sampler;
            if (target != nil) {
                reapplyEntries[reapplyCount] = e;
                reapplyTargets[reapplyCount] = target;
                reapplyIndices[reapplyCount] = (NSUInteger)bitIdx;
                reapplyCount++;
            }
        }
    }
    os_unfair_lock_unlock(&state->_lock);
    for (NSUInteger i = 0; i < reapplyCount; i++) {
        ps_mtl_encoder_apply_sampler(encoder, stage, reapplyIndices[i], reapplyEntries[i], reapplyTargets[i]);
    }
    return needsFallback ? fallback : sampler;
}

static int32_t pt_mtl_store_sysctl_family_if_unset(int32_t current) {
    int32_t inferred = pt_infer_host_apple_gpu_family();
    if (inferred > 0) {
        os_unfair_lock_lock(&s_mtl_host_fam_lock);
        if (s_mtl_host_max_apple_family == 0) {
            s_mtl_host_max_apple_family = inferred;
        }
        current = s_mtl_host_max_apple_family;
        os_unfair_lock_unlock(&s_mtl_host_fam_lock);
    }
    return current;
}

static int32_t pt_mtl_host_max_apple_family(id dev) {
    os_unfair_lock_lock(&s_mtl_host_fam_lock);
    int32_t cached = s_mtl_host_max_apple_family;
    BOOL from_dev = s_mtl_host_fam_from_device;
    os_unfair_lock_unlock(&s_mtl_host_fam_lock);
    if (from_dev && cached > 0) {
        return cached;
    }
    if (dev == nil) {
        return (cached > 0) ? cached : pt_mtl_store_sysctl_family_if_unset(cached);
    }
    SEL sel = sel_registerName("supportsFamily:");
    BOOL pushed = NO;
    IMP origIMP = PS_MTL_LOOKUP_IMP(PT_MTL_SLOT_SUPPORTS_FAMILY, dev, pushed);
    int32_t found = 0;
    if (origIMP != NULL) {
        @try {
            for (int32_t fam = 1010; fam >= 1001; fam--) {
                if (((BOOL (*)(id, SEL, NSInteger))origIMP)(dev, sel, (NSInteger)fam)) {
                    found = fam;
                    break;
                }
            }
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    if (found > 0) {
        os_unfair_lock_lock(&s_mtl_host_fam_lock);
        s_mtl_host_max_apple_family = found;
        s_mtl_host_fam_from_device = YES;
        cached = found;
        os_unfair_lock_unlock(&s_mtl_host_fam_lock);
    } else if (cached == 0) {
        cached = pt_mtl_store_sysctl_family_if_unset(cached);
    }
    return cached;
}

static int32_t pt_mtl_effective_max_apple_gpu_family(id dev) {
    int32_t profileFam = pt_get_spoofed_max_apple_gpu_family();
    int32_t hostFam = pt_mtl_host_max_apple_family(dev);
    if (hostFam > 0 && profileFam > hostFam) {
        return hostFam;
    }
    return profileFam;
}

__attribute__((visibility("hidden"))) const char *pt_get_effective_gpu_gen_cstr(void) {
    const pt_device_profile_t *prof = pt_get_active_device_profile();
    return (prof != NULL && prof->gpu_gen != NULL && prof->gpu_gen[0] != '\0') ? prof->gpu_gen : "G13G";
}

__attribute__((visibility("hidden"))) const char *pt_get_effective_gpu_arch_cstr(void) {
    const pt_device_profile_t *prof = pt_get_active_device_profile();
    return (prof != NULL && prof->gpu_arch != NULL && prof->gpu_arch[0] != '\0') ? prof->gpu_arch : "applegpu_g13g";
}

__attribute__((visibility("hidden"))) uint32_t pt_get_effective_gpu_cores(void) {
    const pt_device_profile_t *prof = pt_get_active_device_profile();
    return (prof != NULL && prof->gpu_cores > 0U) ? prof->gpu_cores : 8U;
}

__attribute__((visibility("hidden"))) int32_t pt_get_effective_max_apple_gpu_family(void) {
    return pt_mtl_effective_max_apple_gpu_family(nil);
}

static uint64_t ps_mtl_spoofed_ram_bytes(void) {
    uint64_t mem = pt_get_spoofed_physical_memory();
    if (mem == 0) {
        mem = (uint64_t)[[NSProcessInfo processInfo] physicalMemory];
    }
    return mem;
}

static uint64_t ps_mtl_memory_cap(void) {
    return (ps_mtl_spoofed_ram_bytes() * 3ULL) / 4ULL;
}

static uint64_t ps_mtl_max_buffer_cap(void) {
    // iOS Metal maxBufferLength ceiling is ~50% of physical RAM
    return ps_mtl_spoofed_ram_bytes() / 2ULL;
}

static NSString *pt_mtl_spoofed_gpu_name_string(void) {
    const char *gpuName = pt_get_spoofed_gpu_name_cstr();
    if (gpuName != NULL && gpuName[0] != '\0') {
        static os_unfair_lock s_gpuNameLock = OS_UNFAIR_LOCK_INIT;
        static const char *s_lastGpuPtr = NULL;
        static char s_lastGpuBuf[128] = {0};
        static NSString *s_cachedGpuName = nil;
        os_unfair_lock_lock(&s_gpuNameLock);
        if (s_cachedGpuName == nil || (s_lastGpuPtr != gpuName && strncmp(s_lastGpuBuf, gpuName, sizeof(s_lastGpuBuf) - 1) != 0)) {
            NSString *s = [NSString stringWithUTF8String:gpuName];
            if (s.length > 0) {
                s_cachedGpuName = [s copy];
                s_lastGpuPtr = gpuName;
                strlcpy(s_lastGpuBuf, gpuName, sizeof(s_lastGpuBuf));
            }
        }
        NSString *result = s_cachedGpuName;
        os_unfair_lock_unlock(&s_gpuNameLock);
        if (result.length > 0) {
            return result;
        }
    }
    return @"Apple GPU";
}

static NSString *pt_mtl_spoofed_gpu_name_string_for_device(id dev) {
    (void)dev;
    return pt_mtl_spoofed_gpu_name_string();
}

static NSString *ps_mtl_sanitize_device_description(id dev, NSString *rawDesc) {
    (void)dev;
    if (rawDesc.length == 0) {
        return rawDesc;
    }
    const pt_device_profile_t *prof = pt_get_active_device_profile();
    const char *gpuGen = (prof != NULL && prof->gpu_gen != NULL && prof->gpu_gen[0] != '\0')
        ? prof->gpu_gen
        : "G13G";
    NSString *spoofedClassTag = [NSString stringWithFormat:@"AGX%sDevice", gpuGen];
    NSString *spoofedGpuName = pt_mtl_spoofed_gpu_name_string();

    static NSRegularExpression *s_agxTagRe = nil;
    static NSRegularExpression *s_nameLineRe = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        s_agxTagRe = [NSRegularExpression
            regularExpressionWithPattern:@"\\bAGX(?:Metal)?G[0-9]+[A-Za-z0-9_]*Device\\b"
                                 options:0
                                   error:nil];
        s_nameLineRe = [NSRegularExpression
            regularExpressionWithPattern:@"^([ \\t]*name[ \\t]*=[ \\t]*)([^\\r\\n]+)$"
                                 options:NSRegularExpressionAnchorsMatchLines
                                   error:nil];
    });

    NSString *res = rawDesc;
    if (s_agxTagRe != nil) {
        NSString *escapedTag = [NSRegularExpression escapedTemplateForString:spoofedClassTag];
        res = [s_agxTagRe stringByReplacingMatchesInString:res
                                                   options:0
                                                     range:NSMakeRange(0, res.length)
                                              withTemplate:escapedTag];
    }
    if (s_nameLineRe != nil) {
        NSString *escapedName = [NSRegularExpression escapedTemplateForString:spoofedGpuName];
        res = [s_nameLineRe stringByReplacingMatchesInString:res
                                                     options:0
                                                       range:NSMakeRange(0, res.length)
                                                withTemplate:[NSString stringWithFormat:@"$1%@", escapedName]];
    }
    // Also scrub any raw host device name occurrences outside the `name = ...` line
    if (dev != nil) {
        NSString *rawName = nil;
        PS_MTL_CALL_ORIG_INTO(rawName, PT_MTL_SLOT_NAME, dev, NSString *(*)(id, SEL), @selector(name));
        if (rawName.length > 0 &&
            ![rawName isEqualToString:spoofedGpuName] &&
            ![spoofedGpuName containsString:rawName]) {
            res = [res stringByReplacingOccurrencesOfString:rawName withString:spoofedGpuName];
        }
    }
    return res;
}

- (NSString *) pm_mtl_device_name {
    if (!pt_is_bypass_enabled() ||
        ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        PS_MTL_RETURN_ORIG(PT_MTL_SLOT_NAME, self, NSString *(*)(id, SEL),
                           pt_mtl_spoofed_gpu_name_string_for_device(self), @selector(name));
    }
    return pt_mtl_spoofed_gpu_name_string_for_device(self);
}

#define PS_MTL_DESC_HOOK(hookName, origSel, slot) \
- (NSString *) hookName { \
    const void *caller = __builtin_return_address(0); \
    NSString *orig = nil; \
    PS_MTL_CALL_ORIG_INTO(orig, (slot), self, NSString *(*)(id, SEL), (origSel)); \
    if (orig.length > 0 && pt_is_bypass_enabled() && !ps_is_effective_system_or_playtools_caller(caller)) { \
        return ps_mtl_sanitize_device_description(self, orig); \
    } \
    return orig; \
}

PS_MTL_DESC_HOOK(pm_ps_mtl_description, @selector(description), PT_MTL_SLOT_DESCRIPTION)
PS_MTL_DESC_HOOK(pm_ps_mtl_debugDescription, @selector(debugDescription), PT_MTL_SLOT_DEBUG_DESCRIPTION)

- (NSString *) pm_ps_mtl_formattedDescription:(NSUInteger)indent {
    const void *caller = __builtin_return_address(0);
    NSString *orig = nil;
    PS_MTL_CALL_ORIG_INTO(orig, PT_MTL_SLOT_FORMATTED_DESCRIPTION, self, NSString *(*)(id, SEL, NSUInteger),
                          sel_registerName("formattedDescription:"), indent);
    if (orig.length > 0 && pt_is_bypass_enabled() && !ps_is_effective_system_or_playtools_caller(caller)) {
        return ps_mtl_sanitize_device_description(self, orig);
    }
    return orig;
}

- (uint64_t) pm_ps_mtl_recommendedMaxWorkingSetSize {
    const void *caller = __builtin_return_address(0);
    uint64_t orig = 0;
    PS_MTL_CALL_ORIG_INTO(orig, PT_MTL_SLOT_WORKING_SET, self, uint64_t (*)(id, SEL),
                          sel_registerName("recommendedMaxWorkingSetSize"));
    if (pt_is_bypass_enabled() && !ps_is_effective_system_or_playtools_caller(caller)) {
        uint64_t mem = ps_mtl_spoofed_ram_bytes();
        uint64_t cap = ps_mtl_memory_cap();
        uint64_t floorVal = (mem * 5ULL) / 8ULL;
        if (cap > 0 && orig > cap) {
            return cap;
        }
        if (floorVal > 0 && orig < floorVal) {
            return (mem * 2ULL) / 3ULL;
        }
    }
    return orig;
}

- (NSUInteger) pm_ps_mtl_maxBufferLength {
    const void *caller = __builtin_return_address(0);
    NSUInteger orig = 0;
    PS_MTL_CALL_ORIG_INTO(orig, PT_MTL_SLOT_MAX_BUF, self, NSUInteger (*)(id, SEL),
                          sel_registerName("maxBufferLength"));
    if (pt_is_bypass_enabled() && !ps_is_effective_system_or_playtools_caller(caller)) {
        uint64_t cap = ps_mtl_max_buffer_cap();
        if (cap > 0 && (uint64_t)orig > cap) {
            return (NSUInteger)cap;
        }
    }
    return orig;
}

- (BOOL) pm_ps_mtl_supportsFamily:(NSInteger)gpuFamily {
    if (pt_is_bypass_enabled() && !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        // Hide macOS (2000..2999) and Mac Catalyst (4000..4999) GPU families on spoofed iOS
        if ((gpuFamily >= 2000 && gpuFamily < 3000) || (gpuFamily >= 4000 && gpuFamily < 5000)) {
            pt_shield_hit(PT_SHIELD_METAL_GPU_SPOOF);
            return NO;
        }
        int32_t maxAppleFam = pt_mtl_effective_max_apple_gpu_family(self);
        BOOL blocked =
            (gpuFamily >= 1001 && gpuFamily < 1100 && gpuFamily > (NSInteger)maxAppleFam) ||
            (gpuFamily == 3002 && maxAppleFam < 1003) ||
            (gpuFamily == 3003 && maxAppleFam < 1005) ||
            (gpuFamily == 5001 && (pt_is_compat13_7_active() || maxAppleFam < 1007)) ||
            (gpuFamily == 5002 && (pt_get_reported_ios_version_override(NULL) != NULL || maxAppleFam < 1007));
        if (blocked) {
            pt_shield_hit(PT_SHIELD_METAL_GPU_SPOOF);
            return NO;
        }
    }
    PS_MTL_RETURN_ORIG_CACHED(PT_MTL_SLOT_SUPPORTS_FAMILY, self, BOOL (*)(id, SEL, NSInteger), NO,
                              sel_registerName("supportsFamily:"), gpuFamily);
}

- (BOOL) pm_ps_mtl_supportsFeatureSet:(NSUInteger)featureSet {
    if (pt_is_bypass_enabled() && !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        // macOS (10000+) and tvOS (30000+) feature sets do not exist on iOS
        if (featureSet >= 10000U) {
            return NO;
        }
        int32_t maxAppleFam = pt_mtl_effective_max_apple_gpu_family(self);
        if (((featureSet == 11U || featureSet == 15U) && maxAppleFam < 1004) ||
            (featureSet == 16U && maxAppleFam < 1005)) {
            return NO;
        }
        if (featureSet <= 16U) {
            return YES;
        }
    }
    PS_MTL_RETURN_ORIG_CACHED(PT_MTL_SLOT_SUPPORTS_FSET, self, BOOL (*)(id, SEL, NSUInteger), NO,
                              sel_registerName("supportsFeatureSet:"), featureSet);
}

#define PS_MTL_DEV_CAP_HOOK(retType, hookName, origSelStr, slot, extraCond, spoofVal, fallbackVal) \
- (retType) hookName { \
    if (pt_is_bypass_enabled() && \
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)) && \
        (extraCond)) { \
        return (spoofVal); \
    } \
    PS_MTL_RETURN_ORIG((slot), self, retType (*)(id, SEL), (fallbackVal), sel_registerName(origSelStr)); \
}

#define PS_MTL_COND_FAM_LT(fam) (pt_is_compat13_7_active() || pt_mtl_effective_max_apple_gpu_family(self) < (fam))
#define PS_MTL_COND_NO_32F \
    (pt_is_compat13_7_active() || pt_mtl_effective_max_apple_gpu_family(self) < 1007 || \
     (!pt_get_spoofed_device_is_ipad() && pt_mtl_effective_max_apple_gpu_family(self) < 1009))

PS_MTL_DEV_CAP_HOOK(BOOL, pm_ps_mtl_supportsBCTextureCompression, "supportsBCTextureCompression", PT_MTL_SLOT_SUPPORTS_BC, (pt_is_compat13_7_active() || !pt_get_spoofed_device_is_ipad() || pt_mtl_effective_max_apple_gpu_family(self) < 1007), NO, NO)
PS_MTL_DEV_CAP_HOOK(BOOL, pm_ps_mtl_supports32BitFloatFiltering, "supports32BitFloatFiltering", PT_MTL_SLOT_SUPPORTS_32F, PS_MTL_COND_NO_32F, NO, NO)
PS_MTL_DEV_CAP_HOOK(BOOL, pm_ps_mtl_isLowPower, "isLowPower", PT_MTL_SLOT_IS_LOW_POWER, YES, NO, NO)
PS_MTL_DEV_CAP_HOOK(BOOL, pm_ps_mtl_isHeadless, "isHeadless", PT_MTL_SLOT_IS_HEADLESS, YES, NO, NO)
PS_MTL_DEV_CAP_HOOK(BOOL, pm_ps_mtl_isRemovable, "isRemovable", PT_MTL_SLOT_IS_REMOVABLE, YES, NO, NO)
PS_MTL_DEV_CAP_HOOK(NSUInteger, pm_ps_mtl_location, "location", PT_MTL_SLOT_LOCATION, YES, 0U, 0U)
PS_MTL_DEV_CAP_HOOK(NSUInteger, pm_ps_mtl_locationNumber, "locationNumber", PT_MTL_SLOT_LOCATION_NUMBER, YES, 0U, 0U)
PS_MTL_DEV_CAP_HOOK(uint64_t, pm_ps_mtl_peerGroupID, "peerGroupID", PT_MTL_SLOT_PEER_GROUP_ID, YES, 0ULL, 0ULL)
PS_MTL_DEV_CAP_HOOK(uint32_t, pm_ps_mtl_peerIndex, "peerIndex", PT_MTL_SLOT_PEER_INDEX, YES, 0U, 0U)
PS_MTL_DEV_CAP_HOOK(uint32_t, pm_ps_mtl_peerCount, "peerCount", PT_MTL_SLOT_PEER_COUNT, YES, 0U, 0U)

static uint64_t pt_spoofed_mtl_registry_id(void) {
    static uint64_t s_spoofed_rid = 0ULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        uint64_t rid = 0x100000180ULL + (uint64_t)arc4random_uniform(0x1E00U);
        uint64_t real_rid = pt_get_real_agx_registry_id();
        if (real_rid != 0ULL && rid == real_rid) {
            rid ^= 0x10ULL;
        }
        s_spoofed_rid = rid;
    });
    return s_spoofed_rid;
}

__attribute__((visibility("hidden"))) uint64_t pt_get_spoofed_mtl_registry_id(void) {
    return pt_spoofed_mtl_registry_id();
}

PS_MTL_DEV_CAP_HOOK(uint64_t, pm_ps_mtl_registryID, "registryID", PT_MTL_SLOT_REGISTRY_ID, YES, pt_spoofed_mtl_registry_id(), pt_spoofed_mtl_registry_id())
PS_MTL_DEV_CAP_HOOK(BOOL, pm_ps_mtl_supportsRaytracing, "supportsRaytracing", PT_MTL_SLOT_SUPPORTS_RT, PS_MTL_COND_FAM_LT(1007), NO, NO)
PS_MTL_DEV_CAP_HOOK(BOOL, pm_ps_mtl_supportsRaytracingFromRender, "supportsRaytracingFromRender", PT_MTL_SLOT_SUPPORTS_RT_RENDER, PS_MTL_COND_FAM_LT(1007), NO, NO)
PS_MTL_DEV_CAP_HOOK(BOOL, pm_ps_mtl_supportsPrimitiveMotionBlur, "supportsPrimitiveMotionBlur", PT_MTL_SLOT_SUPPORTS_MOTION_BLUR, PS_MTL_COND_FAM_LT(1007), NO, NO)
PS_MTL_DEV_CAP_HOOK(BOOL, pm_ps_mtl_supportsFunctionPointers, "supportsFunctionPointers", PT_MTL_SLOT_SUPPORTS_FN_PTR, PS_MTL_COND_FAM_LT(1006), NO, NO)
PS_MTL_DEV_CAP_HOOK(BOOL, pm_ps_mtl_supportsFunctionPointersFromRender, "supportsFunctionPointersFromRender", PT_MTL_SLOT_SUPPORTS_FN_PTR_RENDER, PS_MTL_COND_FAM_LT(1006), NO, NO)
PS_MTL_DEV_CAP_HOOK(BOOL, pm_ps_mtl_supportsDynamicLibraries, "supportsDynamicLibraries", PT_MTL_SLOT_SUPPORTS_DYN_LIB, PS_MTL_COND_FAM_LT(1006), NO, NO)
PS_MTL_DEV_CAP_HOOK(BOOL, pm_ps_mtl_supportsRenderDynamicLibraries, "supportsRenderDynamicLibraries", PT_MTL_SLOT_SUPPORTS_RENDER_DYN_LIB, PS_MTL_COND_FAM_LT(1006), NO, NO)
PS_MTL_DEV_CAP_HOOK(BOOL, pm_ps_mtl_supportsPullModelInterpolation, "supportsPullModelInterpolation", PT_MTL_SLOT_SUPPORTS_PULL_INTERP, PS_MTL_COND_FAM_LT(1007), NO, NO)
PS_MTL_DEV_CAP_HOOK(BOOL, pm_ps_mtl_supportsShaderBarycentricCoordinates, "supportsShaderBarycentricCoordinates", PT_MTL_SLOT_SUPPORTS_BARYCENTRIC, PS_MTL_COND_FAM_LT(1007), NO, NO)
PS_MTL_DEV_CAP_HOOK(BOOL, pm_ps_mtl_areBarycentricCoordsSupported, "areBarycentricCoordsSupported", PT_MTL_SLOT_ARE_BARYCENTRIC, PS_MTL_COND_FAM_LT(1007), NO, NO)
PS_MTL_DEV_CAP_HOOK(BOOL, pm_ps_mtl_supportsQueryTextureLOD, "supportsQueryTextureLOD", PT_MTL_SLOT_SUPPORTS_QUERY_LOD, PS_MTL_COND_FAM_LT(1004), NO, NO)
PS_MTL_DEV_CAP_HOOK(BOOL, pm_ps_mtl_supports32BitMSAA, "supports32BitMSAA", PT_MTL_SLOT_SUPPORTS_32BIT_MSAA, PS_MTL_COND_NO_32F, NO, NO)
PS_MTL_DEV_CAP_HOOK(NSArray *, pm_ps_mtl_counterSets, "counterSets", PT_MTL_SLOT_COUNTER_SETS, pt_is_compat13_7_active(), nil, nil)
PS_MTL_DEV_CAP_HOOK(NSUInteger, pm_ps_mtl_sparseTileSizeInBytes, "sparseTileSizeInBytes", PT_MTL_SLOT_SPARSE_TILE_SIZE, (pt_mtl_effective_max_apple_gpu_family(self) <= 1005), 0U, 0U)

- (PSMTLSize) pm_ps_mtl_sparseTileSizeWithTextureType:(NSUInteger)texType
                                         pixelFormat:(NSUInteger)pixelFormat
                                         sampleCount:(NSUInteger)sampleCount {
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)) &&
        pt_mtl_effective_max_apple_gpu_family(self) <= 1005) {
        return (PSMTLSize){ 0U, 0U, 0U };
    }
    PS_MTL_RETURN_ORIG(PT_MTL_SLOT_SPARSE_TILE_TEX, self,
                       PSMTLSize (*)(id, SEL, NSUInteger, NSUInteger, NSUInteger),
                       ((PSMTLSize){ 0U, 0U, 0U }),
                       sel_registerName("sparseTileSizeWithTextureType:pixelFormat:sampleCount:"),
                       texType, pixelFormat, sampleCount);
}

- (NSUInteger) pm_ps_mtl_sparseTileSizeInBytesForSparsePageSize:(NSInteger)sparsePageSize {
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)) &&
        (pt_is_compat13_7_active() || pt_mtl_effective_max_apple_gpu_family(self) <= 1005)) {
        return 0U;
    }
    PS_MTL_RETURN_ORIG(PT_MTL_SLOT_SPARSE_TILE_PAGE_BYTES, self,
                       NSUInteger (*)(id, SEL, NSInteger), 0U,
                       sel_registerName("sparseTileSizeInBytesForSparsePageSize:"), sparsePageSize);
}

- (PSMTLSize) pm_ps_mtl_sparseTileSizeWithTextureType:(NSUInteger)texType
                                         pixelFormat:(NSUInteger)pixelFormat
                                         sampleCount:(NSUInteger)sampleCount
                                      sparsePageSize:(NSInteger)sparsePageSize {
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)) &&
        (pt_is_compat13_7_active() || pt_mtl_effective_max_apple_gpu_family(self) <= 1005)) {
        return (PSMTLSize){ 0U, 0U, 0U };
    }
    PS_MTL_RETURN_ORIG(PT_MTL_SLOT_SPARSE_TILE_TEX_PAGE, self,
                       PSMTLSize (*)(id, SEL, NSUInteger, NSUInteger, NSUInteger, NSInteger),
                       ((PSMTLSize){ 0U, 0U, 0U }),
                       sel_registerName("sparseTileSizeWithTextureType:pixelFormat:sampleCount:sparsePageSize:"),
                       texType, pixelFormat, sampleCount, sparsePageSize);
}

PS_MTL_DEV_CAP_HOOK(BOOL, pm_ps_mtl_rasterOrderGroupsSupported, "areRasterOrderGroupsSupported", PT_MTL_SLOT_RASTER_ORDER_GROUPS, (pt_mtl_effective_max_apple_gpu_family(self) <= 1003), NO, NO)
PS_MTL_DEV_CAP_HOOK(NSUInteger, pm_ps_mtl_argumentBuffersSupport, "argumentBuffersSupport", PT_MTL_SLOT_ARG_BUFFERS, (pt_mtl_effective_max_apple_gpu_family(self) <= 1005), 0U, 0U)
PS_MTL_DEV_CAP_HOOK(NSUInteger, pm_ps_mtl_readWriteTextureSupport, "readWriteTextureSupport", PT_MTL_SLOT_RW_TEX, (pt_mtl_effective_max_apple_gpu_family(self) <= 1003), 0U, 1U)
PS_MTL_DEV_CAP_HOOK(PSMTLSize, pm_ps_mtl_maxThreadsPerThreadgroup, "maxThreadsPerThreadgroup", PT_MTL_SLOT_MAX_THREADS_TG, (pt_mtl_effective_max_apple_gpu_family(self) <= 1003), ((PSMTLSize){ 512, 512, 512 }), ((PSMTLSize){ 1024, 1024, 1024 }))
PS_MTL_DEV_CAP_HOOK(NSUInteger, pm_ps_mtl_maxThreadgroupMemoryLength, "maxThreadgroupMemoryLength", PT_MTL_SLOT_MAX_TG_MEM, (pt_mtl_effective_max_apple_gpu_family(self) <= 1003), 16384U, 32768U)

- (BOOL) pm_ps_mtl_supportsCounterSampling:(NSUInteger)samplingPoint {
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)) &&
        PS_MTL_COND_FAM_LT(1005)) {
        return NO;
    }
    PS_MTL_RETURN_ORIG(PT_MTL_SLOT_SUPPORTS_COUNTER_SAMPLING, self, BOOL (*)(id, SEL, NSUInteger), NO,
                       sel_registerName("supportsCounterSampling:"), samplingPoint);
}

- (NSString *) pm_ps_mtl_arch_name {
    if (pt_is_bypass_enabled() && !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        const char *archCStr = pt_get_effective_gpu_arch_cstr();
        if (archCStr != NULL && archCStr[0] != '\0') {
            NSString *spoofed = [NSString stringWithUTF8String:archCStr];
            if (spoofed.length > 0) {
                pt_shield_hit(PT_SHIELD_METAL_GPU_SPOOF);
                return spoofed;
            }
        }
    }
    PS_MTL_RETURN_ORIG(PT_MTL_SLOT_ARCH_NAME, self, NSString *(*)(id, SEL), @"applegpu_g13g", @selector(name));
}

- (id) pm_ps_mtl_architecture {
    if (pt_is_bypass_enabled() &&
        pt_is_compat13_7_active() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return nil;
    }
    (void)pt_mtl_host_max_apple_family(self);
    id arch = nil;
    PS_MTL_CALL_ORIG_INTO(arch, PT_MTL_SLOT_ARCHITECTURE, self, id (*)(id, SEL), sel_registerName("architecture"));
    if (arch != nil) {
        ps_swizzle_mtl_arch_class(object_getClass(arch));
    }
    return arch;
}

static inline void pt_mtl_record_compile_since(uint64_t t0_ns) {
    if (t0_ns == 0ULL) {
        return;
    }
    uint64_t t1_ns = pt_telemetry_continuous_ns_now();
    if (t1_ns > t0_ns) {
        uint64_t dt_us = (t1_ns - t0_ns) / 1000ULL;
        if (dt_us > 0ULL && dt_us < 60000000ULL) {
            pt_telemetry_record_shader_compile_us((uint32_t)dt_us);
        }
    }
}

static void ps_mtl_finish_lib_from_path(id lib, id device, NSString *path, BOOL allow32F) {
    if (lib == nil) {
        return;
    }
    if (allow32F && path.length > 0) {
        ps_mtl_attach_library_32f_path_if_needed(lib, device, path);
    } else {
        ps_swizzle_mtl_library_class(object_getClass(lib));
    }
}

static void ps_mtl_finish_function(id fn, id lib, NSString *name, id constantValues, BOOL appCaller) {
    if (fn == nil) {
        return;
    }
    if (appCaller) {
        ps_mtl_attach_function_32f_info(fn, lib, name, constantValues);
    } else {
        ps_swizzle_mtl_function_class(object_getClass(fn));
    }
}

static BOOL pt_mtl_prepare_source_compile_if_app(NSString **inoutSource,
                                                 id *inoutOptions,
                                                 const void *caller,
                                                 NSString **outNearestSource,
                                                 id *outCompileOptionsCopy,
                                                 NSError **outRejectError) {
    if (pt_mtl_should_reject_source_for_compat13(*inoutSource, *inoutOptions, outRejectError)) {
        return NO;
    }
    pt_mtl_prepare_options_and_source(*inoutSource, *inoutOptions, caller, inoutSource, inoutOptions, outNearestSource);
    if (outNearestSource != NULL && *outNearestSource != nil && outCompileOptionsCopy != NULL) {
        *outCompileOptionsCopy = ps_mtl_copy_if_supported(*inoutOptions);
    }
    return YES;
}

static id ps_mtl_finish_path_lib(id dev, NSString *path, BOOL checkPath, pt_mtl_slot_t slot, SEL sel, id arg, NSError **error) NS_RETURNS_RETAINED {
    if (checkPath) {
        NSError *rejectError = nil;
        if (pt_mtl_should_reject_metallib_path_for_compat13(path, &rejectError)) {
            if (error != NULL) {
                *error = rejectError;
            }
            return nil;
        }
    }
    id lib = nil;
    PS_MTL_CALL_ORIG_INTO(lib, slot, dev, ps_mtl_ret_id_err_fn, sel, arg, error);
    ps_mtl_finish_lib_from_path(lib, dev, checkPath ? path : nil, checkPath);
    return lib;
}

- (id) pm_ps_mtl_newLibraryWithSource:(NSString *)source options:(id)options error:(NSError **)error NS_RETURNS_RETAINED {
    const void *caller = __builtin_return_address(0);
    NSString *nearestSource = nil;
    id compileOptionsCopy = nil;
    BOOL appCaller = !ps_is_effective_system_or_playtools_caller(caller);
    if (appCaller && !pt_mtl_prepare_source_compile_if_app(&source, &options, caller, &nearestSource, &compileOptionsCopy, error)) {
        return nil;
    }
    uint64_t compileT0 = appCaller ? pt_telemetry_continuous_ns_now() : 0ULL;
    id lib = nil;
    PS_MTL_CALL_ORIG_INTO(lib, PT_MTL_SLOT_NEW_LIB_SYNC, self, ps_mtl_ret_id_id_err_fn,
                          sel_registerName("newLibraryWithSource:options:error:"), source, options, error);
    if (lib != nil) {
        ps_swizzle_mtl_library_class(object_getClass(lib));
    }
    if (appCaller) {
        pt_mtl_record_compile_since(compileT0);
        if (lib != nil && nearestSource != nil) {
            ps_mtl_attach_library_32f_info(lib, self, nearestSource, compileOptionsCopy);
        }
    }
    return lib;
}

- (void) pm_ps_mtl_newLibraryWithSource:(NSString *)source
                                options:(id)options
                      completionHandler:(void (^)(id library, NSError *error))completionHandler {
    const void *caller = __builtin_return_address(0);
    NSString *nearestSource = nil;
    id compileOptionsCopy = nil;
    BOOL appCaller = !ps_is_effective_system_or_playtools_caller(caller);
    if (appCaller) {
        NSError *rejectError = nil;
        if (!pt_mtl_prepare_source_compile_if_app(&source, &options, caller, &nearestSource, &compileOptionsCopy, &rejectError)) {
            if (completionHandler != nil) {
                completionHandler(nil, rejectError);
            }
            return;
        }
    }
    uint64_t compileT0 = appCaller ? pt_telemetry_continuous_ns_now() : 0ULL;
    void (^effectiveHandler)(id, NSError *) = completionHandler;
    if (appCaller && completionHandler != nil) {
        id dev = self;
        BOOL attach32F = (nearestSource != nil);
        void (^origHandler)(id, NSError *) = [completionHandler copy];
        effectiveHandler = ^(id library, NSError *error) {
            pt_mtl_record_compile_since(compileT0);
            if (library != nil) {
                ps_swizzle_mtl_library_class(object_getClass(library));
                if (attach32F) {
                    ps_mtl_attach_library_32f_info(library, dev, nearestSource, compileOptionsCopy);
                }
            }
            origHandler(library, error);
        };
    }
    PS_MTL_CALL_ORIG_VOID(PT_MTL_SLOT_NEW_LIB_ASYNC, self, void (*)(id, SEL, NSString *, id, id),
                          sel_registerName("newLibraryWithSource:options:completionHandler:"),
                          source, options, effectiveHandler);
}

- (id) pm_ps_mtl_newLibraryWithData:(id)data error:(NSError **)error NS_RETURNS_RETAINED {
    BOOL appCaller = !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0));
    if (appCaller) {
        NSError *rejectError = nil;
        if (pt_mtl_should_reject_metallib_dispatch_data_for_compat13(data, &rejectError)) {
            if (error != NULL) {
                *error = rejectError;
            }
            return nil;
        }
    }
    id lib = nil;
    PS_MTL_CALL_ORIG_INTO(lib, PT_MTL_SLOT_NEW_LIB_DATA, self, ps_mtl_ret_id_err_fn,
                          sel_registerName("newLibraryWithData:error:"), data, error);
    if (lib != nil) {
        if (appCaller) {
            ps_mtl_attach_library_32f_dispatch_data_if_needed(lib, self, data);
        } else {
            ps_swizzle_mtl_library_class(object_getClass(lib));
        }
    }
    return lib;
}

- (id) pm_ps_mtl_newLibraryWithURL:(NSURL *)url error:(NSError **)error NS_RETURNS_RETAINED {
    BOOL appFile = !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)) &&
                   [url isKindOfClass:[NSURL class]] && [url isFileURL];
    return ps_mtl_finish_path_lib(self, appFile ? url.path : nil, appFile,
                                  PT_MTL_SLOT_NEW_LIB_URL, sel_registerName("newLibraryWithURL:error:"), url, error);
}

- (id) pm_ps_mtl_newLibraryWithFile:(NSString *)filepath error:(NSError **)error NS_RETURNS_RETAINED {
    BOOL appPath = !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)) &&
                   [filepath isKindOfClass:[NSString class]];
    return ps_mtl_finish_path_lib(self, appPath ? filepath : nil, appPath,
                                  PT_MTL_SLOT_NEW_LIB_FILE, sel_registerName("newLibraryWithFile:error:"), filepath, error);
}

- (id) pm_ps_mtl_newDefaultLibrary NS_RETURNS_RETAINED {
    BOOL appCaller = !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0));
    id lib = nil;
    PS_MTL_CALL_ORIG_INTO(lib, PT_MTL_SLOT_NEW_DEFAULT_LIB, self, ps_mtl_ret_void_fn,
                          sel_registerName("newDefaultLibrary"));
    NSString *defaultPath = appCaller ? [[NSBundle mainBundle] pathForResource:@"default" ofType:@"metallib"] : nil;
    ps_mtl_finish_lib_from_path(lib, self, defaultPath, appCaller);
    return lib;
}

- (id) pm_ps_mtl_newDefaultLibraryWithBundle:(NSBundle *)bundle error:(NSError **)error NS_RETURNS_RETAINED {
    BOOL appCaller = !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0));
    id lib = nil;
    PS_MTL_CALL_ORIG_INTO(lib, PT_MTL_SLOT_NEW_DEFAULT_LIB_BUNDLE, self, ps_mtl_ret_id_err_fn,
                          sel_registerName("newDefaultLibraryWithBundle:error:"), bundle, error);
    NSString *defaultPath = (appCaller && [bundle isKindOfClass:[NSBundle class]])
        ? [bundle pathForResource:@"default" ofType:@"metallib"]
        : nil;
    ps_mtl_finish_lib_from_path(lib, self, defaultPath, appCaller);
    return lib;
}

- (id) pm_ps_mtl_newArgumentEncoderWithArguments:(id)arguments NS_RETURNS_RETAINED {
    id enc = nil;
    PS_MTL_CALL_ORIG_INTO(enc, PT_MTL_SLOT_DEV_NEW_ARG_ENC_ARGS, self, ps_mtl_ret_id_fn,
                          sel_registerName("newArgumentEncoderWithArguments:"), arguments);
    if (enc != nil) {
        ps_swizzle_mtl_argument_encoder_class(object_getClass(enc));
    }
    return enc;
}

- (id) pm_ps_mtl_lib_newFunctionWithName:(NSString *)name NS_RETURNS_RETAINED {
    BOOL appCaller = !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0));
    id fn = nil;
    PS_MTL_CALL_ORIG_INTO(fn, PT_MTL_SLOT_LIB_NEW_FN, self, ps_mtl_ret_id_fn,
                          sel_registerName("newFunctionWithName:"), name);
    ps_mtl_finish_function(fn, self, name, nil, appCaller);
    return fn;
}

- (id) pm_ps_mtl_lib_newFunctionWithName:(NSString *)name
                          constantValues:(id)constantValues
                                   error:(NSError **)error NS_RETURNS_RETAINED {
    BOOL appCaller = !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0));
    id fn = nil;
    PS_MTL_CALL_ORIG_INTO(fn, PT_MTL_SLOT_LIB_NEW_FN_CONST, self, ps_mtl_ret_id_id_err_fn,
                          sel_registerName("newFunctionWithName:constantValues:error:"), name, constantValues, error);
    ps_mtl_finish_function(fn, self, name, constantValues, appCaller);
    return fn;
}

- (void) pm_ps_mtl_lib_newFunctionWithName:(NSString *)name
                            constantValues:(id)constantValues
                         completionHandler:(void (^)(id function, NSError *error))completionHandler {
    BOOL appCaller = !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0));
    void (^effectiveHandler)(id, NSError *) = completionHandler;
    if (appCaller && completionHandler != nil) {
        id lib = self;
        NSString *nameCopy = [name copy];
        id constCopy = [constantValues respondsToSelector:@selector(copy)] ? [constantValues copy] : constantValues;
        void (^origHandler)(id, NSError *) = [completionHandler copy];
        effectiveHandler = ^(id fn, NSError *error) {
            if (fn != nil) {
                ps_mtl_attach_function_32f_info(fn, lib, nameCopy, constCopy);
            }
            origHandler(fn, error);
        };
    }
    PS_MTL_CALL_ORIG_VOID(PT_MTL_SLOT_LIB_NEW_FN_CONST_ASYNC, self, void (*)(id, SEL, NSString *, id, id),
                          sel_registerName("newFunctionWithName:constantValues:completionHandler:"),
                          name, constantValues, effectiveHandler);
}

- (id) pm_ps_mtl_fn_newArgumentEncoderWithBufferIndex:(NSUInteger)bufferIndex NS_RETURNS_RETAINED {
    id enc = nil;
    PS_MTL_CALL_ORIG_INTO(enc, PT_MTL_SLOT_FN_NEW_ARG_ENC, self, ps_mtl_ret_nsu_fn,
                          sel_registerName("newArgumentEncoderWithBufferIndex:"), bufferIndex);
    if (enc != nil) {
        ps_swizzle_mtl_argument_encoder_class(object_getClass(enc));
    }
    return enc;
}

- (id) pm_ps_mtl_fn_newArgumentEncoderWithBufferIndex:(NSUInteger)bufferIndex
                                           reflection:(id __autoreleasing *)reflection NS_RETURNS_RETAINED {
    id enc = nil;
    PS_MTL_CALL_ORIG_INTO(enc, PT_MTL_SLOT_FN_NEW_ARG_ENC_REFL, self, ps_mtl_ret_nsu_idptr_fn,
                          sel_registerName("newArgumentEncoderWithBufferIndex:reflection:"), bufferIndex, reflection);
    if (enc != nil) {
        ps_swizzle_mtl_argument_encoder_class(object_getClass(enc));
    }
    return enc;
}

static void ps_mtl_argenc_record_target(id argEnc,
                                        id argumentBuffer,
                                        NSUInteger startOffset,
                                        NSUInteger arrayElement,
                                        BOOL hasArrayElement) {
    PSMTLArgEncoderState *state = ps_mtl_arg_encoder_state(argEnc, argumentBuffer != nil);
    if (state != nil) {
        @synchronized (state) {
            state->_origBuffer = argumentBuffer;
            state->_startOffset = startOffset;
            state->_arrayElement = arrayElement;
            state->_hasArrayElement = hasArrayElement;
        }
    }
    if (argumentBuffer != nil) {
        PSMTLArgBuffer32FInfo *binfo = ps_mtl_arg_buffer_info(argumentBuffer, YES);
        if (binfo != nil) {
            @synchronized (argumentBuffer) {
                PSMTLArgBufferBucket *bucket = [binfo bucketForStartOffset:startOffset
                                                              arrayElement:arrayElement
                                                           hasArrayElement:hasArrayElement
                                                                    create:YES];
                if (bucket != nil) {
                    bucket->_argEncoder = argEnc;
                }
            }
        }
    }
}

static BOOL ps_mtl_argenc_snapshot_state(id argEnc,
                                         id *outOrigBuf,
                                         NSUInteger *outOff,
                                         NSUInteger *outElem,
                                         BOOL *outHasElem) {
    PSMTLArgEncoderState *state = ps_mtl_arg_encoder_state(argEnc, NO);
    id origBuf = nil;
    NSUInteger off = 0U, elem = 0U;
    BOOL hasElem = NO;
    if (state != nil) {
        @synchronized (state) {
            origBuf = state->_origBuffer;
            off = state->_startOffset;
            elem = state->_arrayElement;
            hasElem = state->_hasArrayElement;
        }
    }
    if (origBuf == nil) {
        return NO;
    }
    *outOrigBuf = origBuf;
    *outOff = off;
    *outElem = elem;
    *outHasElem = hasElem;
    return YES;
}

#define PS_MTL_ARGENC_MIRROR(argEnc, origBuf, nearestBuf, off, elem, hasElem, slot, fnType, ...) \
    @synchronized (argEnc) { \
        ps_mtl_arg_encoder_bind_orig_imp((argEnc), (nearestBuf), (off), (elem), (hasElem)); \
        @try { \
            PS_MTL_CALL_ORIG_VOID_CACHED((slot), (argEnc), fnType, __VA_ARGS__); \
        } @finally { \
            ps_mtl_arg_encoder_bind_orig_imp((argEnc), (origBuf), (off), (elem), (hasElem)); \
        } \
    }

static void ps_mtl_argenc_handle_pipelines(id self,
                                           const id __unsafe_unretained *pipelines,
                                           NSRange range,
                                           BOOL isRange,
                                           BOOL isCompute,
                                           pt_mtl_slot_t slot,
                                           SEL sel) {
    if (!ps_mtl_needs_32f_emulation() || range.length == 0 || range.length > 256) {
        return;
    }
    id origBuf = nil;
    NSUInteger off = 0U, elem = 0U;
    BOOL hasElem = NO;
    if (!ps_mtl_argenc_snapshot_state(self, &origBuf, &off, &elem, &hasElem)) {
        return;
    }
    BOOL hasAny = isRange ? (pipelines != NULL) : (pipelines != NULL && pipelines[0] != nil);
    PSMTLArgBuffer32FInfo *binfo = ps_mtl_arg_buffer_info(origBuf, hasAny);
    id nearestBuf = nil;
    if (binfo != nil) {
        @synchronized (origBuf) {
            PSMTLArgBufferBucket *bucket = [binfo bucketForStartOffset:off
                                                          arrayElement:elem
                                                       hasArrayElement:hasElem
                                                                create:hasAny];
            if (bucket != nil) {
                bucket->_argEncoder = self;
                NSMutableDictionary<NSNumber *, id> *dict =
                    isCompute ? bucket->_encodedComputePipelinesByIndex : bucket->_encodedRenderPipelinesByIndex;
                for (NSUInteger i = 0; i < range.length; i++) {
                    id p = (pipelines != NULL) ? pipelines[i] : nil;
                    NSNumber *idxKey = @(range.location + i);
                    if (p != nil) {
                        dict[idxKey] = p;
                    } else {
                        [dict removeObjectForKey:idxKey];
                    }
                }
            }
            nearestBuf = binfo->_nearestBuffer;
        }
    }
    if (nearestBuf != nil) {
        id __unsafe_unretained stackPipes[256];
        for (NSUInteger i = 0; i < range.length; i++) {
            id p = (pipelines != NULL) ? pipelines[i] : nil;
            PSMTLPipeline32FInfo *pinfo = (p != nil) ? objc_getAssociatedObject(p, &kPSMTLPipeline32FInfoKey) : nil;
            stackPipes[i] = (pinfo != nil) ? ([pinfo nearestPipeline] ?: p) : p;
        }
        if (isRange) {
            PS_MTL_ARGENC_MIRROR(self, origBuf, nearestBuf, off, elem, hasElem,
                                 slot, void (*)(id, SEL, const id __unsafe_unretained *, NSRange), sel, stackPipes, range);
        } else {
            PS_MTL_ARGENC_MIRROR(self, origBuf, nearestBuf, off, elem, hasElem,
                                 slot, void (*)(id, SEL, id, NSUInteger), sel, stackPipes[0], range.location);
        }
    }
}

static void ps_mtl_argenc_handle_samplers(id self,
                                          const id __unsafe_unretained *samplers,
                                          NSRange range,
                                          BOOL isRange,
                                          pt_mtl_slot_t slot,
                                          SEL sel) {
    if (!ps_mtl_needs_32f_emulation() || (isRange && (samplers == NULL || range.length == 0 || range.length > 256))) {
        return;
    }
    id origBuf = nil;
    NSUInteger off = 0U, elem = 0U;
    BOOL hasElem = NO;
    if (!ps_mtl_argenc_snapshot_state(self, &origBuf, &off, &elem, &hasElem)) {
        return;
    }
    PSMTLArgBuffer32FInfo *binfo = ps_mtl_arg_buffer_info(origBuf, YES);
    BOOL shouldMirrorNow = NO;
    id nearestBuf = nil;
    if (binfo != nil) {
        @synchronized (origBuf) {
            PSMTLArgBufferBucket *bucket = [binfo bucketForStartOffset:off
                                                          arrayElement:elem
                                                       hasArrayElement:hasElem
                                                                create:YES];
            if (bucket != nil) {
                bucket->_argEncoder = self;
                for (NSUInteger i = 0; i < range.length; i++) {
                    id s = (samplers != NULL) ? samplers[i] : nil;
                    NSNumber *idxKey = @(range.location + i);
                    if (s != nil) {
                        bucket->_encodedSamplersByIndex[idxKey] = s;
                    } else {
                        [bucket->_encodedSamplersByIndex removeObjectForKey:idxKey];
                    }
                }
            }
            nearestBuf = binfo->_nearestBuffer;
            shouldMirrorNow = (nearestBuf != nil || binfo->_contains32FTexture);
        }
    }
    id __unsafe_unretained stackBuf[256];
    BOOL anyFallback = NO;
    for (NSUInteger i = 0; i < range.length; i++) {
        id s = (samplers != NULL) ? samplers[i] : nil;
        id fb = (s != nil) ? objc_getAssociatedObject(s, &kPSMTLSamplerNearestFallbackKey) : nil;
        stackBuf[i] = fb ?: s;
        if (fb != nil) {
            anyFallback = YES;
        }
    }
    if (anyFallback || shouldMirrorNow) {
        if (nearestBuf == nil) {
            (void)ps_mtl_arg_buffer_ensure_nearest(origBuf);
            return;
        }
        if (isRange) {
            PS_MTL_ARGENC_MIRROR(self, origBuf, nearestBuf, off, elem, hasElem,
                                 slot, void (*)(id, SEL, const id __unsafe_unretained *, NSRange),
                                 sel, anyFallback ? stackBuf : samplers, range);
        } else {
            PS_MTL_ARGENC_MIRROR(self, origBuf, nearestBuf, off, elem, hasElem,
                                 slot, void (*)(id, SEL, id, NSUInteger),
                                 sel, stackBuf[0], range.location);
        }
    }
}

static void ps_mtl_argenc_handle_textures(id self,
                                          const id __unsafe_unretained *textures,
                                          NSRange range,
                                          BOOL isRange,
                                          pt_mtl_slot_t slot,
                                          SEL sel) {
    id origBuf = nil;
    NSUInteger off = 0U, elem = 0U;
    BOOL hasElem = NO;
    if (!ps_mtl_argenc_snapshot_state(self, &origBuf, &off, &elem, &hasElem)) {
        return;
    }
    BOOL any32F = NO;
    if (textures != NULL) {
        for (NSUInteger i = 0; i < range.length; i++) {
            if (ps_mtl_texture_is_32f(textures[i])) {
                any32F = YES;
                break;
            }
        }
    }
    PSMTLArgBuffer32FInfo *binfo = ps_mtl_arg_buffer_info(origBuf, any32F);
    id nearestBuf = nil;
    BOOL needsSyncCreate = NO;
    if (binfo != nil) {
        @synchronized (origBuf) {
            PSMTLArgBufferBucket *bucket = [binfo bucketForStartOffset:off
                                                          arrayElement:elem
                                                       hasArrayElement:hasElem
                                                                create:any32F];
            if (bucket != nil) {
                bucket->_argEncoder = self;
                for (NSUInteger i = 0; i < range.length; i++) {
                    id tex = (textures != NULL) ? textures[i] : nil;
                    NSNumber *idxKey = @(range.location + i);
                    if (ps_mtl_texture_is_32f(tex)) {
                        [bucket->_encoded32FTexIndices addObject:idxKey];
                    } else {
                        [bucket->_encoded32FTexIndices removeObject:idxKey];
                    }
                }
            }
            binfo->_contains32FTexture = [binfo anyBucketHas32FTexture];
            nearestBuf = binfo->_nearestBuffer;
            needsSyncCreate = (nearestBuf == nil && binfo->_contains32FTexture);
        }
    }
    if (needsSyncCreate) {
        nearestBuf = ps_mtl_arg_buffer_sync_from_orig(origBuf, binfo, 0);
    }
    if (nearestBuf != nil) {
        if (isRange) {
            PS_MTL_ARGENC_MIRROR(self, origBuf, nearestBuf, off, elem, hasElem,
                                 slot, void (*)(id, SEL, const id __unsafe_unretained *, NSRange), sel, textures, range);
        } else {
            PS_MTL_ARGENC_MIRROR(self, origBuf, nearestBuf, off, elem, hasElem,
                                 slot, void (*)(id, SEL, id, NSUInteger),
                                 sel, (textures != NULL) ? textures[0] : nil, range.location);
        }
    }
}

static void ps_mtl_argenc_handle_buffers(id self,
                                         const id __unsafe_unretained *buffers,
                                         const NSUInteger *offsets,
                                         NSRange range,
                                         BOOL isRange,
                                         pt_mtl_slot_t slot,
                                         SEL sel) {
    if (range.length == 0 || range.length > 256) {
        return;
    }
    id origBuf = nil;
    NSUInteger off = 0U, elem = 0U;
    BOOL hasElem = NO;
    if (!ps_mtl_argenc_snapshot_state(self, &origBuf, &off, &elem, &hasElem)) {
        return;
    }
    id __unsafe_unretained stackBufs[256];
    BOOL anyNested = NO;
    BOOL anyNested32F = NO;
    for (NSUInteger i = 0; i < range.length; i++) {
        id b = (buffers != NULL) ? buffers[i] : nil;
        PSMTLArgBuffer32FInfo *ni = (b != nil && b != origBuf)
            ? objc_getAssociatedObject(b, &kPSMTLArgBuffer32FInfoKey)
            : nil;
        if (ni != nil) {
            anyNested = YES;
            @synchronized (b) {
                if (ni->_contains32FTexture) {
                    anyNested32F = YES;
                }
            }
        }
    }
    BOOL hasAny = isRange ? (buffers != NULL) : (buffers != NULL && buffers[0] != nil);
    PSMTLArgBuffer32FInfo *binfo = ps_mtl_arg_buffer_info(origBuf, hasAny);
    id nearestBuf = nil;
    BOOL needsSyncCreate = NO;
    if (binfo != nil) {
        @synchronized (origBuf) {
            PSMTLArgBufferBucket *bucket = [binfo bucketForStartOffset:off
                                                          arrayElement:elem
                                                       hasArrayElement:hasElem
                                                                create:hasAny];
            if (bucket != nil) {
                bucket->_argEncoder = self;
                for (NSUInteger i = 0; i < range.length; i++) {
                    id b = (buffers != NULL) ? buffers[i] : nil;
                    NSUInteger o = (offsets != NULL) ? offsets[i] : 0U;
                    NSNumber *idxKey = @(range.location + i);
                    if (b != nil) {
                        bucket->_encodedBuffersByIndex[idxKey] = @[b, @(o)];
                    } else {
                        [bucket->_encodedBuffersByIndex removeObjectForKey:idxKey];
                    }
                }
            }
            if (anyNested32F) {
                binfo->_hasNested32FBuffer = YES;
                binfo->_contains32FTexture = YES;
            }
            nearestBuf = binfo->_nearestBuffer;
            needsSyncCreate = (nearestBuf == nil && binfo->_contains32FTexture);
        }
    }
    if (needsSyncCreate) {
        ps_mtl_arg_buffer_sync_from_orig(origBuf, binfo, 0);
    } else if (nearestBuf != nil) {
        BOOL useStackBufs = (anyNested && buffers != NULL && range.length <= 256U);
        if (useStackBufs) {
            for (NSUInteger i = 0; i < range.length; i++) {
                id b = buffers[i];
                PSMTLArgBuffer32FInfo *ni = (b != nil && b != origBuf)
                    ? objc_getAssociatedObject(b, &kPSMTLArgBuffer32FInfoKey)
                    : nil;
                stackBufs[i] = (ni != nil) ? (ps_mtl_arg_buffer_sync_from_orig(b, ni, 1) ?: b) : b;
            }
        }
        if (isRange) {
            PS_MTL_ARGENC_MIRROR(self, origBuf, nearestBuf, off, elem, hasElem,
                                 slot, void (*)(id, SEL, const id __unsafe_unretained *, const NSUInteger *, NSRange),
                                 sel, useStackBufs ? stackBufs : buffers, offsets, range);
        } else {
            id b0 = useStackBufs ? stackBufs[0] : (buffers != NULL ? buffers[0] : nil);
            NSUInteger o0 = (offsets != NULL) ? offsets[0] : 0U;
            PS_MTL_ARGENC_MIRROR(self, origBuf, nearestBuf, off, elem, hasElem,
                                 slot, void (*)(id, SEL, id, NSUInteger, NSUInteger),
                                 sel, b0, o0, range.location);
        }
    }
}

- (void) pm_ps_mtl_argenc_setArgumentBuffer:(id)argumentBuffer offset:(NSUInteger)offset {
    if (!ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        ps_mtl_argenc_record_target(self, argumentBuffer, offset, 0U, NO);
    }
    PS_MTL_CALL_ORIG_VOID_CACHED(PT_MTL_SLOT_ARGENC_SET_BUF, self, void (*)(id, SEL, id, NSUInteger),
                                 sel_registerName("setArgumentBuffer:offset:"), argumentBuffer, offset);
}

- (void) pm_ps_mtl_argenc_setArgumentBuffer:(id)argumentBuffer
                                startOffset:(NSUInteger)startOffset
                               arrayElement:(NSUInteger)arrayElement {
    if (!ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        ps_mtl_argenc_record_target(self, argumentBuffer, startOffset, arrayElement, YES);
    }
    PS_MTL_CALL_ORIG_VOID_CACHED(PT_MTL_SLOT_ARGENC_SET_BUF_ARR, self, void (*)(id, SEL, id, NSUInteger, NSUInteger),
                                 sel_registerName("setArgumentBuffer:startOffset:arrayElement:"),
                                 argumentBuffer, startOffset, arrayElement);
}

- (void) pm_ps_mtl_argenc_setSamplerState:(id)sampler atIndex:(NSUInteger)index {
    const void *caller = __builtin_return_address(0);
    SEL sel = sel_registerName("setSamplerState:atIndex:");
    PS_MTL_CALL_ORIG_VOID_CACHED(PT_MTL_SLOT_ARGENC_SET_SAMP, self, void (*)(id, SEL, id, NSUInteger),
                                 sel, sampler, index);
    if (!ps_is_effective_system_or_playtools_caller(caller)) {
        id __unsafe_unretained one = sampler;
        ps_mtl_argenc_handle_samplers(self, &one, NSMakeRange(index, 1), NO, PT_MTL_SLOT_ARGENC_SET_SAMP, sel);
    }
}

- (void) pm_ps_mtl_argenc_setSamplerStates:(const id __unsafe_unretained *)samplers withRange:(NSRange)range {
    const void *caller = __builtin_return_address(0);
    SEL sel = sel_registerName("setSamplerStates:withRange:");
    PS_MTL_CALL_ORIG_VOID_CACHED(PT_MTL_SLOT_ARGENC_SET_SAMPS, self,
                                 void (*)(id, SEL, const id __unsafe_unretained *, NSRange), sel, samplers, range);
    if (!ps_is_effective_system_or_playtools_caller(caller)) {
        ps_mtl_argenc_handle_samplers(self, samplers, range, YES, PT_MTL_SLOT_ARGENC_SET_SAMPS, sel);
    }
}

- (void) pm_ps_mtl_argenc_setTexture:(id)texture atIndex:(NSUInteger)index {
    const void *caller = __builtin_return_address(0);
    SEL sel = sel_registerName("setTexture:atIndex:");
    PS_MTL_CALL_ORIG_VOID_CACHED(PT_MTL_SLOT_ARGENC_SET_TEX, self, void (*)(id, SEL, id, NSUInteger),
                                 sel, texture, index);
    if (!ps_is_effective_system_or_playtools_caller(caller)) {
        id __unsafe_unretained one = texture;
        ps_mtl_argenc_handle_textures(self, &one, NSMakeRange(index, 1), NO, PT_MTL_SLOT_ARGENC_SET_TEX, sel);
    }
}

- (void) pm_ps_mtl_argenc_setTextures:(const id __unsafe_unretained *)textures withRange:(NSRange)range {
    const void *caller = __builtin_return_address(0);
    SEL sel = sel_registerName("setTextures:withRange:");
    PS_MTL_CALL_ORIG_VOID_CACHED(PT_MTL_SLOT_ARGENC_SET_TEXS, self,
                                 void (*)(id, SEL, const id __unsafe_unretained *, NSRange), sel, textures, range);
    if (!ps_is_effective_system_or_playtools_caller(caller)) {
        ps_mtl_argenc_handle_textures(self, textures, range, YES, PT_MTL_SLOT_ARGENC_SET_TEXS, sel);
    }
}

- (void) pm_ps_mtl_argenc_setBuffer:(id)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index {
    const void *caller = __builtin_return_address(0);
    SEL sel = sel_registerName("setBuffer:offset:atIndex:");
    PS_MTL_CALL_ORIG_VOID_CACHED(PT_MTL_SLOT_ARGENC_SET_DBUF, self, void (*)(id, SEL, id, NSUInteger, NSUInteger),
                                 sel, buffer, offset, index);
    if (!ps_is_effective_system_or_playtools_caller(caller)) {
        id __unsafe_unretained one = buffer;
        ps_mtl_argenc_handle_buffers(self, &one, &offset, NSMakeRange(index, 1), NO, PT_MTL_SLOT_ARGENC_SET_DBUF, sel);
    }
}

- (void) pm_ps_mtl_argenc_setBuffers:(const id __unsafe_unretained *)buffers
                             offsets:(const NSUInteger *)offsets
                           withRange:(NSRange)range {
    const void *caller = __builtin_return_address(0);
    SEL sel = sel_registerName("setBuffers:offsets:withRange:");
    PS_MTL_CALL_ORIG_VOID_CACHED(PT_MTL_SLOT_ARGENC_SET_DBUFS, self,
                                 void (*)(id, SEL, const id __unsafe_unretained *, const NSUInteger *, NSRange),
                                 sel, buffers, offsets, range);
    if (!ps_is_effective_system_or_playtools_caller(caller)) {
        ps_mtl_argenc_handle_buffers(self, buffers, offsets, range, YES, PT_MTL_SLOT_ARGENC_SET_DBUFS, sel);
    }
}

#define PS_MTL_ARGENC_PIPE_HOOKS(stem, selStem, isComp, slotBase) \
- (void) pm_ps_mtl_argenc_set##stem##PipelineState:(id)pipeline atIndex:(NSUInteger)index { \
    const void *caller = __builtin_return_address(0); \
    SEL sel = sel_registerName("set" selStem "PipelineState:atIndex:"); \
    PS_MTL_CALL_ORIG_VOID_CACHED(slotBase, self, void (*)(id, SEL, id, NSUInteger), sel, pipeline, index); \
    if (!ps_is_effective_system_or_playtools_caller(caller)) { \
        id __unsafe_unretained one = pipeline; \
        ps_mtl_argenc_handle_pipelines(self, &one, NSMakeRange(index, 1), NO, (isComp), (slotBase), sel); \
    } \
} \
- (void) pm_ps_mtl_argenc_set##stem##PipelineStates:(const id __unsafe_unretained *)pipelines withRange:(NSRange)range { \
    const void *caller = __builtin_return_address(0); \
    SEL sel = sel_registerName("set" selStem "PipelineStates:withRange:"); \
    PS_MTL_CALL_ORIG_VOID_CACHED(slotBase##S, self, void (*)(id, SEL, const id __unsafe_unretained *, NSRange), sel, pipelines, range); \
    if (!ps_is_effective_system_or_playtools_caller(caller)) { \
        ps_mtl_argenc_handle_pipelines(self, pipelines, range, YES, (isComp), (slotBase##S), sel); \
    } \
}

PS_MTL_ARGENC_PIPE_HOOKS(Render, "Render", NO, PT_MTL_SLOT_ARGENC_SET_RPIPE)
PS_MTL_ARGENC_PIPE_HOOKS(Compute, "Compute", YES, PT_MTL_SLOT_ARGENC_SET_CPIPE)
#undef PS_MTL_ARGENC_PIPE_HOOKS

typedef void (^ps_mtl_pipe_async_cb)(id pipeline, NSError *error);
typedef void (^ps_mtl_pipe_opts_async_cb)(id pipeline, id reflection, NSError *error);

#define PS_MTL_PIPE_SYNC_HOOK(hookMethodSig, origSelStr, slot, fnType, attachStmt, ...) \
- (id) hookMethodSig NS_RETURNS_RETAINED { \
    BOOL appCaller = !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)); \
    uint64_t compileT0 = appCaller ? pt_telemetry_continuous_ns_now() : 0ULL; \
    id pipe = nil; \
    PS_MTL_CALL_ORIG_INTO_CACHED(pipe, (slot), self, fnType, sel_registerName(origSelStr), __VA_ARGS__); \
    if (appCaller) { \
        pt_mtl_record_compile_since(compileT0); \
        if (pipe != nil && ps_mtl_needs_32f_emulation()) { \
            attachStmt; \
        } \
    } \
    return pipe; \
}

#define PS_MTL_PIPE_ASYNC_NOOPTS_HOOK(hookName, argDecl, argName, origSelStr, slot, isFn, attachStmt) \
- (void) hookName:(argDecl)argName completionHandler:(ps_mtl_pipe_async_cb)completionHandler { \
    BOOL appCaller = !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)); \
    uint64_t compileT0 = appCaller ? pt_telemetry_continuous_ns_now() : 0ULL; \
    ps_mtl_pipe_async_cb effectiveHandler = completionHandler; \
    if (appCaller && completionHandler != nil) { \
        BOOL attach32F = ps_mtl_needs_32f_emulation() && ((argName) != nil) && \
            (!(isFn) || objc_getAssociatedObject((argName), &kPSMTLFunction32FInfoKey) != nil); \
        id dev = self; \
        id descCopy = (!(isFn) && attach32F && [(argName) respondsToSelector:@selector(copy)]) ? [(argName) copy] : nil; \
        ps_mtl_pipe_async_cb origHandler = [completionHandler copy]; \
        effectiveHandler = ^(id pipe, NSError *error) { \
            pt_mtl_record_compile_since(compileT0); \
            if (attach32F && pipe != nil) { \
                attachStmt; \
            } \
            origHandler(pipe, error); \
        }; \
    } \
    PS_MTL_CALL_ORIG_VOID_CACHED((slot), self, void (*)(id, SEL, id, id), sel_registerName(origSelStr), (argName), effectiveHandler); \
}

#define PS_MTL_PIPE_ASYNC_OPTS_HOOK(hookName, argDecl, argName, origSelStr, slot, isFn, attachStmt) \
- (void) hookName:(argDecl)argName options:(NSUInteger)options completionHandler:(ps_mtl_pipe_opts_async_cb)completionHandler { \
    BOOL appCaller = !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)); \
    uint64_t compileT0 = appCaller ? pt_telemetry_continuous_ns_now() : 0ULL; \
    ps_mtl_pipe_opts_async_cb effectiveHandler = completionHandler; \
    if (appCaller && completionHandler != nil) { \
        BOOL attach32F = ps_mtl_needs_32f_emulation() && ((argName) != nil) && \
            (!(isFn) || objc_getAssociatedObject((argName), &kPSMTLFunction32FInfoKey) != nil); \
        id dev = self; \
        id descCopy = (!(isFn) && attach32F && [(argName) respondsToSelector:@selector(copy)]) ? [(argName) copy] : nil; \
        ps_mtl_pipe_opts_async_cb origHandler = [completionHandler copy]; \
        effectiveHandler = ^(id pipe, id refl, NSError *error) { \
            pt_mtl_record_compile_since(compileT0); \
            if (attach32F && pipe != nil) { \
                attachStmt; \
            } \
            origHandler(pipe, refl, error); \
        }; \
    } \
    PS_MTL_CALL_ORIG_VOID_CACHED((slot), self, void (*)(id, SEL, id, NSUInteger, id), sel_registerName(origSelStr), (argName), options, effectiveHandler); \
}

PS_MTL_PIPE_SYNC_HOOK(pm_ps_mtl_newComputePipelineStateWithFunction:(id)function error:(NSError **)error,
                      "newComputePipelineStateWithFunction:error:", PT_MTL_SLOT_NEW_COMP_PIPE_FN,
                      ps_mtl_ret_id_err_fn, ps_mtl_attach_compute_pipeline_32f_info(pipe, self, function, nil, NO, 0U),
                      function, error)
PS_MTL_PIPE_ASYNC_NOOPTS_HOOK(pm_ps_mtl_newComputePipelineStateWithFunction, id, function,
                              "newComputePipelineStateWithFunction:completionHandler:",
                              PT_MTL_SLOT_NEW_COMP_PIPE_FN_ASYNC, YES,
                              ((void)descCopy, ps_mtl_attach_compute_pipeline_32f_info(pipe, dev, function, nil, NO, 0U)))
PS_MTL_PIPE_SYNC_HOOK(pm_ps_mtl_newComputePipelineStateWithFunction:(id)function options:(NSUInteger)options reflection:(id __autoreleasing *)reflection error:(NSError **)error,
                      "newComputePipelineStateWithFunction:options:reflection:error:", PT_MTL_SLOT_NEW_COMP_PIPE_FN_OPTS,
                      ps_mtl_ret_id_opts_refl_err_fn, ps_mtl_attach_compute_pipeline_32f_info(pipe, self, function, nil, YES, options),
                      function, options, reflection, error)
PS_MTL_PIPE_ASYNC_OPTS_HOOK(pm_ps_mtl_newComputePipelineStateWithFunction, id, function,
                            "newComputePipelineStateWithFunction:options:completionHandler:",
                            PT_MTL_SLOT_NEW_COMP_PIPE_FN_OPTS_ASYNC, YES,
                            ((void)descCopy, ps_mtl_attach_compute_pipeline_32f_info(pipe, dev, function, nil, YES, options)))

PS_MTL_PIPE_SYNC_HOOK(pm_ps_mtl_newComputePipelineStateWithDescriptor:(id)descriptor error:(NSError **)error,
                      "newComputePipelineStateWithDescriptor:error:", PT_MTL_SLOT_NEW_COMP_PIPE_DESC,
                      ps_mtl_ret_id_err_fn, ps_mtl_attach_compute_pipeline_32f_info(pipe, self, nil, descriptor, NO, 0U),
                      descriptor, error)
PS_MTL_PIPE_ASYNC_NOOPTS_HOOK(pm_ps_mtl_newComputePipelineStateWithDescriptor, id, descriptor,
                              "newComputePipelineStateWithDescriptor:completionHandler:",
                              PT_MTL_SLOT_NEW_COMP_PIPE_DESC_ASYNC, NO,
                              ps_mtl_attach_compute_pipeline_32f_info(pipe, dev, nil, descCopy ?: descriptor, NO, 0U))
PS_MTL_PIPE_SYNC_HOOK(pm_ps_mtl_newComputePipelineStateWithDescriptor:(id)descriptor options:(NSUInteger)options reflection:(id __autoreleasing *)reflection error:(NSError **)error,
                      "newComputePipelineStateWithDescriptor:options:reflection:error:", PT_MTL_SLOT_NEW_COMP_PIPE_DESC_OPTS,
                      ps_mtl_ret_id_opts_refl_err_fn, ps_mtl_attach_compute_pipeline_32f_info(pipe, self, nil, descriptor, YES, options),
                      descriptor, options, reflection, error)
PS_MTL_PIPE_ASYNC_OPTS_HOOK(pm_ps_mtl_newComputePipelineStateWithDescriptor, id, descriptor,
                            "newComputePipelineStateWithDescriptor:options:completionHandler:",
                            PT_MTL_SLOT_NEW_COMP_PIPE_DESC_OPTS_ASYNC, NO,
                            ps_mtl_attach_compute_pipeline_32f_info(pipe, dev, nil, descCopy ?: descriptor, YES, options))

PS_MTL_PIPE_SYNC_HOOK(pm_ps_mtl_newRenderPipelineStateWithDescriptor:(id)descriptor error:(NSError **)error,
                      "newRenderPipelineStateWithDescriptor:error:", PT_MTL_SLOT_NEW_REND_PIPE_DESC,
                      ps_mtl_ret_id_err_fn, ps_mtl_attach_render_pipeline_32f_info(pipe, self, descriptor, NO, 0U),
                      descriptor, error)
PS_MTL_PIPE_ASYNC_NOOPTS_HOOK(pm_ps_mtl_newRenderPipelineStateWithDescriptor, id, descriptor,
                              "newRenderPipelineStateWithDescriptor:completionHandler:",
                              PT_MTL_SLOT_NEW_REND_PIPE_DESC_ASYNC, NO,
                              ps_mtl_attach_render_pipeline_32f_info(pipe, dev, descCopy ?: descriptor, NO, 0U))
PS_MTL_PIPE_SYNC_HOOK(pm_ps_mtl_newRenderPipelineStateWithDescriptor:(id)descriptor options:(NSUInteger)options reflection:(id __autoreleasing *)reflection error:(NSError **)error,
                      "newRenderPipelineStateWithDescriptor:options:reflection:error:", PT_MTL_SLOT_NEW_REND_PIPE_DESC_OPTS,
                      ps_mtl_ret_id_opts_refl_err_fn, ps_mtl_attach_render_pipeline_32f_info(pipe, self, descriptor, YES, options),
                      descriptor, options, reflection, error)
PS_MTL_PIPE_ASYNC_OPTS_HOOK(pm_ps_mtl_newRenderPipelineStateWithDescriptor, id, descriptor,
                            "newRenderPipelineStateWithDescriptor:options:completionHandler:",
                            PT_MTL_SLOT_NEW_REND_PIPE_DESC_OPTS_ASYNC, NO,
                            ps_mtl_attach_render_pipeline_32f_info(pipe, dev, descCopy ?: descriptor, YES, options))

- (id) pm_ps_mtl_newTextureWithDescriptor:(id)descriptor NS_RETURNS_RETAINED {
    const void *caller = __builtin_return_address(0);
    id tex = nil;
    PS_MTL_CALL_ORIG_INTO_CACHED(tex, PT_MTL_SLOT_NEW_TEXTURE, self, ps_mtl_ret_id_fn,
                                 sel_registerName("newTextureWithDescriptor:"), descriptor);
    if (tex != nil && descriptor != nil && ps_mtl_needs_32f_emulation() &&
        !ps_is_effective_system_or_playtools_caller(caller)) {
        SEL pfSel = sel_registerName("pixelFormat");
        if ([descriptor respondsToSelector:pfSel]) {
            NSUInteger pf = ((NSUInteger (*)(id, SEL))objc_msgSend)(descriptor, pfSel);
            uint8_t kind = ps_mtl_32f_format_kind(pf);
            if (kind != 0U) {
                objc_setAssociatedObject(tex, &kPSMTLTextureIs32FKey, @(kind), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
        }
    }
    return tex;
}

- (id) pm_ps_mtl_newSamplerStateWithDescriptor:(id)descriptor NS_RETURNS_RETAINED {
    const void *caller = __builtin_return_address(0);
    SEL sel = sel_registerName("newSamplerStateWithDescriptor:");
    id sampler = nil;
    PS_MTL_CALL_ORIG_INTO_CACHED(sampler, PT_MTL_SLOT_NEW_SAMPLER, self, ps_mtl_ret_id_fn, sel, descriptor);
    if (sampler != nil && descriptor != nil &&
        ps_mtl_needs_32f_emulation() &&
        !ps_is_effective_system_or_playtools_caller(caller) &&
        [descriptor respondsToSelector:@selector(copy)]) {
        SEL minSel = sel_registerName("minFilter");
        SEL magSel = sel_registerName("magFilter");
        SEL mipSel = sel_registerName("mipFilter");
        SEL anisoSel = sel_registerName("maxAnisotropy");
        SEL cmpSel = sel_registerName("compareFunction");
        NSUInteger minF = [descriptor respondsToSelector:minSel] ? ((NSUInteger (*)(id, SEL))objc_msgSend)(descriptor, minSel) : 0U;
        NSUInteger magF = [descriptor respondsToSelector:magSel] ? ((NSUInteger (*)(id, SEL))objc_msgSend)(descriptor, magSel) : 0U;
        NSUInteger mipF = [descriptor respondsToSelector:mipSel] ? ((NSUInteger (*)(id, SEL))objc_msgSend)(descriptor, mipSel) : 0U;
        NSUInteger maxAniso = [descriptor respondsToSelector:anisoSel] ? ((NSUInteger (*)(id, SEL))objc_msgSend)(descriptor, anisoSel) : 1U;
        NSUInteger cmpFn = [descriptor respondsToSelector:cmpSel] ? ((NSUInteger (*)(id, SEL))objc_msgSend)(descriptor, cmpSel) : 0U;
        if (cmpFn != 0U) {
            objc_setAssociatedObject(sampler, &kPSMTLSamplerCompareKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        if (minF == 1U || magF == 1U || mipF == 2U || maxAniso > 1U) {
            id patchedDesc = [descriptor copy];
            if (patchedDesc != nil) {
                SEL setMinSel = sel_registerName("setMinFilter:");
                SEL setMagSel = sel_registerName("setMagFilter:");
                SEL setMipSel = sel_registerName("setMipFilter:");
                SEL setAnisoSel = sel_registerName("setMaxAnisotropy:");
                if (minF == 1U && [patchedDesc respondsToSelector:setMinSel]) {
                    ((void (*)(id, SEL, NSUInteger))objc_msgSend)(patchedDesc, setMinSel, 0U);
                }
                if (magF == 1U && [patchedDesc respondsToSelector:setMagSel]) {
                    ((void (*)(id, SEL, NSUInteger))objc_msgSend)(patchedDesc, setMagSel, 0U);
                }
                if (mipF == 2U && [patchedDesc respondsToSelector:setMipSel]) {
                    ((void (*)(id, SEL, NSUInteger))objc_msgSend)(patchedDesc, setMipSel, 1U);
                }
                if (maxAniso > 1U && [patchedDesc respondsToSelector:setAnisoSel]) {
                    ((void (*)(id, SEL, NSUInteger))objc_msgSend)(patchedDesc, setAnisoSel, 1U);
                }
                id fallback = nil;
                PS_MTL_CALL_ORIG_INTO_CACHED(fallback, PT_MTL_SLOT_NEW_SAMPLER, self, ps_mtl_ret_id_fn, sel, patchedDesc);
                if (fallback != nil) {
                    if (cmpFn != 0U) {
                        objc_setAssociatedObject(fallback, &kPSMTLSamplerCompareKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    }
                    objc_setAssociatedObject(sampler, &kPSMTLSamplerNearestFallbackKey, fallback,
                                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                }
            }
        }
    }
    return sampler;
}

#define PS_MTL_SWZ_FACTORY_0_HOOK(hookName, retAttr, origFnType, origSelStr, slot, onCreatedStmt) \
- (id) hookName retAttr { \
    id obj = nil; \
    PS_MTL_CALL_ORIG_INTO_CACHED(obj, (slot), self, origFnType, sel_registerName(origSelStr)); \
    if (obj != nil) { \
        onCreatedStmt; \
    } \
    return obj; \
}

#define PS_MTL_SWZ_FACTORY_1_HOOK(hookName, argType, argName, retAttr, origFnType, origSelStr, slot, onCreatedStmt) \
- (id) hookName:(argType)argName retAttr { \
    id obj = nil; \
    PS_MTL_CALL_ORIG_INTO_CACHED(obj, (slot), self, origFnType, sel_registerName(origSelStr), (argName)); \
    if (obj != nil) { \
        onCreatedStmt; \
    } \
    return obj; \
}

PS_MTL_SWZ_FACTORY_0_HOOK(pm_ps_mtl_newCommandQueue, NS_RETURNS_RETAINED, ps_mtl_ret_void_fn,
                          "newCommandQueue", PT_MTL_SLOT_NEW_CMDQUEUE,
                          ps_swizzle_mtl_command_queue_class(object_getClass(obj)))
PS_MTL_SWZ_FACTORY_1_HOOK(pm_ps_mtl_newCommandQueueWithMaxCommandBufferCount, NSUInteger, count, NS_RETURNS_RETAINED, ps_mtl_ret_nsu_fn,
                          "newCommandQueueWithMaxCommandBufferCount:", PT_MTL_SLOT_NEW_CMDQUEUE_CNT,
                          ps_swizzle_mtl_command_queue_class(object_getClass(obj)))

#define PS_MTL_COMPAT_REJECT_ERR_HOOK(hookName, argType, argName, origSelStr, slot, condExpr, domainLit, codeVal, featLit) \
- (id) hookName:(argType)argName error:(NSError **)error NS_RETURNS_RETAINED { \
    if (pt_is_bypass_enabled() && \
        (condExpr) && \
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) { \
        if (error != NULL) { \
            *error = pt_mtl_make_compat13_unsupported_error((domainLit), (codeVal), (featLit)); \
        } \
        return nil; \
    } \
    PS_MTL_RETURN_ORIG((slot), self, ps_mtl_ret_id_err_fn, nil, sel_registerName(origSelStr), (argName), error); \
}

#define PS_MTL_COMPAT_REJECT_NIL_HOOK(hookName, argType, argName, origSelStr, slot, condExpr, origFnType) \
- (id) hookName:(argType)argName NS_RETURNS_RETAINED { \
    if (pt_is_bypass_enabled() && \
        (condExpr) && \
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) { \
        return nil; \
    } \
    PS_MTL_RETURN_ORIG((slot), self, origFnType, nil, sel_registerName(origSelStr), (argName)); \
}

#define PS_MTL_COMPAT_REJECT_0_NIL_HOOK(hookName, origSelStr, slot, condExpr) \
- (id) hookName NS_RETURNS_RETAINED { \
    if (pt_is_bypass_enabled() && \
        (condExpr) && \
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) { \
        return nil; \
    } \
    PS_MTL_RETURN_ORIG((slot), self, ps_mtl_ret_void_fn, nil, sel_registerName(origSelStr)); \
}

#define PS_MTL_COND_COMPAT13_OR_FAM_LT(fam) (pt_is_compat13_7_active() || pt_mtl_effective_max_apple_gpu_family(self) < (fam))
#define PS_MTL_COND_COMPAT_OVERRIDE (pt_get_reported_ios_version_override(NULL) != NULL)

PS_MTL_COMPAT_REJECT_ERR_HOOK(pm_ps_mtl_newDynamicLibrary, id, library,
                              "newDynamicLibrary:error:", PT_MTL_SLOT_NEW_DYNLIB,
                              PS_MTL_COND_COMPAT13_OR_FAM_LT(1006),
                              @"MTLLibraryErrorDomain", 1, @"Dynamic Metal libraries")
PS_MTL_COMPAT_REJECT_ERR_HOOK(pm_ps_mtl_newDynamicLibraryWithURL, NSURL *, url,
                              "newDynamicLibraryWithURL:error:", PT_MTL_SLOT_NEW_DYNLIB_URL,
                              PS_MTL_COND_COMPAT13_OR_FAM_LT(1006),
                              @"MTLLibraryErrorDomain", 1, @"Dynamic Metal libraries")
PS_MTL_COMPAT_REJECT_NIL_HOOK(pm_ps_mtl_newVisibleFunctionTableWithDescriptor, id, descriptor,
                              "newVisibleFunctionTableWithDescriptor:", PT_MTL_SLOT_NEW_VIS_FN_TBL,
                              PS_MTL_COND_COMPAT13_OR_FAM_LT(1006), ps_mtl_ret_id_fn)
PS_MTL_COMPAT_REJECT_ERR_HOOK(pm_ps_mtl_newLibraryWithStitchedDescriptor, id, descriptor,
                              "newLibraryWithStitchedDescriptor:error:", PT_MTL_SLOT_NEW_STITCHED_LIB,
                              pt_is_compat13_7_active(),
                              @"MTLLibraryErrorDomain", 1, @"Stitched Metal libraries")
PS_MTL_COMPAT_REJECT_NIL_HOOK(pm_ps_mtl_newAccelerationStructureWithSize, NSUInteger, size,
                              "newAccelerationStructureWithSize:", PT_MTL_SLOT_NEW_ACCEL_STRUCT_SZ,
                              PS_MTL_COND_COMPAT13_OR_FAM_LT(1007), ps_mtl_ret_nsu_fn)
PS_MTL_COMPAT_REJECT_ERR_HOOK(pm_ps_mtl_newBinaryArchiveWithDescriptor, id, descriptor,
                              "newBinaryArchiveWithDescriptor:error:", PT_MTL_SLOT_NEW_BINARCH,
                              pt_is_compat13_7_active(),
                              @"MTLBinaryArchiveErrorDomain", 1, @"Binary archives")
PS_MTL_COMPAT_REJECT_NIL_HOOK(pm_ps_mtl_newAccelerationStructureWithDescriptor, id, descriptor,
                              "newAccelerationStructureWithDescriptor:", PT_MTL_SLOT_NEW_ACCEL_STRUCT,
                              PS_MTL_COND_COMPAT13_OR_FAM_LT(1007), ps_mtl_ret_id_fn)
PS_MTL_COMPAT_REJECT_ERR_HOOK(pm_ps_mtl_newCounterSampleBufferWithDescriptor, id, descriptor,
                              "newCounterSampleBufferWithDescriptor:error:", PT_MTL_SLOT_NEW_COUNTER_BUF,
                              PS_MTL_COND_COMPAT13_OR_FAM_LT(1005),
                              @"MTLCounterErrorDomain", 1, @"Counter sample buffers")
PS_MTL_COMPAT_REJECT_NIL_HOOK(pm_ps_mtl_newIntersectionFunctionTableWithDescriptor, id, descriptor,
                              "newIntersectionFunctionTableWithDescriptor:", PT_MTL_SLOT_NEW_INTERSECT_TBL,
                              PS_MTL_COND_COMPAT13_OR_FAM_LT(1007), ps_mtl_ret_id_fn)

PS_MTL_COMPAT_REJECT_0_NIL_HOOK(pm_ps_mtl_newCommandAllocator,
                                "newCommandAllocator", PT_MTL_SLOT_MTL4_ALLOC, PS_MTL_COND_COMPAT_OVERRIDE)
PS_MTL_COMPAT_REJECT_ERR_HOOK(pm_ps_mtl_newCommandAllocatorWithDescriptor, id, descriptor,
                              "newCommandAllocatorWithDescriptor:error:", PT_MTL_SLOT_MTL4_ALLOC_DESC,
                              PS_MTL_COND_COMPAT_OVERRIDE, @"NSCocoaErrorDomain", 3328, @"Metal 4")
PS_MTL_COMPAT_REJECT_0_NIL_HOOK(pm_ps_mtl_newMTL4CommandQueue,
                                "newMTL4CommandQueue", PT_MTL_SLOT_MTL4_QUEUE, PS_MTL_COND_COMPAT_OVERRIDE)
PS_MTL_COMPAT_REJECT_ERR_HOOK(pm_ps_mtl_newMTL4CommandQueueWithDescriptor, id, descriptor,
                              "newMTL4CommandQueueWithDescriptor:error:", PT_MTL_SLOT_MTL4_QUEUE_DESC,
                              PS_MTL_COND_COMPAT_OVERRIDE, @"NSCocoaErrorDomain", 3328, @"Metal 4")
PS_MTL_COMPAT_REJECT_0_NIL_HOOK(pm_ps_mtl_newCommandBuffer,
                                "newCommandBuffer", PT_MTL_SLOT_MTL4_CMDBUF, PS_MTL_COND_COMPAT_OVERRIDE)
PS_MTL_COMPAT_REJECT_ERR_HOOK(pm_ps_mtl_newArgumentTableWithDescriptor, id, descriptor,
                              "newArgumentTableWithDescriptor:error:", PT_MTL_SLOT_MTL4_ARGTBL,
                              PS_MTL_COND_COMPAT_OVERRIDE, @"NSCocoaErrorDomain", 3328, @"Metal 4")
PS_MTL_COMPAT_REJECT_ERR_HOOK(pm_ps_mtl_newCompilerWithDescriptor, id, descriptor,
                              "newCompilerWithDescriptor:error:", PT_MTL_SLOT_MTL4_COMP,
                              PS_MTL_COND_COMPAT_OVERRIDE, @"NSCocoaErrorDomain", 3328, @"Metal 4")
PS_MTL_COMPAT_REJECT_ERR_HOOK(pm_ps_mtl_newArchiveWithURL, NSURL *, url,
                              "newArchiveWithURL:error:", PT_MTL_SLOT_MTL4_ARCH,
                              PS_MTL_COND_COMPAT_OVERRIDE, @"NSCocoaErrorDomain", 3328, @"Metal 4")
PS_MTL_COMPAT_REJECT_ERR_HOOK(pm_ps_mtl_newCounterHeapWithDescriptor, id, descriptor,
                              "newCounterHeapWithDescriptor:error:", PT_MTL_SLOT_MTL4_HEAP,
                              PS_MTL_COND_COMPAT_OVERRIDE, @"NSCocoaErrorDomain", 3328, @"Metal 4")
PS_MTL_COMPAT_REJECT_ERR_HOOK(pm_ps_mtl_newTextureViewPoolWithDescriptor, id, descriptor,
                              "newTextureViewPoolWithDescriptor:error:", PT_MTL_SLOT_MTL4_VIEWPOOL,
                              PS_MTL_COND_COMPAT_OVERRIDE, @"NSCocoaErrorDomain", 3328, @"Metal 4")

- (void) pm_ps_mtl_newLibraryWithStitchedDescriptor:(id)descriptor
                                  completionHandler:(void (^)(id _Nullable, NSError * _Nullable))completionHandler {
    if (pt_is_bypass_enabled() &&
        pt_is_compat13_7_active() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        if (completionHandler != nil) {
            completionHandler(nil, pt_mtl_make_compat13_unsupported_error(@"MTLLibraryErrorDomain", 1, @"Stitched Metal libraries"));
        }
        return;
    }
    PS_MTL_CALL_ORIG_VOID(PT_MTL_SLOT_NEW_STITCHED_LIB_ASYNC, self,
                          void (*)(id, SEL, id, void (^)(id _Nullable, NSError * _Nullable)),
                          sel_registerName("newLibraryWithStitchedDescriptor:completionHandler:"),
                          descriptor, completionHandler);
}

PS_MTL_SWZ_FACTORY_0_HOOK(pm_ps_mtl_cq_commandBuffer, , id (*)(id, SEL),
                          "commandBuffer", PT_MTL_SLOT_CQ_CMDBUF,
                          ps_swizzle_mtl_command_buffer_class(object_getClass(obj)))
PS_MTL_SWZ_FACTORY_0_HOOK(pm_ps_mtl_cq_commandBufferWithUnretainedReferences, , id (*)(id, SEL),
                          "commandBufferWithUnretainedReferences", PT_MTL_SLOT_CQ_CMDBUF_UNRET,
                          ps_swizzle_mtl_command_buffer_class(object_getClass(obj)))
PS_MTL_SWZ_FACTORY_0_HOOK(pm_ps_mtl_cb_computeCommandEncoder, , id (*)(id, SEL),
                          "computeCommandEncoder", PT_MTL_SLOT_CB_COMP_ENC,
                          ps_swizzle_mtl_compute_encoder_class(object_getClass(obj)))
PS_MTL_SWZ_FACTORY_1_HOOK(pm_ps_mtl_cb_computeCommandEncoderWithDescriptor, id, descriptor, , id (*)(id, SEL, id),
                          "computeCommandEncoderWithDescriptor:", PT_MTL_SLOT_CB_COMP_ENC_DESC,
                          ps_swizzle_mtl_compute_encoder_class(object_getClass(obj)))
PS_MTL_SWZ_FACTORY_1_HOOK(pm_ps_mtl_cb_computeCommandEncoderWithDispatchType, NSUInteger, dispatchType, , id (*)(id, SEL, NSUInteger),
                          "computeCommandEncoderWithDispatchType:", PT_MTL_SLOT_CB_COMP_ENC_DISP,
                          ps_swizzle_mtl_compute_encoder_class(object_getClass(obj)))
PS_MTL_SWZ_FACTORY_1_HOOK(pm_ps_mtl_cb_renderCommandEncoderWithDescriptor, id, descriptor, , id (*)(id, SEL, id),
                          "renderCommandEncoderWithDescriptor:", PT_MTL_SLOT_CB_REND_ENC,
                          ps_swizzle_mtl_render_encoder_class(object_getClass(obj)))

static uint32_t pt_mtl_cmdbuf_elapsed_us(id cb, SEL startSel, SEL endSel) {
    if (![cb respondsToSelector:startSel] || ![cb respondsToSelector:endSel]) {
        return 0U;
    }
    CFTimeInterval s = ((CFTimeInterval (*)(id, SEL))objc_msgSend)(cb, startSel);
    CFTimeInterval e = ((CFTimeInterval (*)(id, SEL))objc_msgSend)(cb, endSel);
    if (e > s && s > 0.0) {
        double dus = (e - s) * 1e6;
        if (dus > 0.0 && dus < 1e7) {
            return (uint32_t)dus;
        }
    }
    return 0U;
}

static void pt_mtl_record_present(id cmdBuf, id drawable) {
    uint64_t now_ns = pt_telemetry_continuous_ns_now();
    uint32_t dw = 0U, dh = 0U, lw = 0U, lh = 0U;
    float scale = 1.0f;
    if (drawable != nil && [drawable respondsToSelector:@selector(texture)]) {
        id tex = ((id (*)(id, SEL))objc_msgSend)(drawable, sel_registerName("texture"));
        if (tex != nil && [tex respondsToSelector:@selector(width)] && [tex respondsToSelector:@selector(height)]) {
            dw = (uint32_t)((NSUInteger (*)(id, SEL))objc_msgSend)(tex, sel_registerName("width"));
            dh = (uint32_t)((NSUInteger (*)(id, SEL))objc_msgSend)(tex, sel_registerName("height"));
        }
    }
    if (drawable != nil && [drawable respondsToSelector:@selector(layer)]) {
        id layer = ((id (*)(id, SEL))objc_msgSend)(drawable, sel_registerName("layer"));
        if (layer != nil && [layer isKindOfClass:[CALayer class]]) {
            CALayer *ca = (CALayer *)layer;
            CGFloat cscale = ca.contentsScale;
            if (cscale > 0.0) {
                scale = (float)cscale;
            }
            CGSize sz = ca.bounds.size;
            if (sz.width > 0.0 && sz.height > 0.0) {
                lw = (uint32_t)llround(sz.width);
                lh = (uint32_t)llround(sz.height);
            }
        }
    }
    pt_telemetry_record_frame_present(now_ns, dw, dh, scale, lw, lh);
    static _Atomic uint32_t s_gpu_sample_counter = 0U;
    uint32_t sample_idx = atomic_fetch_add_explicit(&s_gpu_sample_counter, 1U, memory_order_relaxed);
    if ((sample_idx & 3U) == 0U &&
        cmdBuf != nil &&
        [cmdBuf respondsToSelector:@selector(status)] &&
        ((NSUInteger (*)(id, SEL))objc_msgSend)(cmdBuf, sel_registerName("status")) < 2U &&
        [cmdBuf respondsToSelector:@selector(addCompletedHandler:)]) {
        typedef void (^PTMTLCompletedBlock)(id);
        PTMTLCompletedBlock blk = ^(id cb) {
            if (cb == nil) {
                return;
            }
            uint32_t gpu_us = pt_mtl_cmdbuf_elapsed_us(cb, @selector(GPUStartTime), @selector(GPUEndTime));
            uint32_t kernel_us = pt_mtl_cmdbuf_elapsed_us(cb, @selector(kernelStartTime), @selector(kernelEndTime));
            if (gpu_us > 0U || kernel_us > 0U) {
                pt_telemetry_record_gpu_pass_us(gpu_us, kernel_us);
            }
        };
        ((void (*)(id, SEL, id))objc_msgSend)(cmdBuf, sel_registerName("addCompletedHandler:"), blk);
    }
}

- (void) pm_ps_mtl_cb_presentDrawable:(id)drawable {
    pt_mtl_record_present(self, drawable);
    PS_MTL_CALL_ORIG_VOID_CACHED(PT_MTL_SLOT_CB_PRESENT, self, void (*)(id, SEL, id),
                                 sel_registerName("presentDrawable:"), drawable);
}

- (void) pm_ps_mtl_cb_presentDrawable:(id)drawable atTime:(CFTimeInterval)presentationTime {
    pt_mtl_record_present(self, drawable);
    PS_MTL_CALL_ORIG_VOID_CACHED(PT_MTL_SLOT_CB_PRESENT_AT, self, void (*)(id, SEL, id, CFTimeInterval),
                                 sel_registerName("presentDrawable:atTime:"), drawable, presentationTime);
}

- (void) pm_ps_mtl_cb_presentDrawable:(id)drawable afterMinimumDuration:(CFTimeInterval)duration {
    pt_mtl_record_present(self, drawable);
    PS_MTL_CALL_ORIG_VOID_CACHED(PT_MTL_SLOT_CB_PRESENT_AFTER, self, void (*)(id, SEL, id, CFTimeInterval),
                                 sel_registerName("presentDrawable:afterMinimumDuration:"), drawable, duration);
}

static id ps_mtl_encoder_resolve_pipeline(id encoder, PSMTLEncoderStage stage, id pipeline) {
    if (pipeline != nil && ps_mtl_needs_32f_emulation()) {
        PSMTLPipeline32FInfo *pinfo = objc_getAssociatedObject(pipeline, &kPSMTLPipeline32FInfoKey);
        PSMTLEncoderBindingState *state = ps_mtl_encoder_state(encoder, (pinfo != nil));
        if (state != nil) {
            BOOL has32F = NO;
            os_unfair_lock_lock(&state->_lock);
            state->_currentPipeline = pipeline;
            has32F = ps_mtl_pipeline_needs_32f(state, stage);
            os_unfair_lock_unlock(&state->_lock);
            if (has32F && pinfo != nil) {
                return [pinfo nearestPipeline] ?: pipeline;
            }
        }
    }
    return pipeline;
}

static const id __unsafe_unretained *ps_mtl_encoder_rewrite_samplers(
    id encoder,
    PSMTLEncoderStage stage,
    const id __unsafe_unretained *samplers,
    const float *lodMinClamps,
    const float *lodMaxClamps,
    BOOL hasLod,
    NSRange range,
    id __unsafe_unretained *stackBuf) {
    if (samplers == NULL || range.length == 0 || range.length > 256) {
        return samplers;
    }
    BOOL changed = NO;
    for (NSUInteger i = 0; i < range.length; i++) {
        id origS = samplers[i];
        float minL = (hasLod && lodMinClamps != NULL) ? lodMinClamps[i] : 0.0f;
        float maxL = (hasLod && lodMaxClamps != NULL) ? lodMaxClamps[i] : 0.0f;
        id effS = ps_mtl_encoder_record_sampler(encoder, stage, origS, hasLod, minL, maxL, range.location + i);
        stackBuf[i] = effS;
        if (effS != origS) {
            changed = YES;
        }
    }
    return changed ? stackBuf : samplers;
}

static const id __unsafe_unretained *ps_mtl_encoder_rewrite_buffers(
    id encoder,
    PSMTLEncoderStage stage,
    const id __unsafe_unretained *buffers,
    const NSUInteger *offsets,
    NSRange range,
    id __unsafe_unretained *stackBuf) {
    if (buffers == NULL || range.length == 0 || range.length > 256) {
        return buffers;
    }
    BOOL changed = NO;
    for (NSUInteger i = 0; i < range.length; i++) {
        id origB = buffers[i];
        NSUInteger off = (offsets != NULL) ? offsets[i] : 0U;
        id effB = ps_mtl_encoder_record_buffer(encoder, stage, origB, off, range.location + i);
        stackBuf[i] = effB;
        if (effB != origB) {
            changed = YES;
        }
    }
    return changed ? stackBuf : buffers;
}

#define PS_MTL_ENCODER_SET_PIPE_HOOK(hookName, origSelStr, stageEnum, slot) \
- (void) hookName:(id)pipeline { \
    id effPipeline = ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)) \
        ? pipeline \
        : ps_mtl_encoder_resolve_pipeline(self, (stageEnum), pipeline); \
    PS_MTL_CALL_ORIG_VOID_CACHED((slot), self, void (*)(id, SEL, id), sel_registerName(origSelStr), effPipeline); \
}

PS_MTL_ENCODER_SET_PIPE_HOOK(pm_ps_mtl_cenc_setComputePipelineState, "setComputePipelineState:", PSMTLEncoderStageCompute, PT_MTL_SLOT_CENC_SET_PIPE)
PS_MTL_ENCODER_SET_PIPE_HOOK(pm_ps_mtl_renc_setRenderPipelineState, "setRenderPipelineState:", PSMTLEncoderStageFragment, PT_MTL_SLOT_RENC_SET_PIPE)

#define PS_MTL_DEFINE_ENCODER_STAGE_HOOKS(methodPrefix, selStageStr, stageEnum, slotPrefix) \
- (void) methodPrefix##Texture:(id)texture atIndex:(NSUInteger)index { \
    const void *caller = __builtin_return_address(0); \
    PS_MTL_CALL_ORIG_VOID_CACHED(slotPrefix##TEX, self, void (*)(id, SEL, id, NSUInteger), \
                                 sel_registerName("set" selStageStr "Texture:atIndex:"), texture, index); \
    if (!ps_is_effective_system_or_playtools_caller(caller)) { \
        id __unsafe_unretained singleTex = texture; \
        ps_mtl_encoder_record_textures(self, (stageEnum), &singleTex, NSMakeRange(index, 1)); \
    } \
} \
- (void) methodPrefix##Textures:(const id __unsafe_unretained *)textures withRange:(NSRange)range { \
    const void *caller = __builtin_return_address(0); \
    PS_MTL_CALL_ORIG_VOID_CACHED(slotPrefix##TEXS, self, void (*)(id, SEL, const id __unsafe_unretained *, NSRange), \
                                 sel_registerName("set" selStageStr "Textures:withRange:"), textures, range); \
    if (!ps_is_effective_system_or_playtools_caller(caller) && range.length > 0) { \
        ps_mtl_encoder_record_textures(self, (stageEnum), textures, range); \
    } \
} \
- (void) methodPrefix##SamplerState:(id)sampler atIndex:(NSUInteger)index { \
    id effSampler = ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)) \
        ? sampler \
        : ps_mtl_encoder_record_sampler(self, (stageEnum), sampler, NO, 0.0f, 0.0f, index); \
    PS_MTL_CALL_ORIG_VOID_CACHED(slotPrefix##SAMP, self, void (*)(id, SEL, id, NSUInteger), \
                                 sel_registerName("set" selStageStr "SamplerState:atIndex:"), effSampler, index); \
} \
- (void) methodPrefix##SamplerState:(id)sampler \
                        lodMinClamp:(float)lodMinClamp \
                        lodMaxClamp:(float)lodMaxClamp \
                            atIndex:(NSUInteger)index { \
    id effSampler = ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)) \
        ? sampler \
        : ps_mtl_encoder_record_sampler(self, (stageEnum), sampler, YES, lodMinClamp, lodMaxClamp, index); \
    PS_MTL_CALL_ORIG_VOID_CACHED(slotPrefix##SAMP_LOD, self, void (*)(id, SEL, id, float, float, NSUInteger), \
                                 sel_registerName("set" selStageStr "SamplerState:lodMinClamp:lodMaxClamp:atIndex:"), \
                                 effSampler, lodMinClamp, lodMaxClamp, index); \
} \
- (void) methodPrefix##SamplerStates:(const id __unsafe_unretained *)samplers withRange:(NSRange)range { \
    id __unsafe_unretained stackBuf[256]; \
    const id __unsafe_unretained *effSamplers = ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)) \
        ? samplers \
        : ps_mtl_encoder_rewrite_samplers(self, (stageEnum), samplers, NULL, NULL, NO, range, stackBuf); \
    PS_MTL_CALL_ORIG_VOID_CACHED(slotPrefix##SAMPS, self, void (*)(id, SEL, const id __unsafe_unretained *, NSRange), \
                                 sel_registerName("set" selStageStr "SamplerStates:withRange:"), effSamplers, range); \
} \
- (void) methodPrefix##SamplerStates:(const id __unsafe_unretained *)samplers \
                       lodMinClamps:(const float *)lodMinClamps \
                       lodMaxClamps:(const float *)lodMaxClamps \
                          withRange:(NSRange)range { \
    id __unsafe_unretained stackBuf[256]; \
    const id __unsafe_unretained *effSamplers = ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)) \
        ? samplers \
        : ps_mtl_encoder_rewrite_samplers(self, (stageEnum), samplers, lodMinClamps, lodMaxClamps, YES, range, stackBuf); \
    PS_MTL_CALL_ORIG_VOID_CACHED(slotPrefix##SAMPS_LOD, self, \
                                 void (*)(id, SEL, const id __unsafe_unretained *, const float *, const float *, NSRange), \
                                 sel_registerName("set" selStageStr "SamplerStates:lodMinClamps:lodMaxClamps:withRange:"), \
                                 effSamplers, lodMinClamps, lodMaxClamps, range); \
} \
- (void) methodPrefix##Buffer:(id)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index { \
    id effBuffer = ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)) \
        ? buffer \
        : ps_mtl_encoder_record_buffer(self, (stageEnum), buffer, offset, index); \
    PS_MTL_CALL_ORIG_VOID_CACHED(slotPrefix##BUF, self, void (*)(id, SEL, id, NSUInteger, NSUInteger), \
                                 sel_registerName("set" selStageStr "Buffer:offset:atIndex:"), effBuffer, offset, index); \
} \
- (void) methodPrefix##Buffers:(const id __unsafe_unretained *)buffers \
                      offsets:(const NSUInteger *)offsets \
                    withRange:(NSRange)range { \
    id __unsafe_unretained stackBuf[256]; \
    const id __unsafe_unretained *effBuffers = ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)) \
        ? buffers \
        : ps_mtl_encoder_rewrite_buffers(self, (stageEnum), buffers, offsets, range, stackBuf); \
    PS_MTL_CALL_ORIG_VOID_CACHED(slotPrefix##BUFS, self, \
                                 void (*)(id, SEL, const id __unsafe_unretained *, const NSUInteger *, NSRange), \
                                 sel_registerName("set" selStageStr "Buffers:offsets:withRange:"), \
                                 effBuffers, offsets, range); \
} \
- (void) methodPrefix##BufferOffset:(NSUInteger)offset atIndex:(NSUInteger)index { \
    if (!ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) { \
        ps_mtl_encoder_record_buffer_offset(self, (stageEnum), offset, index); \
    } \
    PS_MTL_CALL_ORIG_VOID_CACHED(slotPrefix##BUF_OFF, self, void (*)(id, SEL, NSUInteger, NSUInteger), \
                                 sel_registerName("set" selStageStr "BufferOffset:atIndex:"), offset, index); \
} \
- (void) methodPrefix##Bytes:(const void *)bytes length:(NSUInteger)length atIndex:(NSUInteger)index { \
    if (!ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) { \
        ps_mtl_encoder_record_buffer(self, (stageEnum), nil, 0U, index); \
    } \
    PS_MTL_CALL_ORIG_VOID_CACHED(slotPrefix##BYTES, self, void (*)(id, SEL, const void *, NSUInteger, NSUInteger), \
                                 sel_registerName("set" selStageStr "Bytes:length:atIndex:"), bytes, length, index); \
}

PS_MTL_DEFINE_ENCODER_STAGE_HOOKS(pm_ps_mtl_cenc_set, "", PSMTLEncoderStageCompute, PT_MTL_SLOT_CENC_SET_)
PS_MTL_DEFINE_ENCODER_STAGE_HOOKS(pm_ps_mtl_renc_setFragment, "Fragment", PSMTLEncoderStageFragment, PT_MTL_SLOT_RENC_SET_F)
PS_MTL_DEFINE_ENCODER_STAGE_HOOKS(pm_ps_mtl_renc_setVertex, "Vertex", PSMTLEncoderStageVertex, PT_MTL_SLOT_RENC_SET_V)

- (void) pm_ps_mtl_opts_setLanguageVersion:(NSUInteger)ver {
    if (!ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        objc_setAssociatedObject(self, &kPSMTLCompileOptionsExplicitLangVerKey, @(ver),
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    PS_MTL_CALL_ORIG_VOID(PT_MTL_SLOT_OPTS_SET_LANGVER, self, void (*)(id, SEL, NSUInteger),
                          sel_registerName("setLanguageVersion:"), ver);
}

- (NSUInteger) pm_ps_mtl_opts_languageVersion {
    NSUInteger maxLangVer = pt_mtl_compat_max_language_version();
    if (pt_is_bypass_enabled() &&
        maxLangVer != 0U &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)) &&
        objc_getAssociatedObject(self, &kPSMTLCompileOptionsExplicitLangVerKey) == nil) {
        return maxLangVer;
    }
    PS_MTL_RETURN_ORIG(PT_MTL_SLOT_OPTS_LANGVER, self, NSUInteger (*)(id, SEL), ((2U << 16) | 2U),
                       sel_registerName("languageVersion"));
}

- (id) pm_ps_mtl_opts_copyWithZone:(NSZone *)zone NS_RETURNS_RETAINED {
    id copied = nil;
    PS_MTL_CALL_ORIG_INTO(copied, PT_MTL_SLOT_OPTS_COPY_ZONE, self, ps_mtl_ret_zone_fn,
                          sel_registerName("copyWithZone:"), zone);
    if (copied != nil) {
        id explicitVer = objc_getAssociatedObject(self, &kPSMTLCompileOptionsExplicitLangVerKey);
        if (explicitVer != nil) {
            objc_setAssociatedObject(copied, &kPSMTLCompileOptionsExplicitLangVerKey, explicitVer,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    }
    return copied;
}

@end

static _Atomic bool s_mtl_compile_options_done = false;
static _Atomic bool s_mtl_device_hooks_done = false;

enum {
    PS_MTL_SWZ_PLAIN = 0,
    PS_MTL_SWZ_CACHED = 1 << 0,
    PS_MTL_SWZ_AVOID_NSOBJECT = 1 << 1
};

typedef struct {
    pt_mtl_slot_t slot;
    const char *origSel;
    const char *hookSel;
    uint8_t flags;
} ps_mtl_swz_spec_t;

#define PS_MTL_SWZ(slot, orig, hook) { (slot), (orig), (hook), PS_MTL_SWZ_PLAIN }
#define PS_MTL_SWZ_C(slot, orig, hook) { (slot), (orig), (hook), PS_MTL_SWZ_CACHED }
#define PS_MTL_SWZ_PM(slot, selStr) { (slot), selStr, "pm_ps_mtl_" selStr, PS_MTL_SWZ_PLAIN }
#define PS_MTL_SWZ_PM_C(slot, selStr) { (slot), selStr, "pm_ps_mtl_" selStr, PS_MTL_SWZ_CACHED }

static void ps_swizzle_mtl_device_sel_avoiding_nsobject(CFMutableDictionaryRef *dictPtr,
                                                        Class cls,
                                                        SEL origSel,
                                                        SEL hookSel);

static void ps_mtl_install_swz_specs(Class cls, const ps_mtl_swz_spec_t *specs, size_t count) {
    if (cls == Nil || specs == NULL) {
        return;
    }
    for (size_t i = 0; i < count; i++) {
        const ps_mtl_swz_spec_t *sp = &specs[i];
        SEL origSel = sel_registerName(sp->origSel);
        SEL hookSel = sel_registerName(sp->hookSel);
        CFMutableDictionaryRef *dictPtr = &s_mtl_slots[sp->slot].dict;
        if (sp->flags & PS_MTL_SWZ_AVOID_NSOBJECT) {
            ps_swizzle_mtl_device_sel_avoiding_nsobject(dictPtr, cls, origSel, hookSel);
        } else if (sp->flags & PS_MTL_SWZ_CACHED) {
            ps_swizzle_class_sel_storing_imp_cached(
                &s_mtl_swizzle_lock, dictPtr, &s_mtl_slots[sp->slot].cache, cls, origSel, hookSel);
        } else {
            ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, dictPtr, cls, origSel, hookSel);
        }
    }
}

static void ps_swizzle_mtl_compile_options_if_loaded(void) {
    if (atomic_load_explicit(&s_mtl_compile_options_done, memory_order_acquire)) {
        return;
    }
    Class optsCls = objc_getClass("MTLCompileOptions");
    if (optsCls == Nil) {
        return;
    }
    static dispatch_once_t optsOnce;
    dispatch_once(&optsOnce, ^{
        id sample = [optsCls new];
        Class targetCls = (sample != nil) ? object_getClass(sample) : optsCls;
        static const ps_mtl_swz_spec_t kOptsSpecs[] = {
            PS_MTL_SWZ(PT_MTL_SLOT_OPTS_LANGVER, "languageVersion", "pm_ps_mtl_opts_languageVersion"),
            PS_MTL_SWZ(PT_MTL_SLOT_OPTS_SET_LANGVER, "setLanguageVersion:", "pm_ps_mtl_opts_setLanguageVersion:"),
            PS_MTL_SWZ(PT_MTL_SLOT_OPTS_COPY_ZONE, "copyWithZone:", "pm_ps_mtl_opts_copyWithZone:"),
        };
        ps_mtl_install_swz_specs(targetCls, kOptsSpecs, PS_ARRAY_COUNT(kOptsSpecs));
        atomic_store_explicit(&s_mtl_compile_options_done, true, memory_order_release);
    });
}

static void ps_swizzle_mtl_arch_class(Class archCls) {
    if (pt_mtl_class_already_swizzled(archCls)) {
        return;
    }
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_slots[PT_MTL_SLOT_ARCH_NAME].dict, archCls,
                                     @selector(name), @selector(pm_ps_mtl_arch_name));
}

static void ps_swizzle_mtl_device_sel_avoiding_nsobject(CFMutableDictionaryRef *dictPtr,
                                                        Class cls,
                                                        SEL origSel,
                                                        SEL hookSel) {
    if (cls == Nil || origSel == NULL || hookSel == NULL) {
        return;
    }
    Class nsObjCls = [NSObject class];
    BOOL definedBelowNSObject = NO;
    for (Class c = cls; c != Nil && c != nsObjCls; c = class_getSuperclass(c)) {
        if (ps_class_defines_instance_method(c, origSel)) {
            definedBelowNSObject = YES;
            break;
        }
    }
    if (definedBelowNSObject) {
        ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, dictPtr, cls, origSel, hookSel);
        return;
    }
    // Method is inherited from NSObject; add wrapper directly on cls so NSObject itself is untouched
    Method origMethod = class_getInstanceMethod(cls, origSel);
    Method hookMethod = class_getInstanceMethod([PSSwizzleHooks class], hookSel);
    if (origMethod == NULL || hookMethod == NULL) {
        return;
    }
    IMP origIMP = method_getImplementation(origMethod);
    IMP hookIMP = method_getImplementation(hookMethod);
    if (origIMP == NULL || hookIMP == NULL || origIMP == hookIMP) {
        return;
    }
    BOOL added = NO;
    os_unfair_lock_lock(&s_mtl_swizzle_lock);
    if (*dictPtr == NULL) {
        *dictPtr = CFDictionaryCreateMutable(kCFAllocatorDefault, 0, NULL, NULL);
    }
    if (*dictPtr != NULL && !CFDictionaryContainsKey(*dictPtr, (__bridge const void *)cls)) {
        CFDictionarySetValue(*dictPtr, (__bridge const void *)cls, (const void *)origIMP);
        added = class_addMethod(cls, origSel, hookIMP, method_getTypeEncoding(origMethod));
    }
    os_unfair_lock_unlock(&s_mtl_swizzle_lock);
    if (added) {
        pt_register_swizzled_imp((const void *)hookIMP, (const void *)origIMP);
    }
}

static void ps_swizzle_mtl_device_class(Class cls) {
    if (pt_mtl_class_already_swizzled(cls)) {
        return;
    }
    static const ps_mtl_swz_spec_t kDevSpecs[] = {
        PS_MTL_SWZ(PT_MTL_SLOT_NAME, "name", "pm_mtl_device_name"),
        { PT_MTL_SLOT_DESCRIPTION, "description", "pm_ps_mtl_description", PS_MTL_SWZ_AVOID_NSOBJECT },
        { PT_MTL_SLOT_DEBUG_DESCRIPTION, "debugDescription", "pm_ps_mtl_debugDescription", PS_MTL_SWZ_AVOID_NSOBJECT },
        PS_MTL_SWZ_PM(PT_MTL_SLOT_FORMATTED_DESCRIPTION, "formattedDescription:"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_WORKING_SET, "recommendedMaxWorkingSetSize"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_MAX_BUF, "maxBufferLength"),
        PS_MTL_SWZ_PM_C(PT_MTL_SLOT_SUPPORTS_FAMILY, "supportsFamily:"),
        PS_MTL_SWZ_PM_C(PT_MTL_SLOT_SUPPORTS_FSET, "supportsFeatureSet:"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_SUPPORTS_BC, "supportsBCTextureCompression"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_SUPPORTS_32F, "supports32BitFloatFiltering"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_SUPPORTS_32BIT_MSAA, "supports32BitMSAA"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_ARG_BUFFERS, "argumentBuffersSupport"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_RW_TEX, "readWriteTextureSupport"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_IS_LOW_POWER, "isLowPower"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_IS_HEADLESS, "isHeadless"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_IS_REMOVABLE, "isRemovable"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_LOCATION, "location"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_LOCATION_NUMBER, "locationNumber"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_PEER_GROUP_ID, "peerGroupID"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_PEER_INDEX, "peerIndex"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_PEER_COUNT, "peerCount"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_REGISTRY_ID, "registryID"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_SUPPORTS_RT, "supportsRaytracing"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_SUPPORTS_RT_RENDER, "supportsRaytracingFromRender"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_SUPPORTS_MOTION_BLUR, "supportsPrimitiveMotionBlur"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_SUPPORTS_FN_PTR, "supportsFunctionPointers"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_SUPPORTS_FN_PTR_RENDER, "supportsFunctionPointersFromRender"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_SUPPORTS_DYN_LIB, "supportsDynamicLibraries"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_SUPPORTS_RENDER_DYN_LIB, "supportsRenderDynamicLibraries"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_SUPPORTS_PULL_INTERP, "supportsPullModelInterpolation"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_SUPPORTS_BARYCENTRIC, "supportsShaderBarycentricCoordinates"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_ARE_BARYCENTRIC, "areBarycentricCoordsSupported"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_SUPPORTS_QUERY_LOD, "supportsQueryTextureLOD"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_SUPPORTS_COUNTER_SAMPLING, "supportsCounterSampling:"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_COUNTER_SETS, "counterSets"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_SPARSE_TILE_SIZE, "sparseTileSizeInBytes"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_SPARSE_TILE_TEX, "sparseTileSizeWithTextureType:pixelFormat:sampleCount:"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_SPARSE_TILE_PAGE_BYTES, "sparseTileSizeInBytesForSparsePageSize:"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_SPARSE_TILE_TEX_PAGE, "sparseTileSizeWithTextureType:pixelFormat:sampleCount:sparsePageSize:"),
        PS_MTL_SWZ(PT_MTL_SLOT_RASTER_ORDER_GROUPS, "areRasterOrderGroupsSupported", "pm_ps_mtl_rasterOrderGroupsSupported"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_MAX_THREADS_TG, "maxThreadsPerThreadgroup"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_MAX_TG_MEM, "maxThreadgroupMemoryLength"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_ARCHITECTURE, "architecture"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_NEW_LIB_SYNC, "newLibraryWithSource:options:error:"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_NEW_LIB_ASYNC, "newLibraryWithSource:options:completionHandler:"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_NEW_LIB_DATA, "newLibraryWithData:error:"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_NEW_LIB_URL, "newLibraryWithURL:error:"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_NEW_LIB_FILE, "newLibraryWithFile:error:"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_NEW_DEFAULT_LIB, "newDefaultLibrary"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_NEW_DEFAULT_LIB_BUNDLE, "newDefaultLibraryWithBundle:error:"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_DEV_NEW_ARG_ENC_ARGS, "newArgumentEncoderWithArguments:"),
        PS_MTL_SWZ_PM_C(PT_MTL_SLOT_NEW_COMP_PIPE_FN, "newComputePipelineStateWithFunction:error:"),
        PS_MTL_SWZ_PM_C(PT_MTL_SLOT_NEW_COMP_PIPE_FN_ASYNC, "newComputePipelineStateWithFunction:completionHandler:"),
        PS_MTL_SWZ_PM_C(PT_MTL_SLOT_NEW_COMP_PIPE_FN_OPTS, "newComputePipelineStateWithFunction:options:reflection:error:"),
        PS_MTL_SWZ_PM_C(PT_MTL_SLOT_NEW_COMP_PIPE_FN_OPTS_ASYNC, "newComputePipelineStateWithFunction:options:completionHandler:"),
        PS_MTL_SWZ_PM_C(PT_MTL_SLOT_NEW_COMP_PIPE_DESC, "newComputePipelineStateWithDescriptor:error:"),
        PS_MTL_SWZ_PM_C(PT_MTL_SLOT_NEW_COMP_PIPE_DESC_ASYNC, "newComputePipelineStateWithDescriptor:completionHandler:"),
        PS_MTL_SWZ_PM_C(PT_MTL_SLOT_NEW_COMP_PIPE_DESC_OPTS, "newComputePipelineStateWithDescriptor:options:reflection:error:"),
        PS_MTL_SWZ_PM_C(PT_MTL_SLOT_NEW_COMP_PIPE_DESC_OPTS_ASYNC, "newComputePipelineStateWithDescriptor:options:completionHandler:"),
        PS_MTL_SWZ_PM_C(PT_MTL_SLOT_NEW_REND_PIPE_DESC, "newRenderPipelineStateWithDescriptor:error:"),
        PS_MTL_SWZ_PM_C(PT_MTL_SLOT_NEW_REND_PIPE_DESC_ASYNC, "newRenderPipelineStateWithDescriptor:completionHandler:"),
        PS_MTL_SWZ_PM_C(PT_MTL_SLOT_NEW_REND_PIPE_DESC_OPTS, "newRenderPipelineStateWithDescriptor:options:reflection:error:"),
        PS_MTL_SWZ_PM_C(PT_MTL_SLOT_NEW_REND_PIPE_DESC_OPTS_ASYNC, "newRenderPipelineStateWithDescriptor:options:completionHandler:"),
        PS_MTL_SWZ_PM_C(PT_MTL_SLOT_NEW_TEXTURE, "newTextureWithDescriptor:"),
        PS_MTL_SWZ_PM_C(PT_MTL_SLOT_NEW_SAMPLER, "newSamplerStateWithDescriptor:"),
        PS_MTL_SWZ_PM_C(PT_MTL_SLOT_NEW_CMDQUEUE, "newCommandQueue"),
        PS_MTL_SWZ_PM_C(PT_MTL_SLOT_NEW_CMDQUEUE_CNT, "newCommandQueueWithMaxCommandBufferCount:"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_NEW_DYNLIB, "newDynamicLibrary:error:"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_NEW_DYNLIB_URL, "newDynamicLibraryWithURL:error:"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_NEW_VIS_FN_TBL, "newVisibleFunctionTableWithDescriptor:"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_NEW_STITCHED_LIB, "newLibraryWithStitchedDescriptor:error:"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_NEW_STITCHED_LIB_ASYNC, "newLibraryWithStitchedDescriptor:completionHandler:"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_NEW_ACCEL_STRUCT_SZ, "newAccelerationStructureWithSize:"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_NEW_BINARCH, "newBinaryArchiveWithDescriptor:error:"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_NEW_ACCEL_STRUCT, "newAccelerationStructureWithDescriptor:"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_NEW_COUNTER_BUF, "newCounterSampleBufferWithDescriptor:error:"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_NEW_INTERSECT_TBL, "newIntersectionFunctionTableWithDescriptor:"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_MTL4_ALLOC, "newCommandAllocator"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_MTL4_ALLOC_DESC, "newCommandAllocatorWithDescriptor:error:"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_MTL4_QUEUE, "newMTL4CommandQueue"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_MTL4_QUEUE_DESC, "newMTL4CommandQueueWithDescriptor:error:"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_MTL4_CMDBUF, "newCommandBuffer"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_MTL4_ARGTBL, "newArgumentTableWithDescriptor:error:"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_MTL4_COMP, "newCompilerWithDescriptor:error:"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_MTL4_ARCH, "newArchiveWithURL:error:"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_MTL4_HEAP, "newCounterHeapWithDescriptor:error:"),
        PS_MTL_SWZ_PM(PT_MTL_SLOT_MTL4_VIEWPOOL, "newTextureViewPoolWithDescriptor:error:"),
    };
    ps_mtl_install_swz_specs(cls, kDevSpecs, PS_ARRAY_COUNT(kDevSpecs));
}

static void ps_swizzle_mtl_library_class(Class cls) {
    if (!ps_mtl_needs_32f_emulation() || pt_mtl_class_already_swizzled(cls)) {
        return;
    }
    static const ps_mtl_swz_spec_t kLibSpecs[] = {
        PS_MTL_SWZ(PT_MTL_SLOT_LIB_NEW_FN, "newFunctionWithName:", "pm_ps_mtl_lib_newFunctionWithName:"),
        PS_MTL_SWZ(PT_MTL_SLOT_LIB_NEW_FN_CONST, "newFunctionWithName:constantValues:error:", "pm_ps_mtl_lib_newFunctionWithName:constantValues:error:"),
        PS_MTL_SWZ(PT_MTL_SLOT_LIB_NEW_FN_CONST_ASYNC, "newFunctionWithName:constantValues:completionHandler:", "pm_ps_mtl_lib_newFunctionWithName:constantValues:completionHandler:"),
    };
    ps_mtl_install_swz_specs(cls, kLibSpecs, PS_ARRAY_COUNT(kLibSpecs));
}

static void ps_swizzle_mtl_function_class(Class cls) {
    if (!ps_mtl_needs_32f_emulation() || pt_mtl_class_already_swizzled(cls)) {
        return;
    }
    static const ps_mtl_swz_spec_t kFnSpecs[] = {
        PS_MTL_SWZ(PT_MTL_SLOT_FN_NEW_ARG_ENC, "newArgumentEncoderWithBufferIndex:", "pm_ps_mtl_fn_newArgumentEncoderWithBufferIndex:"),
        PS_MTL_SWZ(PT_MTL_SLOT_FN_NEW_ARG_ENC_REFL, "newArgumentEncoderWithBufferIndex:reflection:", "pm_ps_mtl_fn_newArgumentEncoderWithBufferIndex:reflection:"),
    };
    ps_mtl_install_swz_specs(cls, kFnSpecs, PS_ARRAY_COUNT(kFnSpecs));
}

static void ps_swizzle_mtl_argument_encoder_class(Class cls) {
    if (!ps_mtl_needs_32f_emulation() || pt_mtl_class_already_swizzled(cls)) {
        return;
    }
    static const ps_mtl_swz_spec_t kArgEncSpecs[] = {
        PS_MTL_SWZ_C(PT_MTL_SLOT_ARGENC_SET_BUF, "setArgumentBuffer:offset:", "pm_ps_mtl_argenc_setArgumentBuffer:offset:"),
        PS_MTL_SWZ_C(PT_MTL_SLOT_ARGENC_SET_BUF_ARR, "setArgumentBuffer:startOffset:arrayElement:", "pm_ps_mtl_argenc_setArgumentBuffer:startOffset:arrayElement:"),
        PS_MTL_SWZ_C(PT_MTL_SLOT_ARGENC_SET_SAMP, "setSamplerState:atIndex:", "pm_ps_mtl_argenc_setSamplerState:atIndex:"),
        PS_MTL_SWZ_C(PT_MTL_SLOT_ARGENC_SET_SAMPS, "setSamplerStates:withRange:", "pm_ps_mtl_argenc_setSamplerStates:withRange:"),
        PS_MTL_SWZ_C(PT_MTL_SLOT_ARGENC_SET_TEX, "setTexture:atIndex:", "pm_ps_mtl_argenc_setTexture:atIndex:"),
        PS_MTL_SWZ_C(PT_MTL_SLOT_ARGENC_SET_TEXS, "setTextures:withRange:", "pm_ps_mtl_argenc_setTextures:withRange:"),
        PS_MTL_SWZ_C(PT_MTL_SLOT_ARGENC_SET_DBUF, "setBuffer:offset:atIndex:", "pm_ps_mtl_argenc_setBuffer:offset:atIndex:"),
        PS_MTL_SWZ_C(PT_MTL_SLOT_ARGENC_SET_DBUFS, "setBuffers:offsets:withRange:", "pm_ps_mtl_argenc_setBuffers:offsets:withRange:"),
        PS_MTL_SWZ_C(PT_MTL_SLOT_ARGENC_SET_RPIPE, "setRenderPipelineState:atIndex:", "pm_ps_mtl_argenc_setRenderPipelineState:atIndex:"),
        PS_MTL_SWZ_C(PT_MTL_SLOT_ARGENC_SET_RPIPES, "setRenderPipelineStates:withRange:", "pm_ps_mtl_argenc_setRenderPipelineStates:withRange:"),
        PS_MTL_SWZ_C(PT_MTL_SLOT_ARGENC_SET_CPIPE, "setComputePipelineState:atIndex:", "pm_ps_mtl_argenc_setComputePipelineState:atIndex:"),
        PS_MTL_SWZ_C(PT_MTL_SLOT_ARGENC_SET_CPIPES, "setComputePipelineStates:withRange:", "pm_ps_mtl_argenc_setComputePipelineStates:withRange:"),
    };
    ps_mtl_install_swz_specs(cls, kArgEncSpecs, PS_ARRAY_COUNT(kArgEncSpecs));
}

static void ps_swizzle_mtl_command_queue_class(Class cls) {
    if (pt_mtl_class_already_swizzled(cls)) {
        return;
    }
    static const ps_mtl_swz_spec_t kCQSpecs[] = {
        PS_MTL_SWZ_C(PT_MTL_SLOT_CQ_CMDBUF, "commandBuffer", "pm_ps_mtl_cq_commandBuffer"),
        PS_MTL_SWZ_C(PT_MTL_SLOT_CQ_CMDBUF_UNRET, "commandBufferWithUnretainedReferences", "pm_ps_mtl_cq_commandBufferWithUnretainedReferences"),
    };
    ps_mtl_install_swz_specs(cls, kCQSpecs, PS_ARRAY_COUNT(kCQSpecs));
}

static void ps_swizzle_mtl_command_buffer_class(Class cls) {
    if (cls == Nil) {
        return;
    }
    if (!pt_mtl_class_already_swizzled(cls)) {
        static const ps_mtl_swz_spec_t kCBPresentSpecs[] = {
            PS_MTL_SWZ_C(PT_MTL_SLOT_CB_PRESENT, "presentDrawable:", "pm_ps_mtl_cb_presentDrawable:"),
            PS_MTL_SWZ_C(PT_MTL_SLOT_CB_PRESENT_AT, "presentDrawable:atTime:", "pm_ps_mtl_cb_presentDrawable:atTime:"),
            PS_MTL_SWZ_C(PT_MTL_SLOT_CB_PRESENT_AFTER, "presentDrawable:afterMinimumDuration:", "pm_ps_mtl_cb_presentDrawable:afterMinimumDuration:"),
        };
        ps_mtl_install_swz_specs(cls, kCBPresentSpecs, PS_ARRAY_COUNT(kCBPresentSpecs));
    }
    if (ps_mtl_needs_32f_emulation() && pt_mtl_cb_encoder_swizzle_needed_once(cls)) {
        static const ps_mtl_swz_spec_t kCBEncSpecs[] = {
            PS_MTL_SWZ_C(PT_MTL_SLOT_CB_COMP_ENC, "computeCommandEncoder", "pm_ps_mtl_cb_computeCommandEncoder"),
            PS_MTL_SWZ_C(PT_MTL_SLOT_CB_COMP_ENC_DESC, "computeCommandEncoderWithDescriptor:", "pm_ps_mtl_cb_computeCommandEncoderWithDescriptor:"),
            PS_MTL_SWZ_C(PT_MTL_SLOT_CB_COMP_ENC_DISP, "computeCommandEncoderWithDispatchType:", "pm_ps_mtl_cb_computeCommandEncoderWithDispatchType:"),
            PS_MTL_SWZ_C(PT_MTL_SLOT_CB_REND_ENC, "renderCommandEncoderWithDescriptor:", "pm_ps_mtl_cb_renderCommandEncoderWithDescriptor:"),
        };
        ps_mtl_install_swz_specs(cls, kCBEncSpecs, PS_ARRAY_COUNT(kCBEncSpecs));
    }
}

#define PS_MTL_ENC_STAGE_SWZ_SPECS(slotPrefix, selStageStr, hookPrefixStr) \
    PS_MTL_SWZ_C(slotPrefix##TEX, "set" selStageStr "Texture:atIndex:", hookPrefixStr "Texture:atIndex:"), \
    PS_MTL_SWZ_C(slotPrefix##TEXS, "set" selStageStr "Textures:withRange:", hookPrefixStr "Textures:withRange:"), \
    PS_MTL_SWZ_C(slotPrefix##SAMP, "set" selStageStr "SamplerState:atIndex:", hookPrefixStr "SamplerState:atIndex:"), \
    PS_MTL_SWZ_C(slotPrefix##SAMP_LOD, "set" selStageStr "SamplerState:lodMinClamp:lodMaxClamp:atIndex:", hookPrefixStr "SamplerState:lodMinClamp:lodMaxClamp:atIndex:"), \
    PS_MTL_SWZ_C(slotPrefix##SAMPS, "set" selStageStr "SamplerStates:withRange:", hookPrefixStr "SamplerStates:withRange:"), \
    PS_MTL_SWZ_C(slotPrefix##SAMPS_LOD, "set" selStageStr "SamplerStates:lodMinClamps:lodMaxClamps:withRange:", hookPrefixStr "SamplerStates:lodMinClamps:lodMaxClamps:withRange:"), \
    PS_MTL_SWZ_C(slotPrefix##BUF, "set" selStageStr "Buffer:offset:atIndex:", hookPrefixStr "Buffer:offset:atIndex:"), \
    PS_MTL_SWZ_C(slotPrefix##BUF_OFF, "set" selStageStr "BufferOffset:atIndex:", hookPrefixStr "BufferOffset:atIndex:"), \
    PS_MTL_SWZ_C(slotPrefix##BUFS, "set" selStageStr "Buffers:offsets:withRange:", hookPrefixStr "Buffers:offsets:withRange:"), \
    PS_MTL_SWZ_C(slotPrefix##BYTES, "set" selStageStr "Bytes:length:atIndex:", hookPrefixStr "Bytes:length:atIndex:")

static void ps_swizzle_mtl_compute_encoder_class(Class cls) {
    if (!ps_mtl_needs_32f_emulation() || pt_mtl_class_already_swizzled(cls)) {
        return;
    }
    static const ps_mtl_swz_spec_t kCEncSpecs[] = {
        PS_MTL_SWZ_C(PT_MTL_SLOT_CENC_SET_PIPE, "setComputePipelineState:", "pm_ps_mtl_cenc_setComputePipelineState:"),
        PS_MTL_ENC_STAGE_SWZ_SPECS(PT_MTL_SLOT_CENC_SET_, "", "pm_ps_mtl_cenc_set"),
    };
    ps_mtl_install_swz_specs(cls, kCEncSpecs, PS_ARRAY_COUNT(kCEncSpecs));
}

static void ps_swizzle_mtl_render_encoder_class(Class cls) {
    if (!ps_mtl_needs_32f_emulation() || pt_mtl_class_already_swizzled(cls)) {
        return;
    }
    static const ps_mtl_swz_spec_t kREncSpecs[] = {
        PS_MTL_SWZ_C(PT_MTL_SLOT_RENC_SET_PIPE, "setRenderPipelineState:", "pm_ps_mtl_renc_setRenderPipelineState:"),
        PS_MTL_ENC_STAGE_SWZ_SPECS(PT_MTL_SLOT_RENC_SET_F, "Fragment", "pm_ps_mtl_renc_setFragment"),
        PS_MTL_ENC_STAGE_SWZ_SPECS(PT_MTL_SLOT_RENC_SET_V, "Vertex", "pm_ps_mtl_renc_setVertex"),
    };
    ps_mtl_install_swz_specs(cls, kREncSpecs, PS_ARRAY_COUNT(kREncSpecs));
}

static void ps_register_hidden_mtl_helper_classes(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        pt_register_hidden_class("PSMTLLibrary32FInfo");
        pt_register_hidden_class("PSMTLFunction32FInfo");
        pt_register_hidden_class("PSMTLPipeline32FInfo");
        pt_register_hidden_class("PSMTLSamplerBindEntry");
        pt_register_hidden_class("PSMTLArgBuffer32FInfo");
        pt_register_hidden_class("PSMTLArgEncoderState");
        pt_register_hidden_class("PSMTLBufferBindEntry");
        pt_register_hidden_class("PSMTLEncoderBindingState");
    });
}

static id (*s_orig_cml_preferredDevice)(id, SEL) = NULL;
static id (*s_orig_cml_developerHUDProperties)(id, SEL) = NULL;
static BOOL (*s_orig_cml_wantsEDR)(id, SEL) = NULL;
static _Atomic bool s_cml_hooks_done = false;

static id ps_hook_cml_preferredDevice(id self, SEL _cmd) {
    id (*origFn)(id, SEL) = __atomic_load_n(&s_orig_cml_preferredDevice, __ATOMIC_ACQUIRE);
    id dev = (origFn != NULL) ? origFn(self, _cmd) : nil;
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        if (dev == nil) {
            typedef CFTypeRef (*ps_mtl_create_default_fn)(void);
            ps_mtl_create_default_fn mtlCreateDefault =
                (ps_mtl_create_default_fn)dlsym(RTLD_DEFAULT, "MTLCreateSystemDefaultDevice");
            if (mtlCreateDefault != NULL) {
                CFTypeRef devRef = mtlCreateDefault();
                if (devRef != NULL) {
                    dev = CFBridgingRelease(devRef);
                }
            }
        }
        if (dev != nil) {
            ps_swizzle_mtl_device_class(object_getClass(dev));
        }
    }
    return dev;
}

static id ps_hook_cml_developerHUDProperties(id self, SEL _cmd) {
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return nil;
    }
    id (*origFn)(id, SEL) = __atomic_load_n(&s_orig_cml_developerHUDProperties, __ATOMIC_ACQUIRE);
    return (origFn != NULL) ? origFn(self, _cmd) : nil;
}

static BOOL ps_hook_cml_wantsEDR(id self, SEL _cmd) {
    if (pt_is_bypass_enabled() &&
        pt_is_compat13_7_active() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return NO;
    }
    BOOL (*origFn)(id, SEL) = __atomic_load_n(&s_orig_cml_wantsEDR, __ATOMIC_ACQUIRE);
    return (origFn != NULL) ? origFn(self, _cmd) : NO;
}

static void ps_install_cametallayer_hooks_if_loaded(void) {
    if (atomic_load_explicit(&s_cml_hooks_done, memory_order_acquire)) {
        return;
    }
    Class cmlCls = objc_getClass("CAMetalLayer");
    if (cmlCls == Nil) {
        static dispatch_once_t obsOnce;
        dispatch_once(&obsOnce, ^{
            [[NSNotificationCenter defaultCenter] addObserverForName:NSBundleDidLoadNotification
                                                              object:nil
                                                               queue:nil
                                                          usingBlock:^(NSNotification * _Nonnull note) {
                (void)note;
                if (!atomic_load_explicit(&s_cml_hooks_done, memory_order_acquire) &&
                    objc_getClass("CAMetalLayer") != Nil) {
                    ps_install_cametallayer_hooks_if_loaded();
                }
            }];
        });
        return;
    }
    static dispatch_once_t cmlOnce;
    dispatch_once(&cmlOnce, ^{
        ps_replace_imp_with_backup(cmlCls, sel_registerName("preferredDevice"),
                                   (IMP)ps_hook_cml_preferredDevice,
                                   (IMP *)&s_orig_cml_preferredDevice, NO);
        ps_replace_imp_with_backup(cmlCls, sel_registerName("developerHUDProperties"),
                                   (IMP)ps_hook_cml_developerHUDProperties,
                                   (IMP *)&s_orig_cml_developerHUDProperties, NO);
        ps_replace_imp_with_backup(cmlCls, sel_registerName("wantsExtendedDynamicRangeContent"),
                                   (IMP)ps_hook_cml_wantsEDR,
                                   (IMP *)&s_orig_cml_wantsEDR, NO);
        atomic_store_explicit(&s_cml_hooks_done, true, memory_order_release);
    });
}

__attribute__((visibility("hidden"))) void ps_install_metal_hooks_if_loaded(void) {
    ps_register_hidden_mtl_helper_classes();
    ps_swizzle_mtl_compile_options_if_loaded();
    ps_install_cametallayer_hooks_if_loaded();
    if (atomic_load_explicit(&s_mtl_device_hooks_done, memory_order_acquire)) {
        return;
    }
    typedef CFTypeRef (*ps_mtl_create_default_fn)(void);
    ps_mtl_create_default_fn mtlCreateDefault = (ps_mtl_create_default_fn)dlsym(RTLD_DEFAULT, "MTLCreateSystemDefaultDevice");
#if TARGET_OS_MACCATALYST
    typedef CFArrayRef (*ps_mtl_copy_all_fn)(void);
    ps_mtl_copy_all_fn mtlCopyAll = (ps_mtl_copy_all_fn)dlsym(RTLD_DEFAULT, "MTLCopyAllDevices");
#else
    void *mtlCopyAll = NULL;
#endif
    if (mtlCreateDefault != NULL || mtlCopyAll != NULL) {
        static dispatch_once_t mtlOnce;
        dispatch_once(&mtlOnce, ^{
            PT_DEBUG_TRACE("graphics", "installing Metal hooks");
            void (^hookDev)(id) = ^(id dev) {
                if (dev != nil) {
                    ps_swizzle_mtl_device_class(object_getClass(dev));
                    (void)pt_mtl_host_max_apple_family(dev);
                }
            };
            if (mtlCreateDefault != NULL) {
                CFTypeRef devRef = mtlCreateDefault();
                if (devRef != NULL) {
                    hookDev(CFBridgingRelease(devRef));
                }
            }
#if TARGET_OS_MACCATALYST
            if (mtlCopyAll != NULL) {
                CFArrayRef devsRef = mtlCopyAll();
                if (devsRef != NULL) {
                    for (id dev in (NSArray *)CFBridgingRelease(devsRef)) {
                        hookDev(dev);
                    }
                }
            }
#endif
            atomic_store_explicit(&s_mtl_device_hooks_done, true, memory_order_release);
        });
    }
}


static CFArrayRef (*pt_orig_MTLCopyAllDevices)(void) = NULL;
static CFArrayRef pt_MTLCopyAllDevices(void) {
    const void *caller = __builtin_return_address(0);
    if (!pt_is_bypass_enabled() || ps_is_effective_system_or_playtools_caller(caller)) {
        CFArrayRef (*origFn)(void) = pt_orig_MTLCopyAllDevices;
        if (origFn == NULL) {
            origFn = (CFArrayRef (*)(void))dlsym(RTLD_NEXT, "MTLCopyAllDevices");
        }
        if (origFn != NULL) {
            return origFn();
        }
        return (CFArrayRef)CFBridgingRetain(@[]);
    }
    if (pt_is_compat13_7_active()) {
        return (CFArrayRef)CFBridgingRetain(@[]);
    }
    typedef CFTypeRef (*ps_mtl_create_default_fn)(void);
    ps_mtl_create_default_fn mtlCreateDefault =
        (ps_mtl_create_default_fn)dlsym(RTLD_DEFAULT, "MTLCreateSystemDefaultDevice");
    if (mtlCreateDefault != NULL) {
        CFTypeRef devRef = mtlCreateDefault();
        if (devRef != NULL) {
            id dev = CFBridgingRelease(devRef);
            ps_swizzle_mtl_device_class(object_getClass(dev));
            return (CFArrayRef)CFBridgingRetain(@[ dev ]);
        }
    }
    return (CFArrayRef)CFBridgingRetain(@[]);
}
PT_INTERPOSE_WEAK_NAMED_FLAGS(pt_MTLCopyAllDevices, pt_orig_MTLCopyAllDevices, "MTLCopyAllDevices", PT_DLSYM_FLAG_HIDE_IN_COMPAT13_7)

static void (*s_orig_dl_setPreferredFrameRateRange)(id, SEL, CAFrameRateRange) = NULL;
static CAFrameRateRange (*s_orig_dl_preferredFrameRateRange)(id, SEL) = NULL;
static void (*s_orig_dl_setPreferredFramesPerSecond)(id, SEL, NSInteger) = NULL;
static NSInteger (*s_orig_dl_preferredFramesPerSecond)(id, SEL) = NULL;
static CFTimeInterval (*s_orig_dl_duration)(id, SEL) = NULL;
static void (*s_orig_dl_addToRunLoopForMode)(id, SEL, NSRunLoop *, NSRunLoopMode) = NULL;

static void (*s_orig_mtkview_setPreferredFramesPerSecond)(id, SEL, NSInteger) = NULL;
static NSInteger (*s_orig_mtkview_preferredFramesPerSecond)(id, SEL) = NULL;
static void (*s_orig_mtkview_didMoveToWindow)(id, SEL) = NULL;

static const char kPSDLAutoClampedKey = 0;
static const char kPSDLExplicitlySetKey = 0;
static const char kPSMTKAutoClampedKey = 0;
static const char kPSMTKExplicitlySetKey = 0;

__attribute__((visibility("hidden"))) NSInteger pt_effective_display_max_fps(void) {
    NSInteger explicitHz = [[PlaySettings shared] targetFrameRateHz];
    uint32_t devMax = (![PTSafeMode isActive] && pt_is_bypass_enabled()) ? pt_get_device_max_fps() : 0U;
    if (explicitHz > 0) {
        if (devMax > 0U && explicitHz > (NSInteger)devMax) {
            return (NSInteger)devMax;
        }
        return explicitHz;
    }
    return (devMax > 0U) ? (NSInteger)devMax : 0;
}

static NSInteger ps_effective_target_frame_rate_hz(void) {
    return pt_effective_display_max_fps();
}

static CAFrameRateRange ps_clamped_frame_rate_range(CAFrameRateRange range, NSInteger capHz) {
    if (capHz <= 0) {
        return range;
    }
    float cap = (float)capHz;
    float clippedMax = (!isfinite(range.maximum) || range.maximum <= 0.0f) ? cap : fminf(range.maximum, cap);
    float clippedMin = (!isfinite(range.minimum) || range.minimum <= 0.0f)
        ? fminf(1.0f, clippedMax)
        : fminf(range.minimum, clippedMax);
    float clippedPref = (!isfinite(range.preferred) || range.preferred <= 0.0f)
        ? clippedMax
        : fminf(fmaxf(range.preferred, clippedMin), clippedMax);
    return (CAFrameRateRange){ clippedMin, clippedMax, clippedPref };
}

static NSInteger ps_clamped_legacy_fps(NSInteger fps, NSInteger capHz) {
    if (capHz <= 0) {
        return fps;
    }
    if (fps <= 0) {
        return capHz;
    }
    return (fps < capHz) ? fps : capHz;
}

static BOOL ps_fps_should_hide_autoclamp(id obj, const void *autoKey, const void *explicitKey, const void *caller) {
    return ps_effective_target_frame_rate_hz() > 0 &&
           !ps_is_effective_system_or_playtools_caller(caller) &&
           objc_getAssociatedObject(obj, autoKey) != nil &&
           objc_getAssociatedObject(obj, explicitKey) == nil;
}

static NSInteger ps_fps_apply_explicit_legacy(id obj,
                                              NSInteger fps,
                                              const void *autoKey,
                                              const void *explicitKey,
                                              const char *tag,
                                              const void *caller) {
    NSInteger capHz = ps_effective_target_frame_rate_hz();
    if (!ps_is_effective_system_or_playtools_caller(caller)) {
        objc_setAssociatedObject(obj, explicitKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(obj, autoKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (capHz > 0) {
            NSInteger clamped = ps_clamped_legacy_fps(fps, capHz);
            PT_DEBUG_TRACE("graphics", "%s setPreferredFramesPerSecond cap=%ld %ld->%ld",
                           tag, (long)capHz, (long)fps, (long)clamped);
            return clamped;
        }
    }
    return fps;
}

static void ps_hook_dl_setPreferredFrameRateRange(id self, SEL _cmd, CAFrameRateRange range) {
    NSInteger capHz = ps_effective_target_frame_rate_hz();
    if (!ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        objc_setAssociatedObject(self, &kPSDLExplicitlySetKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(self, &kPSDLAutoClampedKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (capHz > 0) {
            CAFrameRateRange clamped = ps_clamped_frame_rate_range(range, capHz);
            PT_DEBUG_TRACE("graphics",
                           "CADisplayLink setPreferredFrameRateRange cap=%ld (%.1f,%.1f,%.1f)->(%.1f,%.1f,%.1f)",
                           (long)capHz,
                           range.minimum, range.maximum, range.preferred,
                           clamped.minimum, clamped.maximum, clamped.preferred);
            range = clamped;
        }
    }
    void (*origFn)(id, SEL, CAFrameRateRange) = __atomic_load_n(&s_orig_dl_setPreferredFrameRateRange, __ATOMIC_ACQUIRE);
    if (origFn != NULL) {
        origFn(self, _cmd, range);
    }
}

static CAFrameRateRange ps_hook_dl_preferredFrameRateRange(id self, SEL _cmd) {
    if (ps_fps_should_hide_autoclamp(self, &kPSDLAutoClampedKey, &kPSDLExplicitlySetKey, __builtin_return_address(0))) {
        return (CAFrameRateRange){ 0.0f, 0.0f, 0.0f };
    }
    CAFrameRateRange (*origFn)(id, SEL) = __atomic_load_n(&s_orig_dl_preferredFrameRateRange, __ATOMIC_ACQUIRE);
    if (origFn != NULL) {
        return origFn(self, _cmd);
    }
    return (CAFrameRateRange){ 0.0f, 0.0f, 0.0f };
}

static void ps_hook_dl_setPreferredFramesPerSecond(id self, SEL _cmd, NSInteger fps) {
    fps = ps_fps_apply_explicit_legacy(self, fps, &kPSDLAutoClampedKey, &kPSDLExplicitlySetKey,
                                       "CADisplayLink", __builtin_return_address(0));
    void (*origFn)(id, SEL, NSInteger) = __atomic_load_n(&s_orig_dl_setPreferredFramesPerSecond, __ATOMIC_ACQUIRE);
    if (origFn != NULL) {
        origFn(self, _cmd, fps);
    }
}

static NSInteger ps_hook_dl_preferredFramesPerSecond(id self, SEL _cmd) {
    if (ps_fps_should_hide_autoclamp(self, &kPSDLAutoClampedKey, &kPSDLExplicitlySetKey, __builtin_return_address(0))) {
        return 0;
    }
    NSInteger (*origFn)(id, SEL) = __atomic_load_n(&s_orig_dl_preferredFramesPerSecond, __ATOMIC_ACQUIRE);
    if (origFn != NULL) {
        return origFn(self, _cmd);
    }
    return 0;
}

static CFTimeInterval ps_hook_dl_duration(id self, SEL _cmd) {
    CFTimeInterval (*origFn)(id, SEL) = __atomic_load_n(&s_orig_dl_duration, __ATOMIC_ACQUIRE);
    CFTimeInterval dur = (origFn != NULL) ? origFn(self, _cmd) : 0.0;
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        NSInteger capHz = pt_effective_display_max_fps();
        if (capHz > 0 && dur > 0.0) {
            CFTimeInterval minDur = 1.0 / (CFTimeInterval)capHz;
            if (dur < minDur - 1e-6) {
                return minDur;
            }
        }
    }
    return dur;
}

static void ps_hook_dl_addToRunLoopForMode(id self, SEL _cmd, NSRunLoop *runloop, NSRunLoopMode mode) {
    NSInteger (*origGetFPS)(id, SEL) = __atomic_load_n(&s_orig_dl_preferredFramesPerSecond, __ATOMIC_ACQUIRE);
    void (*origSetFPS)(id, SEL, NSInteger) = __atomic_load_n(&s_orig_dl_setPreferredFramesPerSecond, __ATOMIC_ACQUIRE);
    CAFrameRateRange (*origGetRange)(id, SEL) = __atomic_load_n(&s_orig_dl_preferredFrameRateRange, __ATOMIC_ACQUIRE);
    void (*origSetRange)(id, SEL, CAFrameRateRange) = __atomic_load_n(&s_orig_dl_setPreferredFrameRateRange, __ATOMIC_ACQUIRE);
    NSInteger capHz = ps_effective_target_frame_rate_hz();
    if (capHz > 0 && !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        BOOL compat13 = pt_is_bypass_enabled() && pt_is_compat13_7_active();
        NSInteger curLegacyFPS = (origGetFPS != NULL) ? origGetFPS(self, sel_registerName("preferredFramesPerSecond")) : 0;
        if (compat13) {
            // Never invoke iOS 15+ setPreferredFrameRateRange: under compat13_7
            NSInteger clampedFPS = ps_clamped_legacy_fps(curLegacyFPS, capHz);
            if (clampedFPS != curLegacyFPS && origSetFPS != NULL) {
                if (objc_getAssociatedObject(self, &kPSDLExplicitlySetKey) == nil) {
                    objc_setAssociatedObject(self, &kPSDLAutoClampedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                }
                origSetFPS(self, sel_registerName("setPreferredFramesPerSecond:"), clampedFPS);
            }
        } else {
            CAFrameRateRange curRange = (origGetRange != NULL)
                ? origGetRange(self, sel_registerName("preferredFrameRateRange"))
                : (CAFrameRateRange){ 0.0f, 0.0f, 0.0f };
            BOOL keepLowerLegacyFPS = (curRange.maximum <= 0.0f && curLegacyFPS > 0 && curLegacyFPS < capHz);
            if (!keepLowerLegacyFPS && origSetRange != NULL) {
                if (objc_getAssociatedObject(self, &kPSDLExplicitlySetKey) == nil &&
                    curRange.maximum <= 0.0f) {
                    objc_setAssociatedObject(self, &kPSDLAutoClampedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                }
                CAFrameRateRange clamped = ps_clamped_frame_rate_range(curRange, capHz);
                PT_DEBUG_TRACE("graphics",
                               "CADisplayLink addToRunLoop cap=%ld -> (%.1f,%.1f,%.1f)",
                               (long)capHz, clamped.minimum, clamped.maximum, clamped.preferred);
                origSetRange(self, sel_registerName("setPreferredFrameRateRange:"), clamped);
            }
        }
    }
    void (*origAdd)(id, SEL, NSRunLoop *, NSRunLoopMode) = __atomic_load_n(&s_orig_dl_addToRunLoopForMode, __ATOMIC_ACQUIRE);
    if (origAdd != NULL) {
        origAdd(self, _cmd, runloop, mode);
    }
}

static void ps_hook_mtkview_setPreferredFramesPerSecond(id self, SEL _cmd, NSInteger fps) {
    fps = ps_fps_apply_explicit_legacy(self, fps, &kPSMTKAutoClampedKey, &kPSMTKExplicitlySetKey,
                                       "MTKView", __builtin_return_address(0));
    void (*origFn)(id, SEL, NSInteger) = __atomic_load_n(&s_orig_mtkview_setPreferredFramesPerSecond, __ATOMIC_ACQUIRE);
    if (origFn != NULL) {
        origFn(self, _cmd, fps);
    }
}

static NSInteger ps_hook_mtkview_preferredFramesPerSecond(id self, SEL _cmd) {
    if (ps_fps_should_hide_autoclamp(self, &kPSMTKAutoClampedKey, &kPSMTKExplicitlySetKey, __builtin_return_address(0))) {
        return 60;
    }
    NSInteger (*origFn)(id, SEL) = __atomic_load_n(&s_orig_mtkview_preferredFramesPerSecond, __ATOMIC_ACQUIRE);
    if (origFn != NULL) {
        return origFn(self, _cmd);
    }
    return 60;
}

static void ps_hook_mtkview_didMoveToWindow(id self, SEL _cmd) {
    void (*origMove)(id, SEL) = __atomic_load_n(&s_orig_mtkview_didMoveToWindow, __ATOMIC_ACQUIRE);
    if (origMove != NULL) {
        origMove(self, _cmd);
    }
    NSInteger capHz = ps_effective_target_frame_rate_hz();
    if (capHz > 0 && !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        NSInteger (*origGetFPS)(id, SEL) = __atomic_load_n(&s_orig_mtkview_preferredFramesPerSecond, __ATOMIC_ACQUIRE);
        void (*origSetFPS)(id, SEL, NSInteger) = __atomic_load_n(&s_orig_mtkview_setPreferredFramesPerSecond, __ATOMIC_ACQUIRE);
        NSInteger curFPS = (origGetFPS != NULL) ? origGetFPS(self, sel_registerName("preferredFramesPerSecond")) : 0;
        NSInteger clamped = ps_clamped_legacy_fps(curFPS, capHz);
        if (clamped != curFPS && origSetFPS != NULL) {
            if (objc_getAssociatedObject(self, &kPSMTKExplicitlySetKey) == nil) {
                objc_setAssociatedObject(self, &kPSMTKAutoClampedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            PT_DEBUG_TRACE("graphics",
                           "MTKView didMoveToWindow cap=%ld %ld->%ld",
                           (long)capHz, (long)curFPS, (long)clamped);
            origSetFPS(self, sel_registerName("setPreferredFramesPerSecond:"), clamped);
        }
    }
}

static _Atomic bool s_dl_hooks_done = false;
static _Atomic bool s_mtkview_hooks_done = false;

static void ps_install_display_link_hooks_if_loaded(void) {
    if (atomic_load_explicit(&s_dl_hooks_done, memory_order_acquire)) {
        return;
    }
    Class dlCls = objc_getClass("CADisplayLink");
    if (dlCls == Nil) {
        return;
    }
    static dispatch_once_t dlOnce;
    dispatch_once(&dlOnce, ^{
        PT_DEBUG_TRACE("graphics", "installing CADisplayLink frame rate hooks");
        ps_replace_imp_with_backup(dlCls, sel_registerName("preferredFrameRateRange"),
                                   (IMP)ps_hook_dl_preferredFrameRateRange,
                                   (IMP *)&s_orig_dl_preferredFrameRateRange, NO);
        ps_replace_imp_with_backup(dlCls, sel_registerName("preferredFramesPerSecond"),
                                   (IMP)ps_hook_dl_preferredFramesPerSecond,
                                   (IMP *)&s_orig_dl_preferredFramesPerSecond, NO);
        ps_replace_imp_with_backup(dlCls, sel_registerName("setPreferredFrameRateRange:"),
                                   (IMP)ps_hook_dl_setPreferredFrameRateRange,
                                   (IMP *)&s_orig_dl_setPreferredFrameRateRange, NO);
        ps_replace_imp_with_backup(dlCls, sel_registerName("setPreferredFramesPerSecond:"),
                                   (IMP)ps_hook_dl_setPreferredFramesPerSecond,
                                   (IMP *)&s_orig_dl_setPreferredFramesPerSecond, NO);
        ps_replace_imp_with_backup(dlCls, sel_registerName("duration"),
                                   (IMP)ps_hook_dl_duration,
                                   (IMP *)&s_orig_dl_duration, NO);
        ps_replace_imp_with_backup(dlCls, sel_registerName("addToRunLoop:forMode:"),
                                   (IMP)ps_hook_dl_addToRunLoopForMode,
                                   (IMP *)&s_orig_dl_addToRunLoopForMode, NO);
        atomic_store_explicit(&s_dl_hooks_done, true, memory_order_release);
    });
}

static void ps_install_mtkview_frame_rate_hooks_if_loaded(void) {
    if (atomic_load_explicit(&s_mtkview_hooks_done, memory_order_acquire)) {
        return;
    }
    Class mtkCls = objc_getClass("MTKView");
    if (mtkCls == Nil) {
        static dispatch_once_t obsOnce;
        dispatch_once(&obsOnce, ^{
            [[NSNotificationCenter defaultCenter] addObserverForName:NSBundleDidLoadNotification
                                                              object:nil
                                                               queue:nil
                                                          usingBlock:^(NSNotification * _Nonnull note) {
                (void)note;
                if (!atomic_load_explicit(&s_mtkview_hooks_done, memory_order_acquire) &&
                    objc_getClass("MTKView") != Nil) {
                    ps_install_mtkview_frame_rate_hooks_if_loaded();
                }
            }];
        });
        return;
    }
    static dispatch_once_t mtkOnce;
    dispatch_once(&mtkOnce, ^{
        PT_DEBUG_TRACE("graphics", "installing MTKView frame rate hooks");
        ps_replace_imp_with_backup(mtkCls, sel_registerName("preferredFramesPerSecond"),
                                   (IMP)ps_hook_mtkview_preferredFramesPerSecond,
                                   (IMP *)&s_orig_mtkview_preferredFramesPerSecond, NO);
        ps_replace_imp_with_backup(mtkCls, sel_registerName("setPreferredFramesPerSecond:"),
                                   (IMP)ps_hook_mtkview_setPreferredFramesPerSecond,
                                   (IMP *)&s_orig_mtkview_setPreferredFramesPerSecond, NO);
        ps_replace_imp_with_backup(mtkCls, sel_registerName("didMoveToWindow"),
                                   (IMP)ps_hook_mtkview_didMoveToWindow,
                                   (IMP *)&s_orig_mtkview_didMoveToWindow, NO);
        atomic_store_explicit(&s_mtkview_hooks_done, true, memory_order_release);
    });
}

void pt_install_frame_rate_hooks_if_loaded(void) {
    ps_register_hidden_mtl_helper_classes();
    ps_install_display_link_hooks_if_loaded();
    ps_install_mtkview_frame_rate_hooks_if_loaded();
}

void pt_install_graphics_hooks_if_loaded(void) {
    ps_register_hidden_mtl_helper_classes();
    ps_install_metal_hooks_if_loaded();
    pt_install_frame_rate_hooks_if_loaded();

}
