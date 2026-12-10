//
//  PTGraphicsVirtualizer.m
//  PlayTools
//

#import "PSInternal.h"
#import "PTDetectionRules.h"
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

__attribute__((visibility("hidden")))
@interface PSMTLPipeline32FInfo : NSObject {
@public
    __weak id _device;
    BOOL _isRender;
    PSMTLFunction32FInfo *_computeFnInfo;
    PSMTLFunction32FInfo *_vertexFnInfo;
    PSMTLFunction32FInfo *_fragmentFnInfo;
    PSMTLFunction32FInfo *_tileFnInfo;
    id _descriptorCopy;
    NSUInteger _options;
    BOOL _hasOptions;
    id _nearestPipeline;
    BOOL _attempted;
}
- (id) nearestPipeline;
@end

@implementation PSMTLPipeline32FInfo
- (id) nearestPipeline {
    id computeFn = [_computeFnInfo nearestFunction];
    id vertexFn = [_vertexFnInfo nearestFunction];
    id fragmentFn = [_fragmentFnInfo nearestFunction];
    id tileFn = [_tileFnInfo nearestFunction];
    @synchronized (self) {
        if (_attempted) {
            return _nearestPipeline;
        }
        _attempted = YES;
        id dev = _device;
        if (dev == nil) {
            return nil;
        }
        if (_isRender) {
            if (_descriptorCopy == nil || ![_descriptorCopy respondsToSelector:@selector(copy)]) {
                return nil;
            }
            id desc = [_descriptorCopy copy];
            if (desc == nil) {
                return nil;
            }
            if (vertexFn != nil && [desc respondsToSelector:sel_registerName("setVertexFunction:")]) {
                ((void (*)(id, SEL, id))objc_msgSend)(desc, sel_registerName("setVertexFunction:"), vertexFn);
            }
            if (fragmentFn != nil && [desc respondsToSelector:sel_registerName("setFragmentFunction:")]) {
                ((void (*)(id, SEL, id))objc_msgSend)(desc, sel_registerName("setFragmentFunction:"), fragmentFn);
            }
            NSError *err = nil;
            if (_hasOptions) {
                SEL sel = sel_registerName("newRenderPipelineStateWithDescriptor:options:reflection:error:");
                if ([dev respondsToSelector:sel]) {
                    typedef id (*Fn)(id, SEL, id, NSUInteger, id *, NSError **) NS_RETURNS_RETAINED;
                    _nearestPipeline = ((Fn)objc_msgSend)(dev, sel, desc, _options, NULL, &err);
                }
            } else {
                SEL sel = sel_registerName("newRenderPipelineStateWithDescriptor:error:");
                if ([dev respondsToSelector:sel]) {
                    typedef id (*Fn)(id, SEL, id, NSError **) NS_RETURNS_RETAINED;
                    _nearestPipeline = ((Fn)objc_msgSend)(dev, sel, desc, &err);
                }
            }
            return _nearestPipeline;
        }
        if (_descriptorCopy != nil && [_descriptorCopy respondsToSelector:@selector(copy)]) {
            id desc = [_descriptorCopy copy];
            if (desc == nil) {
                return nil;
            }
            if (computeFn != nil && [desc respondsToSelector:sel_registerName("setComputeFunction:")]) {
                ((void (*)(id, SEL, id))objc_msgSend)(desc, sel_registerName("setComputeFunction:"), computeFn);
            }
            SEL sel = sel_registerName("newComputePipelineStateWithDescriptor:options:reflection:error:");
            if ([dev respondsToSelector:sel]) {
                NSError *err = nil;
                typedef id (*Fn)(id, SEL, id, NSUInteger, id *, NSError **) NS_RETURNS_RETAINED;
                _nearestPipeline = ((Fn)objc_msgSend)(dev, sel, desc, _hasOptions ? _options : 0U, NULL, &err);
            }
            return _nearestPipeline;
        }
        if (computeFn == nil) {
            return nil;
        }
        NSError *err = nil;
        if (_hasOptions) {
            SEL sel = sel_registerName("newComputePipelineStateWithFunction:options:reflection:error:");
            if ([dev respondsToSelector:sel]) {
                typedef id (*Fn)(id, SEL, id, NSUInteger, id *, NSError **) NS_RETURNS_RETAINED;
                _nearestPipeline = ((Fn)objc_msgSend)(dev, sel, computeFn, _options, NULL, &err);
            }
        } else {
            SEL sel = sel_registerName("newComputePipelineStateWithFunction:error:");
            if ([dev respondsToSelector:sel]) {
                typedef id (*Fn)(id, SEL, id, NSError **) NS_RETURNS_RETAINED;
                _nearestPipeline = ((Fn)objc_msgSend)(dev, sel, computeFn, &err);
            }
        }
        (void)tileFn;
        return _nearestPipeline;
    }
}
@end

__attribute__((visibility("hidden")))
@interface PSMTLSamplerBindEntry : NSObject {
@public
    id _sampler;
    BOOL _hasLod;
    float _lodMin;
    float _lodMax;
}
@end

@implementation PSMTLSamplerBindEntry
@end

__attribute__((visibility("hidden")))
@interface PSMTLArgBuffer32FInfo : NSObject {
@public
    __weak id _device;
    id _nearestBuffer;
    NSUInteger _length;
    NSUInteger _resourceOptions;
    BOOL _contains32FTexture;
    id _argEncoder;
    NSUInteger _lastStartOffset;
    NSUInteger _lastArrayElement;
    BOOL _lastHasArrayElement;
    NSMutableSet<NSNumber *> *_encoded32FTexIndices;
    NSMutableDictionary<NSNumber *, id> *_encodedSamplersByIndex;
    NSMutableDictionary<NSNumber *, NSArray *> *_encodedBuffersByIndex;
    NSMutableDictionary<NSNumber *, id> *_encodedRenderPipelinesByIndex;
    NSMutableDictionary<NSNumber *, id> *_encodedComputePipelinesByIndex;
}
@end

@implementation PSMTLArgBuffer32FInfo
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
    uint64_t _tex32FMask[3][2];
    NSMutableSet<NSNumber *> *_tex32FOverflow;
    NSUInteger _tex32FCount;
    PSMTLSamplerBindEntry *_samplers[3][PS_MTL_INLINE_SAMP_SLOTS];
    uint16_t _samplerMask[3];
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
static CFMutableDictionaryRef s_mtl_orig_name_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_description_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_debug_description_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_formatted_description_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_working_set_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_max_buf_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_supports_family_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_supports_fset_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_supports_bc_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_supports_32f_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_supports_32bit_msaa_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_arg_buffers_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_rw_tex_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_is_low_power_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_is_headless_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_is_removable_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_location_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_location_number_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_peer_group_id_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_peer_index_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_peer_count_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_supports_rt_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_supports_rt_render_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_supports_motion_blur_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_supports_fn_ptr_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_supports_fn_ptr_render_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_supports_dyn_lib_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_supports_render_dyn_lib_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_supports_pull_interp_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_supports_barycentric_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_are_barycentric_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_supports_query_lod_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_supports_counter_sampling_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_counter_sets_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_sparse_tile_size_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_raster_order_groups_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_max_threads_tg_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_max_tg_mem_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_architecture_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_arch_name_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_new_lib_sync_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_new_lib_async_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_new_lib_data_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_new_lib_url_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_new_lib_file_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_new_default_lib_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_new_default_lib_bundle_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_lib_new_fn_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_lib_new_fn_const_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_lib_new_fn_const_async_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_fn_new_arg_enc_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_fn_new_arg_enc_refl_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_dev_new_arg_enc_args_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_argenc_set_buf_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_argenc_set_buf_arr_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_argenc_set_samp_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_argenc_set_samps_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_argenc_set_tex_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_argenc_set_texs_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_argenc_set_dbuf_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_argenc_set_dbufs_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_argenc_set_rpipe_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_argenc_set_rpipes_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_argenc_set_cpipe_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_argenc_set_cpipes_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_new_comp_pipe_fn_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_new_comp_pipe_fn_async_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_new_comp_pipe_fn_opts_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_new_comp_pipe_fn_opts_async_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_new_comp_pipe_desc_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_new_comp_pipe_desc_async_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_new_comp_pipe_desc_opts_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_new_comp_pipe_desc_opts_async_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_new_rend_pipe_desc_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_new_rend_pipe_desc_async_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_new_rend_pipe_desc_opts_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_new_rend_pipe_desc_opts_async_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_new_texture_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_new_sampler_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_new_cmdqueue_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_new_cmdqueue_cnt_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_new_dynlib_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_new_dynlib_url_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_new_binarch_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_new_accel_struct_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_new_accel_struct_sz_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_new_counter_buf_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_new_intersect_tbl_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_new_vis_fn_tbl_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_new_stitched_lib_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_new_stitched_lib_async_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_cq_cmdbuf_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_cq_cmdbuf_unret_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_cb_comp_enc_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_cb_comp_enc_desc_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_cb_comp_enc_disp_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_cb_rend_enc_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_cb_present_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_cb_present_at_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_cb_present_after_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_cenc_set_pipe_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_cenc_set_tex_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_cenc_set_texs_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_cenc_set_samp_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_cenc_set_samp_lod_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_cenc_set_samps_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_cenc_set_samps_lod_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_cenc_set_buf_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_cenc_set_buf_off_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_cenc_set_bufs_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_cenc_set_bytes_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_renc_set_pipe_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_renc_set_ftex_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_renc_set_ftexs_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_renc_set_fsamp_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_renc_set_fsamp_lod_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_renc_set_fsamps_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_renc_set_fsamps_lod_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_renc_set_fbuf_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_renc_set_fbuf_off_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_renc_set_fbufs_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_renc_set_fbytes_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_renc_set_vtex_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_renc_set_vtexs_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_renc_set_vsamp_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_renc_set_vsamp_lod_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_renc_set_vsamps_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_renc_set_vsamps_lod_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_renc_set_vbuf_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_renc_set_vbuf_off_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_renc_set_vbufs_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_renc_set_vbytes_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_opts_langver_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_opts_set_langver_imps = NULL;
static CFMutableDictionaryRef s_mtl_orig_opts_copy_zone_imps = NULL;
static CFMutableSetRef s_mtl_swizzled_classes = NULL;
static CFMutableSetRef s_mtl_cb_enc_swizzled_classes = NULL;
#define PS_MTL_SWIZZLED_FAST_SLOTS 256U
static _Atomic(uintptr_t) s_mtl_swizzled_fast[PS_MTL_SWIZZLED_FAST_SLOTS];

static ps_imp_inline_cache_t s_mtl_cache_supports_family = {0};
static ps_imp_inline_cache_t s_mtl_cache_supports_fset = {0};
static ps_imp_inline_cache_t s_mtl_cache_new_comp_pipe_fn = {0};
static ps_imp_inline_cache_t s_mtl_cache_new_comp_pipe_fn_async = {0};
static ps_imp_inline_cache_t s_mtl_cache_new_comp_pipe_fn_opts = {0};
static ps_imp_inline_cache_t s_mtl_cache_new_comp_pipe_fn_opts_async = {0};
static ps_imp_inline_cache_t s_mtl_cache_new_comp_pipe_desc = {0};
static ps_imp_inline_cache_t s_mtl_cache_new_comp_pipe_desc_async = {0};
static ps_imp_inline_cache_t s_mtl_cache_new_comp_pipe_desc_opts = {0};
static ps_imp_inline_cache_t s_mtl_cache_new_comp_pipe_desc_opts_async = {0};
static ps_imp_inline_cache_t s_mtl_cache_new_rend_pipe_desc = {0};
static ps_imp_inline_cache_t s_mtl_cache_new_rend_pipe_desc_async = {0};
static ps_imp_inline_cache_t s_mtl_cache_new_rend_pipe_desc_opts = {0};
static ps_imp_inline_cache_t s_mtl_cache_new_rend_pipe_desc_opts_async = {0};
static ps_imp_inline_cache_t s_mtl_cache_new_texture = {0};
static ps_imp_inline_cache_t s_mtl_cache_new_sampler = {0};
static ps_imp_inline_cache_t s_mtl_cache_new_cmdqueue = {0};
static ps_imp_inline_cache_t s_mtl_cache_new_cmdqueue_cnt = {0};
static ps_imp_inline_cache_t s_mtl_cache_cq_cmdbuf = {0};
static ps_imp_inline_cache_t s_mtl_cache_cq_cmdbuf_unret = {0};
static ps_imp_inline_cache_t s_mtl_cache_cb_comp_enc = {0};
static ps_imp_inline_cache_t s_mtl_cache_cb_comp_enc_desc = {0};
static ps_imp_inline_cache_t s_mtl_cache_cb_comp_enc_disp = {0};
static ps_imp_inline_cache_t s_mtl_cache_cb_rend_enc = {0};
static ps_imp_inline_cache_t s_mtl_cache_cb_present = {0};
static ps_imp_inline_cache_t s_mtl_cache_cb_present_at = {0};
static ps_imp_inline_cache_t s_mtl_cache_cb_present_after = {0};
static ps_imp_inline_cache_t s_mtl_cache_cenc_set_pipe = {0};
static ps_imp_inline_cache_t s_mtl_cache_cenc_set_tex = {0};
static ps_imp_inline_cache_t s_mtl_cache_cenc_set_texs = {0};
static ps_imp_inline_cache_t s_mtl_cache_cenc_set_samp = {0};
static ps_imp_inline_cache_t s_mtl_cache_cenc_set_samp_lod = {0};
static ps_imp_inline_cache_t s_mtl_cache_cenc_set_samps = {0};
static ps_imp_inline_cache_t s_mtl_cache_cenc_set_samps_lod = {0};
static ps_imp_inline_cache_t s_mtl_cache_cenc_set_buf = {0};
static ps_imp_inline_cache_t s_mtl_cache_cenc_set_buf_off = {0};
static ps_imp_inline_cache_t s_mtl_cache_cenc_set_bufs = {0};
static ps_imp_inline_cache_t s_mtl_cache_cenc_set_bytes = {0};
static ps_imp_inline_cache_t s_mtl_cache_renc_set_pipe = {0};
static ps_imp_inline_cache_t s_mtl_cache_renc_set_ftex = {0};
static ps_imp_inline_cache_t s_mtl_cache_renc_set_ftexs = {0};
static ps_imp_inline_cache_t s_mtl_cache_renc_set_fsamp = {0};
static ps_imp_inline_cache_t s_mtl_cache_renc_set_fsamp_lod = {0};
static ps_imp_inline_cache_t s_mtl_cache_renc_set_fsamps = {0};
static ps_imp_inline_cache_t s_mtl_cache_renc_set_fsamps_lod = {0};
static ps_imp_inline_cache_t s_mtl_cache_renc_set_fbuf = {0};
static ps_imp_inline_cache_t s_mtl_cache_renc_set_fbuf_off = {0};
static ps_imp_inline_cache_t s_mtl_cache_renc_set_fbufs = {0};
static ps_imp_inline_cache_t s_mtl_cache_renc_set_fbytes = {0};
static ps_imp_inline_cache_t s_mtl_cache_renc_set_vtex = {0};
static ps_imp_inline_cache_t s_mtl_cache_renc_set_vtexs = {0};
static ps_imp_inline_cache_t s_mtl_cache_renc_set_vsamp = {0};
static ps_imp_inline_cache_t s_mtl_cache_renc_set_vsamp_lod = {0};
static ps_imp_inline_cache_t s_mtl_cache_renc_set_vsamps = {0};
static ps_imp_inline_cache_t s_mtl_cache_renc_set_vsamps_lod = {0};
static ps_imp_inline_cache_t s_mtl_cache_renc_set_vbuf = {0};
static ps_imp_inline_cache_t s_mtl_cache_renc_set_vbuf_off = {0};
static ps_imp_inline_cache_t s_mtl_cache_renc_set_vbufs = {0};
static ps_imp_inline_cache_t s_mtl_cache_renc_set_vbytes = {0};
static ps_imp_inline_cache_t s_mtl_cache_argenc_set_buf = {0};
static ps_imp_inline_cache_t s_mtl_cache_argenc_set_buf_arr = {0};
static ps_imp_inline_cache_t s_mtl_cache_argenc_set_samp = {0};
static ps_imp_inline_cache_t s_mtl_cache_argenc_set_samps = {0};
static ps_imp_inline_cache_t s_mtl_cache_argenc_set_tex = {0};
static ps_imp_inline_cache_t s_mtl_cache_argenc_set_texs = {0};
static ps_imp_inline_cache_t s_mtl_cache_argenc_set_dbuf = {0};
static ps_imp_inline_cache_t s_mtl_cache_argenc_set_dbufs = {0};
static ps_imp_inline_cache_t s_mtl_cache_argenc_set_rpipe = {0};
static ps_imp_inline_cache_t s_mtl_cache_argenc_set_rpipes = {0};
static ps_imp_inline_cache_t s_mtl_cache_argenc_set_cpipe = {0};
static ps_imp_inline_cache_t s_mtl_cache_argenc_set_cpipes = {0};

static _Atomic uint32_t s_mtl_has_32f_arg_buffers = 0U;

static inline BOOL ps_mtl_needs_32f_emulation(void) {
    return pt_is_bypass_enabled() &&
           (pt_is_compat13_7_active() || pt_get_spoofed_max_apple_gpu_family() < 1007);
}
static const char kPSMTLCompileOptionsExplicitLangVerKey = 0;
static const char kPSMTLTextureIs32FKey = 0;
static const char kPSMTLSamplerNearestFallbackKey = 0;
static const char kPSMTLEncoderStateKey = 0;
static const char kPSMTLLibrary32FInfoKey = 0;
static const char kPSMTLFunction32FInfoKey = 0;
static const char kPSMTLPipeline32FInfoKey = 0;
static const char kPSMTLArgBuffer32FInfoKey = 0;
static const char kPSMTLArgEncoderStateKey = 0;

static inline BOOL ps_mtl_is_32f_float_format(NSUInteger pf) {
    // 55: R32Float, 105: RG32Float, 125: RGBA32Float, 252: Depth32Float, 260: Depth32Float_Stencil8
    return (pf == 55U || pf == 105U || pf == 125U || pf == 252U || pf == 260U);
}

typedef NSUInteger (*ps_mtl_pf_imp_t)(id, SEL);
typedef struct {
    _Atomic(uintptr_t) cls;
    _Atomic(uintptr_t) imp;
} ps_mtl_pf_cache_slot_t;
#define PS_MTL_PF_CACHE_SLOTS 16U
static ps_mtl_pf_cache_slot_t s_mtl_pf_cache[PS_MTL_PF_CACHE_SLOTS] = {{0}};
static os_unfair_lock s_mtl_pf_cache_lock = OS_UNFAIR_LOCK_INIT;

static inline BOOL ps_mtl_texture_is_32f(id tex) {
    if (tex == nil) {
        return NO;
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
                    NSUInteger pf = ((ps_mtl_pf_imp_t)(const void *)ival)(tex, @selector(pixelFormat));
                    return ps_mtl_is_32f_float_format(pf);
                }
                if ([tex respondsToSelector:@selector(pixelFormat)]) {
                    NSUInteger pf = ((ps_mtl_pf_imp_t)objc_msgSend)(tex, @selector(pixelFormat));
                    return ps_mtl_is_32f_float_format(pf);
                }
                if (objc_getAssociatedObject(tex, &kPSMTLTextureIs32FKey) != nil) {
                    return YES;
                }
                return NO;
            }
        }
        IMP imp = NULL;
        if ([cls instancesRespondToSelector:@selector(pixelFormat)]) {
            imp = class_getMethodImplementation(cls, @selector(pixelFormat));
        }
        os_unfair_lock_lock(&s_mtl_pf_cache_lock);
        BOOL inserted = NO;
        for (size_t probe = 0; probe < PS_MTL_PF_CACHE_SLOTS; probe++) {
            size_t idx = (slot + probe) & (PS_MTL_PF_CACHE_SLOTS - 1U);
            uintptr_t cur = atomic_load_explicit(&s_mtl_pf_cache[idx].cls, memory_order_relaxed);
            if (cur == cval) {
                inserted = YES;
                break;
            }
            if (cur == 0U) {
                atomic_store_explicit(&s_mtl_pf_cache[idx].imp,
                                      (uintptr_t)(const void *)imp, memory_order_relaxed);
                atomic_store_explicit(&s_mtl_pf_cache[idx].cls, cval, memory_order_release);
                inserted = YES;
                break;
            }
        }
        os_unfair_lock_unlock(&s_mtl_pf_cache_lock);
        (void)inserted;
        if (imp != NULL) {
            NSUInteger pf = ((ps_mtl_pf_imp_t)(const void *)imp)(tex, @selector(pixelFormat));
            return ps_mtl_is_32f_float_format(pf);
        }
        if ([tex respondsToSelector:@selector(pixelFormat)]) {
            NSUInteger pf = ((ps_mtl_pf_imp_t)objc_msgSend)(tex, @selector(pixelFormat));
            return ps_mtl_is_32f_float_format(pf);
        }
    }
    if (objc_getAssociatedObject(tex, &kPSMTLTextureIs32FKey) != nil) {
        return YES;
    }
    return NO;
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

static PSMTLIfState pt_mtl_eval_compat13_expr(NSString *expr) {
    if (expr == nil) {
        return PSMTLIfStateUnknown;
    }
    NSString *s = [expr stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    // Strip matching outer parentheses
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

    // Split top-level '||' (lowest precedence)
    {
        int depth = 0;
        for (NSUInteger i = 0; i + 1 < s.length; i++) {
            unichar ch = [s characterAtIndex:i];
            if (ch == '(') depth++;
            else if (ch == ')') { if (depth > 0) depth--; }
            else if (depth == 0 && ch == '|' && [s characterAtIndex:i + 1] == '|') {
                PSMTLIfState lhs = pt_mtl_eval_compat13_expr([s substringToIndex:i]);
                PSMTLIfState rhs = pt_mtl_eval_compat13_expr([s substringFromIndex:i + 2]);
                if (lhs == PSMTLIfStateActive || rhs == PSMTLIfStateActive) {
                    return PSMTLIfStateActive;
                }
                if (lhs == PSMTLIfStateInactive && rhs == PSMTLIfStateInactive) {
                    return PSMTLIfStateInactive;
                }
                return PSMTLIfStateUnknown;
            }
        }
    }
    // Split top-level '&&'
    {
        int depth = 0;
        for (NSUInteger i = 0; i + 1 < s.length; i++) {
            unichar ch = [s characterAtIndex:i];
            if (ch == '(') depth++;
            else if (ch == ')') { if (depth > 0) depth--; }
            else if (depth == 0 && ch == '&' && [s characterAtIndex:i + 1] == '&') {
                PSMTLIfState lhs = pt_mtl_eval_compat13_expr([s substringToIndex:i]);
                PSMTLIfState rhs = pt_mtl_eval_compat13_expr([s substringFromIndex:i + 2]);
                if (lhs == PSMTLIfStateInactive || rhs == PSMTLIfStateInactive) {
                    return PSMTLIfStateInactive;
                }
                if (lhs == PSMTLIfStateActive && rhs == PSMTLIfStateActive) {
                    return PSMTLIfStateActive;
                }
                return PSMTLIfStateUnknown;
            }
        }
    }

    // Unary '!'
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

    // Evaluate simple comparisons against __METAL_VERSION__ (220 under compat13_7)
    static const char * const kOps[] = { ">=", "<=", "==", "!=", ">", "<" };
    for (size_t k = 0; k < sizeof(kOps) / sizeof(kOps[0]); k++) {
        NSString *op = [NSString stringWithUTF8String:kOps[k]];
        NSRange r = [compact rangeOfString:op];
        if (r.location != NSNotFound) {
            NSString *lhsStr = [compact substringToIndex:r.location];
            NSString *rhsStr = [compact substringFromIndex:r.location + r.length];
            long long lhsVal = 0, rhsVal = 0;
            BOOL lhsKnown = NO, rhsKnown = NO;
            if ([lhsStr isEqualToString:@"__METAL_VERSION__"]) {
                lhsVal = 220;
                lhsKnown = YES;
            } else {
                lhsKnown = pt_mtl_parse_strict_integer(lhsStr, &lhsVal);
            }
            if ([rhsStr isEqualToString:@"__METAL_VERSION__"]) {
                rhsVal = 220;
                rhsKnown = YES;
            } else {
                rhsKnown = pt_mtl_parse_strict_integer(rhsStr, &rhsVal);
            }
            if (lhsKnown && rhsKnown) {
                BOOL result = NO;
                if (k == 0) result = (lhsVal >= rhsVal);
                else if (k == 1) result = (lhsVal <= rhsVal);
                else if (k == 2) result = (lhsVal == rhsVal);
                else if (k == 3) result = (lhsVal != rhsVal);
                else if (k == 4) result = (lhsVal > rhsVal);
                else result = (lhsVal < rhsVal);
                return result ? PSMTLIfStateActive : PSMTLIfStateInactive;
            }
            return PSMTLIfStateUnknown;
        }
    }

    return PSMTLIfStateUnknown;
}

static NSString *pt_mtl_strip_comments_and_inactive_guard_blocks(NSString *source) {
    if (source == nil || source.length == 0U) {
        return source;
    }
    // Pass 1: blank comments (//... and /*...*/) while preserving '\n' for exact line:col diagnostics
    NSString *masked = pt_mtl_mask_comments_preserving_offsets(source);

    // Pass 2: blank inactive preprocessor branches using a 3-state (Active/Inactive/Unknown) stack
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
            if ([afterHash hasPrefix:@"ifdef"] &&
                (afterHash.length == 5 || [ws characterIsMember:[afterHash characterAtIndex:5]])) {
                NSString *sym = [[afterHash substringFromIndex:5] stringByTrimmingCharactersInSet:ws];
                NSRange sp = [sym rangeOfCharacterFromSet:ws];
                if (sp.location != NSNotFound) sym = [sym substringToIndex:sp.location];
                PSMTLIfState st = PSMTLIfStateUnknown;
                if ([sym isEqualToString:@"__METAL_MACOS__"]) st = PSMTLIfStateInactive;
                else if ([sym isEqualToString:@"__METAL_IOS__"]) st = PSMTLIfStateActive;
                if (stackDepth < 128U) {
                    ifStack[stackDepth++] = (PSMTLIfFrame){ st, (st == PSMTLIfStateActive), (st == PSMTLIfStateUnknown) };
                } else {
                    overflowDepth++;
                }
                [outLines addObject:line];
                continue;
            }
            if ([afterHash hasPrefix:@"ifndef"] &&
                (afterHash.length == 6 || [ws characterIsMember:[afterHash characterAtIndex:6]])) {
                NSString *sym = [[afterHash substringFromIndex:6] stringByTrimmingCharactersInSet:ws];
                NSRange sp = [sym rangeOfCharacterFromSet:ws];
                if (sp.location != NSNotFound) sym = [sym substringToIndex:sp.location];
                PSMTLIfState st = PSMTLIfStateUnknown;
                if ([sym isEqualToString:@"__METAL_MACOS__"]) st = PSMTLIfStateActive;
                else if ([sym isEqualToString:@"__METAL_IOS__"]) st = PSMTLIfStateInactive;
                if (stackDepth < 128U) {
                    ifStack[stackDepth++] = (PSMTLIfFrame){ st, (st == PSMTLIfStateActive), (st == PSMTLIfStateUnknown) };
                } else {
                    overflowDepth++;
                }
                [outLines addObject:line];
                continue;
            }
            if ([afterHash hasPrefix:@"if"] &&
                (afterHash.length == 2 || [ws characterIsMember:[afterHash characterAtIndex:2]] || [afterHash characterAtIndex:2] == '(' || [afterHash characterAtIndex:2] == '!')) {
                NSString *expr = [afterHash substringFromIndex:2];
                PSMTLIfState st = pt_mtl_eval_compat13_expr(expr);
                if (stackDepth < 128U) {
                    ifStack[stackDepth++] = (PSMTLIfFrame){ st, (st == PSMTLIfStateActive), (st == PSMTLIfStateUnknown) };
                } else {
                    overflowDepth++;
                }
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

static BOOL pt_mtl_should_reject_source_for_compat13(NSString *source, id options, NSError **outError) {
    if (!pt_is_bypass_enabled() || !pt_is_compat13_7_active()) {
        return NO;
    }
    BOOL reject = NO;
    if (options != nil) {
        NSNumber *explicitVer = objc_getAssociatedObject(options, &kPSMTLCompileOptionsExplicitLangVerKey);
        if (explicitVer != nil) {
            if (explicitVer.unsignedIntegerValue > ((2U << 16) | 2U)) {
                reject = YES;
            }
        } else {
            os_unfair_lock_lock(&s_mtl_swizzle_lock);
            BOOL hasOptsSetterHook = (s_mtl_orig_opts_set_langver_imps != NULL);
            os_unfair_lock_unlock(&s_mtl_swizzle_lock);
            if (!hasOptsSetterHook) {
                SEL langSel = sel_registerName("languageVersion");
                if ([options respondsToSelector:langSel]) {
                    NSUInteger langVer = ((NSUInteger (*)(id, SEL))objc_msgSend)(options, langSel);
                    NSUInteger defaultVer = pt_mtl_default_compile_language_version();
                    if (langVer > ((2U << 16) | 2U) && (defaultVer == 0 || langVer != defaultVer)) {
                        reject = YES;
                    }
                }
            }
        }
    }
    NSString *effectiveSource = nil;
    NSRange baryRange = NSMakeRange(NSNotFound, 0);
    if (!reject && source != nil && [source isKindOfClass:[NSString class]] &&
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
                NSRange symRange = [effectiveSource rangeOfString:@"simdgroup_multiply_accumulate"];
                NSRange rtSymRange = [effectiveSource rangeOfString:@"raytracing::intersector"];
                if (symRange.location != NSNotFound) {
                    NSUInteger line = 1, col = 1;
                    pt_mtl_line_and_col_for_location(effectiveSource, symRange.location, &line, &col);
                    msg = [NSString stringWithFormat:
                           @"program_source:%lu:%lu: error: use of undeclared identifier 'simdgroup_multiply_accumulate'",
                           (unsigned long)line, (unsigned long)col];
                } else if (rtSymRange.location != NSNotFound) {
                    NSUInteger line = 1, col = 1;
                    pt_mtl_line_and_col_for_location(effectiveSource, rtSymRange.location, &line, &col);
                    msg = [NSString stringWithFormat:
                           @"program_source:%lu:%lu: error: use of undeclared identifier 'raytracing'",
                           (unsigned long)line, (unsigned long)col];
                } else if (baryRange.location != NSNotFound) {
                    NSUInteger line = 1, col = 1;
                    pt_mtl_line_and_col_for_location(effectiveSource, baryRange.location, &line, &col);
                    msg = [NSString stringWithFormat:
                           @"program_source:%lu:%lu: error: unknown attribute 'barycentric_coord'",
                           (unsigned long)line, (unsigned long)col];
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
        if (flOff >= 40ULL && flOff + 4ULL <= (uint64_t)len && flSize >= 4ULL) {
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

static BOOL pt_mtl_should_reject_metallib_dispatch_data_for_compat13(id dataObj, NSError **outError) {
    if (!pt_is_bypass_enabled() || !pt_is_compat13_7_active() || dataObj == nil) {
        return NO;
    }
    dispatch_data_t ddata = (dispatch_data_t)dataObj;
    size_t total = dispatch_data_get_size(ddata);
    if (total < 40U) {
        return NO;
    }
    // Copy header (40 bytes) first to determine exact metadata extent
    uint8_t hdr[40];
    uint8_t *hdrPtr = hdr;
    size_t hdrLen = sizeof(hdr);
    __block size_t copied = 0;
    dispatch_data_apply(ddata, ^bool(dispatch_data_t region, size_t offset, const void *buffer, size_t size) {
        (void)region;
        if (offset >= hdrLen) {
            return false;
        }
        size_t take = size;
        if (offset + take > hdrLen) {
            take = hdrLen - offset;
        }
        memcpy(hdrPtr + offset, buffer, take);
        if (offset + take > copied) {
            copied = offset + take;
        }
        return copied < hdrLen;
    });
    if (copied < sizeof(hdr) || memcmp(hdr, "MTLB", 4) != 0) {
        return NO;
    }
    if (hdr[10] == 2U) {
        return pt_mtl_should_reject_metallib_bytes_for_compat13(hdr, sizeof(hdr), outError);
    }
    uint64_t flOff = pt_mtl_read_le64(hdr + 24);
    uint64_t flSize = pt_mtl_read_le64(hdr + 32);
    size_t need = sizeof(hdr);
    if (flOff >= 40ULL && flOff < (uint64_t)total && flSize <= (2ULL * 1024ULL * 1024ULL)) {
        uint64_t end = flOff + 4ULL + flSize;
        if (end > (uint64_t)total) end = (uint64_t)total;
        if (end <= (2ULL * 1024ULL * 1024ULL)) {
            need = (size_t)end;
        }
    }
    uint8_t *buf = malloc(need);
    if (buf == NULL) {
        return NO;
    }
    __block size_t got = 0;
    dispatch_data_apply(ddata, ^bool(dispatch_data_t region, size_t offset, const void *buffer, size_t size) {
        (void)region;
        if (offset >= need) {
            return false;
        }
        size_t take = size;
        if (offset + take > need) {
            take = need - offset;
        }
        memcpy(buf + offset, buffer, take);
        if (offset + take > got) {
            got = offset + take;
        }
        return got < need;
    });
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
    uint64_t flOff = pt_mtl_read_le64(hdr + 24);
    uint64_t flSize = pt_mtl_read_le64(hdr + 32);
    size_t need = sizeof(hdr);
    if (flOff >= 40ULL && flOff < total && flSize <= (2ULL * 1024ULL * 1024ULL)) {
        uint64_t end = flOff + 4ULL + flSize;
        if (end > total) end = total;
        if (end <= (2ULL * 1024ULL * 1024ULL)) {
            need = (size_t)end;
        }
    }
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
    if ([source hasPrefix:@"#undef __METAL_MACOS__\n"]) {
        return source;
    }
    return [@"#undef __METAL_MACOS__\n#define __METAL_IOS__ 1\n#line 1\n" stringByAppendingString:source];
}

static NSString *pt_mtl_rewrite_source_for_apple5_32f(NSString *source, const void *caller) {
    if (source == nil || ![source isKindOfClass:[NSString class]] ||
        !pt_is_bypass_enabled() ||
        ps_is_effective_system_or_playtools_caller(caller) ||
        (!pt_is_compat13_7_active() && pt_get_spoofed_max_apple_gpu_family() >= 1007) ||
        ![source containsString:@"<float"] ||
        ![source containsString:@"constexpr"] ||
        ![source containsString:@"linear"]) {
        return nil;
    }
    static NSRegularExpression *s_constexprSamplerRegex = nil;
    static NSRegularExpression *s_linearFilterRegex = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        s_constexprSamplerRegex = [NSRegularExpression
            regularExpressionWithPattern:@"constexpr\\s+sampler\\b[^;]*;"
                                 options:NSRegularExpressionDotMatchesLineSeparators
                                   error:nil];
        s_linearFilterRegex = [NSRegularExpression
            regularExpressionWithPattern:@"\\b(min_filter|mag_filter|filter)\\s*::\\s*linear\\b"
                                 options:0
                                   error:nil];
    });
    if (s_constexprSamplerRegex == nil || s_linearFilterRegex == nil) {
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
        for (NSInteger j = (NSInteger)filterMatches.count - 1; j >= 0; j--) {
            NSTextCheckingResult *fm = filterMatches[(NSUInteger)j];
            NSRange filterKindRange = [fm rangeAtIndex:1];
            if (filterKindRange.location == NSNotFound) {
                continue;
            }
            NSString *filterKind = [maskedDecl substringWithRange:filterKindRange];
            NSRange absRange = NSMakeRange(declRange.location + fm.range.location, fm.range.length);
            if (rewritten == nil) {
                rewritten = [source mutableCopy];
            }
            [rewritten replaceCharactersInRange:absRange withString:[filterKind stringByAppendingString:@"::nearest"]];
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
        if (pt_is_compat13_7_active()) {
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
                    ((void (*)(id, SEL, NSUInteger))objc_msgSend)(finalOptions, setLangSel, ((2U << 16) | 2U));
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
    if (compileOptions != nil && [compileOptions respondsToSelector:@selector(copy)]) {
        info->_compileOptionsCopy = [compileOptions copy];
    }
    objc_setAssociatedObject(library, &kPSMTLLibrary32FInfoKey, info, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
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
        s_q = dispatch_queue_create("app.makedie.PlayTools.metallibCacheIO", DISPATCH_QUEUE_SERIAL);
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
    pt_enter_internal_scope();
    struct stat st;
    if (stat(cpath, &st) != 0 || st.st_size <= 0 || st.st_size > (off_t)(64U * 1024U * 1024U)) {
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
        1ULL,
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

    NSData *patchedData = [[NSData alloc] initWithBytesNoCopy:patched
                                                       length:patchedLen
                                                  deallocator:^(void *mem, NSUInteger length) {
                                                      (void)length;
                                                      free(mem);
                                                  }];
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
    if (device == nil || ddataObj == nil ||
        !pt_is_bypass_enabled() ||
        (!pt_is_compat13_7_active() && pt_get_spoofed_max_apple_gpu_family() >= 1007)) {
        return;
    }
    dispatch_data_t ddata = (dispatch_data_t)ddataObj;
    size_t total = dispatch_data_get_size(ddata);
    if (total == 0U || total > (64U * 1024U * 1024U)) {
        return;
    }
    const void *mappedPtr = NULL;
    size_t mappedSize = 0U;
    dispatch_data_t contig = dispatch_data_create_map(ddata, &mappedPtr, &mappedSize);
    if (contig == nil || mappedPtr == NULL || mappedSize == 0U || mappedSize > (64U * 1024U * 1024U)) {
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
    NSData *patchedData = [[NSData alloc] initWithBytesNoCopy:patched
                                                       length:patchedLen
                                                  deallocator:^(void *mem, NSUInteger length) {
                                                      (void)length;
                                                      free(mem);
                                                  }];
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
    if (device == nil || path.length == 0 ||
        !pt_is_bypass_enabled() ||
        (!pt_is_compat13_7_active() && pt_get_spoofed_max_apple_gpu_family() >= 1007)) {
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
        if (sret == 0 && st.st_size > 0 && st.st_size <= (off_t)(64U * 1024U * 1024U)) {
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
    if (constantValues != nil && [constantValues respondsToSelector:@selector(copy)]) {
        info->_constantValuesCopy = [constantValues copy];
    }
    objc_setAssociatedObject(fn, &kPSMTLFunction32FInfoKey, info, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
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
    if (fnInfo == nil) {
        return;
    }
    PSMTLPipeline32FInfo *info = [[PSMTLPipeline32FInfo alloc] init];
    info->_device = device;
    info->_isRender = NO;
    info->_computeFnInfo = fnInfo;
    if (descriptor != nil && [descriptor respondsToSelector:@selector(copy)]) {
        info->_descriptorCopy = [descriptor copy];
    }
    info->_hasOptions = hasOptions;
    info->_options = options;
    objc_setAssociatedObject(pipeline, &kPSMTLPipeline32FInfoKey, info, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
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
    if (vInfo == nil && fInfo == nil) {
        return;
    }
    PSMTLPipeline32FInfo *info = [[PSMTLPipeline32FInfo alloc] init];
    info->_device = device;
    info->_isRender = YES;
    info->_vertexFnInfo = vInfo;
    info->_fragmentFnInfo = fInfo;
    if ([descriptor respondsToSelector:@selector(copy)]) {
        info->_descriptorCopy = [descriptor copy];
    }
    info->_hasOptions = hasOptions;
    info->_options = options;
    objc_setAssociatedObject(pipeline, &kPSMTLPipeline32FInfoKey, info, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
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
    CFMutableDictionaryRef dict = (stage == PSMTLEncoderStageCompute)
        ? s_mtl_orig_cenc_set_pipe_imps
        : s_mtl_orig_renc_set_pipe_imps;
    ps_imp_inline_cache_t *cache = (stage == PSMTLEncoderStageCompute)
        ? &s_mtl_cache_cenc_set_pipe
        : &s_mtl_cache_renc_set_pipe;
    SEL sel = (stage == PSMTLEncoderStageCompute)
        ? sel_registerName("setComputePipelineState:")
        : sel_registerName("setRenderPipelineState:");
    if (dict == NULL) {
        return;
    }
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, dict, cache, encoder, &pushed);
    if (origIMP != NULL) {
        @try {
            ((void (*)(id, SEL, id))origIMP)(encoder, sel, pipelineToBind);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
}

static void ps_mtl_encoder_apply_sampler(id encoder,
                                         PSMTLEncoderStage stage,
                                         NSUInteger index,
                                         PSMTLSamplerBindEntry *entry,
                                         id samplerToBind) {
    if (encoder == nil || entry == nil) {
        return;
    }
    CFMutableDictionaryRef dict = NULL;
    ps_imp_inline_cache_t *cache = NULL;
    SEL sel = NULL;
    if (stage == PSMTLEncoderStageCompute) {
        dict = entry->_hasLod ? s_mtl_orig_cenc_set_samp_lod_imps : s_mtl_orig_cenc_set_samp_imps;
        cache = entry->_hasLod ? &s_mtl_cache_cenc_set_samp_lod : &s_mtl_cache_cenc_set_samp;
        sel = entry->_hasLod ? sel_registerName("setSamplerState:lodMinClamp:lodMaxClamp:atIndex:")
                             : sel_registerName("setSamplerState:atIndex:");
    } else if (stage == PSMTLEncoderStageFragment) {
        dict = entry->_hasLod ? s_mtl_orig_renc_set_fsamp_lod_imps : s_mtl_orig_renc_set_fsamp_imps;
        cache = entry->_hasLod ? &s_mtl_cache_renc_set_fsamp_lod : &s_mtl_cache_renc_set_fsamp;
        sel = entry->_hasLod ? sel_registerName("setFragmentSamplerState:lodMinClamp:lodMaxClamp:atIndex:")
                             : sel_registerName("setFragmentSamplerState:atIndex:");
    } else if (stage == PSMTLEncoderStageVertex) {
        dict = entry->_hasLod ? s_mtl_orig_renc_set_vsamp_lod_imps : s_mtl_orig_renc_set_vsamp_imps;
        cache = entry->_hasLod ? &s_mtl_cache_renc_set_vsamp_lod : &s_mtl_cache_renc_set_vsamp;
        sel = entry->_hasLod ? sel_registerName("setVertexSamplerState:lodMinClamp:lodMaxClamp:atIndex:")
                             : sel_registerName("setVertexSamplerState:atIndex:");
    }
    if (dict == NULL || sel == NULL) {
        return;
    }
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, dict, cache, encoder, &pushed);
    if (origIMP != NULL) {
        @try {
            if (entry->_hasLod) {
                ((void (*)(id, SEL, id, float, float, NSUInteger))origIMP)(
                    encoder, sel, samplerToBind, entry->_lodMin, entry->_lodMax, index);
            } else {
                ((void (*)(id, SEL, id, NSUInteger))origIMP)(encoder, sel, samplerToBind, index);
            }
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
}

static void ps_mtl_encoder_apply_buffer(id encoder,
                                        PSMTLEncoderStage stage,
                                        NSUInteger index,
                                        PSMTLBufferBindEntry *entry,
                                        id bufferToBind) {
    if (encoder == nil || entry == nil) {
        return;
    }
    CFMutableDictionaryRef dict = NULL;
    ps_imp_inline_cache_t *cache = NULL;
    SEL sel = NULL;
    if (stage == PSMTLEncoderStageCompute) {
        dict = s_mtl_orig_cenc_set_buf_imps;
        cache = &s_mtl_cache_cenc_set_buf;
        sel = sel_registerName("setBuffer:offset:atIndex:");
    } else if (stage == PSMTLEncoderStageFragment) {
        dict = s_mtl_orig_renc_set_fbuf_imps;
        cache = &s_mtl_cache_renc_set_fbuf;
        sel = sel_registerName("setFragmentBuffer:offset:atIndex:");
    } else if (stage == PSMTLEncoderStageVertex) {
        dict = s_mtl_orig_renc_set_vbuf_imps;
        cache = &s_mtl_cache_renc_set_vbuf;
        sel = sel_registerName("setVertexBuffer:offset:atIndex:");
    }
    if (dict == NULL || sel == NULL) {
        return;
    }
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, dict, cache, encoder, &pushed);
    if (origIMP != NULL) {
        @try {
            ((void (*)(id, SEL, id, NSUInteger, NSUInteger))origIMP)(
                encoder, sel, bufferToBind, entry->_offset, index);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
}

static id ps_mtl_arg_buffer_sync_from_orig(id origBuffer, PSMTLArgBuffer32FInfo *binfo, int depth);

__attribute__((noinline))
static void ps_mtl_encoder_collect_and_apply_32f_switch(id encoder,
                                                        PSMTLEncoderBindingState *state,
                                                        PSMTLEncoderStage stage,
                                                        BOOL has32F) {
    PSMTLSamplerBindEntry *sampEntries[3 * PS_MTL_INLINE_SAMP_SLOTS];
    id sampTargets[3 * PS_MTL_INLINE_SAMP_SLOTS];
    PSMTLEncoderStage sampStages[3 * PS_MTL_INLINE_SAMP_SLOTS];
    NSUInteger sampIndices[3 * PS_MTL_INLINE_SAMP_SLOTS];
    NSUInteger inlineSampCount = 0U;
    NSMutableArray *overflowSampUpdates = nil;

    PSMTLBufferBindEntry *bufEntries[3 * PS_MTL_INLINE_BUF_SLOTS];
    PSMTLEncoderStage bufStages[3 * PS_MTL_INLINE_BUF_SLOTS];
    NSUInteger bufIndices[3 * PS_MTL_INLINE_BUF_SLOTS];
    NSUInteger inlineBufCount = 0U;
    NSMutableArray *overflowBufUpdates = nil;

    id currentPipeline = state->_currentPipeline;
    for (NSUInteger s = 0U; s < 3U; s++) {
        uint16_t smask = state->_samplerMask[s];
        while (smask != 0U) {
            unsigned bitIdx = (unsigned)__builtin_ctz((unsigned)smask);
            smask &= (uint16_t)(smask - 1U);
            PSMTLSamplerBindEntry *entry = state->_samplers[s][bitIdx];
            if (entry != nil) {
                id fallback = objc_getAssociatedObject(entry->_sampler, &kPSMTLSamplerNearestFallbackKey);
                id target = has32F ? (fallback ?: entry->_sampler) : entry->_sampler;
                if (target != nil) {
                    sampEntries[inlineSampCount] = entry;
                    sampTargets[inlineSampCount] = target;
                    sampStages[inlineSampCount] = (PSMTLEncoderStage)s;
                    sampIndices[inlineSampCount] = (NSUInteger)bitIdx;
                    inlineSampCount++;
                }
            }
        }
        uint32_t bmask = state->_bufferMask[s];
        while (bmask != 0U) {
            unsigned bitIdx = (unsigned)__builtin_ctz(bmask);
            bmask &= (bmask - 1U);
            PSMTLBufferBindEntry *entry = state->_buffers[s][bitIdx];
            if (entry != nil && entry->_buffer != nil) {
                bufEntries[inlineBufCount] = entry;
                bufStages[inlineBufCount] = (PSMTLEncoderStage)s;
                bufIndices[inlineBufCount] = (NSUInteger)bitIdx;
                inlineBufCount++;
            }
        }
    }
    if (state->_samplersOverflow != nil && state->_samplersOverflow.count > 0) {
        overflowSampUpdates = [NSMutableArray arrayWithCapacity:state->_samplersOverflow.count * 3];
        [state->_samplersOverflow enumerateKeysAndObjectsUsingBlock:^(NSNumber *key, PSMTLSamplerBindEntry *entry, BOOL *stop) {
            (void)stop;
            id fallback = objc_getAssociatedObject(entry->_sampler, &kPSMTLSamplerNearestFallbackKey);
            id target = has32F ? (fallback ?: entry->_sampler) : entry->_sampler;
            if (target != nil) {
                [overflowSampUpdates addObject:key];
                [overflowSampUpdates addObject:entry];
                [overflowSampUpdates addObject:target];
            }
        }];
    }
    if (state->_buffersOverflow != nil && state->_buffersOverflow.count > 0) {
        overflowBufUpdates = [NSMutableArray arrayWithCapacity:state->_buffersOverflow.count * 2];
        [state->_buffersOverflow enumerateKeysAndObjectsUsingBlock:^(NSNumber *key, PSMTLBufferBindEntry *entry, BOOL *stop) {
            (void)stop;
            if (entry->_buffer != nil) {
                [overflowBufUpdates addObject:key];
                [overflowBufUpdates addObject:entry];
            }
        }];
    }
    os_unfair_lock_unlock(&state->_lock);

    for (NSUInteger i = 0; i < inlineSampCount; i++) {
        ps_mtl_encoder_apply_sampler(encoder, sampStages[i], sampIndices[i], sampEntries[i], sampTargets[i]);
    }
    for (NSUInteger i = 0; i + 2 < overflowSampUpdates.count; i += 3) {
        uint64_t k = ((NSNumber *)overflowSampUpdates[i]).unsignedLongLongValue;
        PSMTLEncoderStage s = (PSMTLEncoderStage)((k >> 32) & 0xFULL);
        NSUInteger idx = (NSUInteger)(k & 0xFFFFFFFFULL);
        ps_mtl_encoder_apply_sampler(encoder, s, idx, overflowSampUpdates[i + 1], overflowSampUpdates[i + 2]);
    }
    for (NSUInteger i = 0; i < inlineBufCount; i++) {
        PSMTLBufferBindEntry *entry = bufEntries[i];
        PSMTLArgBuffer32FInfo *binfo = objc_getAssociatedObject(entry->_buffer, &kPSMTLArgBuffer32FInfoKey);
        BOOL useNearest = (binfo != nil) && (has32F || binfo->_contains32FTexture);
        id target = useNearest
            ? (ps_mtl_arg_buffer_sync_from_orig(entry->_buffer, binfo, 0) ?: entry->_buffer)
            : entry->_buffer;
        ps_mtl_encoder_apply_buffer(encoder, bufStages[i], bufIndices[i], entry, target);
    }
    for (NSUInteger i = 0; i + 1 < overflowBufUpdates.count; i += 2) {
        uint64_t k = ((NSNumber *)overflowBufUpdates[i]).unsignedLongLongValue;
        PSMTLEncoderStage s = (PSMTLEncoderStage)((k >> 32) & 0xFULL);
        NSUInteger idx = (NSUInteger)(k & 0xFFFFFFFFULL);
        PSMTLBufferBindEntry *entry = overflowBufUpdates[i + 1];
        PSMTLArgBuffer32FInfo *binfo = objc_getAssociatedObject(entry->_buffer, &kPSMTLArgBuffer32FInfoKey);
        BOOL useNearest = (binfo != nil) && (has32F || binfo->_contains32FTexture);
        id target = useNearest
            ? (ps_mtl_arg_buffer_sync_from_orig(entry->_buffer, binfo, 0) ?: entry->_buffer)
            : entry->_buffer;
        ps_mtl_encoder_apply_buffer(encoder, s, idx, entry, target);
    }
    if (currentPipeline != nil) {
        PSMTLPipeline32FInfo *pinfo = objc_getAssociatedObject(currentPipeline, &kPSMTLPipeline32FInfoKey);
        if (pinfo != nil) {
            id targetPipeline = has32F ? ([pinfo nearestPipeline] ?: currentPipeline) : currentPipeline;
            ps_mtl_encoder_apply_pipeline(encoder, stage, targetPipeline);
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
    BOOL had32F = (state->_tex32FCount > 0U);
    for (NSUInteger i = 0; i < range.length; i++) {
        id tex = (textures != NULL) ? textures[i] : nil;
        BOOL is32F = ps_mtl_texture_is_32f(tex);
        NSUInteger idx = range.location + i;
        if (idx < PS_MTL_INLINE_TEX_SLOTS) {
            uint64_t bit = (1ULL << (idx & 63U));
            uint64_t *word = &state->_tex32FMask[stageIdx][idx >> 6U];
            BOOL wasSet = ((*word & bit) != 0ULL);
            if (is32F) {
                if (!wasSet) {
                    *word |= bit;
                    state->_tex32FCount++;
                }
            } else if (wasSet) {
                *word &= ~bit;
                state->_tex32FCount--;
            }
        } else {
            NSNumber *slotKey = @(ps_mtl_stage_slot_key(stage, idx));
            if (is32F) {
                if (state->_tex32FOverflow == nil) {
                    state->_tex32FOverflow = [[NSMutableSet alloc] init];
                }
                if (![state->_tex32FOverflow containsObject:slotKey]) {
                    [state->_tex32FOverflow addObject:slotKey];
                    state->_tex32FCount++;
                }
            } else if (state->_tex32FOverflow != nil && [state->_tex32FOverflow containsObject:slotKey]) {
                [state->_tex32FOverflow removeObject:slotKey];
                state->_tex32FCount--;
            }
        }
    }
    BOOL has32F = (state->_tex32FCount > 0U);
    BOOL switched32F = (had32F != has32F);
    if (switched32F) {
        ps_mtl_encoder_collect_and_apply_32f_switch(encoder, state, stage, has32F);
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
        encHas32F = (state->_tex32FCount > 0U);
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
        SEL sel = sel_registerName("setArgumentBuffer:startOffset:arrayElement:");
        BOOL pushed = NO;
        IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_argenc_set_buf_arr_imps, &s_mtl_cache_argenc_set_buf_arr, argEncoder, &pushed);
        if (origIMP != NULL) {
            @try {
                ((void (*)(id, SEL, id, NSUInteger, NSUInteger))origIMP)(
                    argEncoder, sel, targetBuffer, startOffset, arrayElement);
            } @finally {
                ps_pop_orig_imp_frame(pushed);
            }
        }
    } else {
        SEL sel = sel_registerName("setArgumentBuffer:offset:");
        BOOL pushed = NO;
        IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_argenc_set_buf_imps, &s_mtl_cache_argenc_set_buf, argEncoder, &pushed);
        if (origIMP != NULL) {
            @try {
                ((void (*)(id, SEL, id, NSUInteger))origIMP)(argEncoder, sel, targetBuffer, startOffset);
            } @finally {
                ps_pop_orig_imp_frame(pushed);
            }
        }
    }
}

static id ps_mtl_arg_buffer_sync_from_orig(id origBuffer, PSMTLArgBuffer32FInfo *binfo, int depth) {
    if (origBuffer == nil || binfo == nil || depth > 8) {
        return nil;
    }
    id nearest = nil;
    id argEncoder = nil;
    NSUInteger startOffset = 0;
    NSUInteger arrayElement = 0;
    BOOL hasArrayElement = NO;
    NSDictionary<NSNumber *, id> *samplers = nil;
    NSDictionary<NSNumber *, NSArray *> *buffers = nil;
    NSDictionary<NSNumber *, id> *renderPipes = nil;
    NSDictionary<NSNumber *, id> *computePipes = nil;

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
        argEncoder = binfo->_argEncoder;
        startOffset = binfo->_lastStartOffset;
        arrayElement = binfo->_lastArrayElement;
        hasArrayElement = binfo->_lastHasArrayElement;
        if (binfo->_encodedSamplersByIndex.count > 0) {
            samplers = [binfo->_encodedSamplersByIndex copy];
        }
        if (binfo->_encodedBuffersByIndex.count > 0) {
            buffers = [binfo->_encodedBuffersByIndex copy];
        }
        if (binfo->_encodedRenderPipelinesByIndex.count > 0) {
            renderPipes = [binfo->_encodedRenderPipelinesByIndex copy];
        }
        if (binfo->_encodedComputePipelinesByIndex.count > 0) {
            computePipes = [binfo->_encodedComputePipelinesByIndex copy];
        }
    }

    if (argEncoder != nil && (samplers.count > 0 || buffers.count > 0 || renderPipes.count > 0 || computePipes.count > 0)) {
        @synchronized (argEncoder) {
            PSMTLArgEncoderState *savedState = objc_getAssociatedObject(argEncoder, &kPSMTLArgEncoderStateKey);
            id savedOrigBuf = (savedState != nil) ? savedState->_origBuffer : nil;
            NSUInteger savedOff = (savedState != nil) ? savedState->_startOffset : 0U;
            NSUInteger savedElem = (savedState != nil) ? savedState->_arrayElement : 0U;
            BOOL savedHasElem = (savedState != nil) ? savedState->_hasArrayElement : NO;

            ps_mtl_arg_encoder_bind_orig_imp(argEncoder, nearest, startOffset, arrayElement, hasArrayElement);

            if (samplers.count > 0 && s_mtl_orig_argenc_set_samp_imps != NULL) {
                SEL sel = sel_registerName("setSamplerState:atIndex:");
                BOOL pushed = NO;
                IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_argenc_set_samp_imps, &s_mtl_cache_argenc_set_samp, argEncoder, &pushed);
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

            if (buffers.count > 0 && s_mtl_orig_argenc_set_dbuf_imps != NULL) {
                SEL sel = sel_registerName("setBuffer:offset:atIndex:");
                BOOL pushed = NO;
                IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_argenc_set_dbuf_imps, &s_mtl_cache_argenc_set_dbuf, argEncoder, &pushed);
                if (origIMP != NULL) {
                    @try {
                        [buffers enumerateKeysAndObjectsUsingBlock:^(NSNumber *idxNum, NSArray *pair, BOOL *stop) {
                            (void)stop;
                            if (pair.count < 2) {
                                return;
                            }
                            id nestedBuf = pair[0];
                            NSUInteger nestedOff = ((NSNumber *)pair[1]).unsignedIntegerValue;
                            PSMTLArgBuffer32FInfo *nestedInfo = (nestedBuf != nil && nestedBuf != origBuffer)
                                ? objc_getAssociatedObject(nestedBuf, &kPSMTLArgBuffer32FInfoKey)
                                : nil;
                            id targetNested = (nestedInfo != nil)
                                ? (ps_mtl_arg_buffer_sync_from_orig(nestedBuf, nestedInfo, depth + 1) ?: nestedBuf)
                                : nestedBuf;
                            ((void (*)(id, SEL, id, NSUInteger, NSUInteger))origIMP)(
                                argEncoder, sel, targetNested, nestedOff, idxNum.unsignedIntegerValue);
                        }];
                    } @finally {
                        ps_pop_orig_imp_frame(pushed);
                    }
                }
            }

            if (renderPipes.count > 0 && s_mtl_orig_argenc_set_rpipe_imps != NULL) {
                SEL sel = sel_registerName("setRenderPipelineState:atIndex:");
                BOOL pushed = NO;
                IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_argenc_set_rpipe_imps, &s_mtl_cache_argenc_set_rpipe, argEncoder, &pushed);
                if (origIMP != NULL) {
                    @try {
                        [renderPipes enumerateKeysAndObjectsUsingBlock:^(NSNumber *idxNum, id origPipe, BOOL *stop) {
                            (void)stop;
                            PSMTLPipeline32FInfo *pinfo = objc_getAssociatedObject(origPipe, &kPSMTLPipeline32FInfoKey);
                            id targetPipe = (pinfo != nil) ? ([pinfo nearestPipeline] ?: origPipe) : origPipe;
                            ((void (*)(id, SEL, id, NSUInteger))origIMP)(argEncoder, sel, targetPipe, idxNum.unsignedIntegerValue);
                        }];
                    } @finally {
                        ps_pop_orig_imp_frame(pushed);
                    }
                }
            }

            if (computePipes.count > 0 && s_mtl_orig_argenc_set_cpipe_imps != NULL) {
                SEL sel = sel_registerName("setComputePipelineState:atIndex:");
                BOOL pushed = NO;
                IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_argenc_set_cpipe_imps, &s_mtl_cache_argenc_set_cpipe, argEncoder, &pushed);
                if (origIMP != NULL) {
                    @try {
                        [computePipes enumerateKeysAndObjectsUsingBlock:^(NSNumber *idxNum, id origPipe, BOOL *stop) {
                            (void)stop;
                            PSMTLPipeline32FInfo *pinfo = objc_getAssociatedObject(origPipe, &kPSMTLPipeline32FInfoKey);
                            id targetPipe = (pinfo != nil) ? ([pinfo nearestPipeline] ?: origPipe) : origPipe;
                            ((void (*)(id, SEL, id, NSUInteger))origIMP)(argEncoder, sel, targetPipe, idxNum.unsignedIntegerValue);
                        }];
                    } @finally {
                        ps_pop_orig_imp_frame(pushed);
                    }
                }
            }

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
    PSMTLEncoderBindingState *state = ps_mtl_encoder_state(encoder, (fallback != nil));
    if (state == nil) {
        return sampler;
    }
    NSUInteger stageIdx = (stage <= PSMTLEncoderStageVertex) ? (NSUInteger)stage : 0U;
    BOOL has32F = NO;
    os_unfair_lock_lock(&state->_lock);
    if (fallback != nil) {
        PSMTLSamplerBindEntry *entry = [[PSMTLSamplerBindEntry alloc] init];
        entry->_sampler = sampler;
        entry->_hasLod = hasLod;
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
        has32F = (state->_tex32FCount > 0U);
    } else {
        if (index < PS_MTL_INLINE_SAMP_SLOTS) {
            state->_samplers[stageIdx][index] = nil;
            state->_samplerMask[stageIdx] &= (uint16_t)~(1U << index);
        } else if (state->_samplersOverflow != nil) {
            [state->_samplersOverflow removeObjectForKey:@(ps_mtl_stage_slot_key(stage, index))];
        }
    }
    os_unfair_lock_unlock(&state->_lock);
    return has32F ? fallback : sampler;
}

static int32_t pt_mtl_infer_host_apple_family_from_sysctl(void) {
    char brand[128] = {0};
    size_t len = sizeof(brand) - 1U;
    int rc = -1;
    pt_enter_internal_scope();
    rc = sysctlbyname("machdep.cpu.brand_string", brand, &len, NULL, 0);
    pt_leave_internal_scope();
    if (rc != 0 || brand[0] == '\0') {
        return 0;
    }
    if (strcasestr(brand, "Apple M1") != NULL) {
        return 1007;
    }
    if (strcasestr(brand, "Apple M2") != NULL) {
        return 1008;
    }
    if (strcasestr(brand, "Apple M3") != NULL ||
        strcasestr(brand, "Apple M4") != NULL ||
        strcasestr(brand, "Apple M5") != NULL) {
        return 1009;
    }
    return 0;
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
        if (cached > 0) {
            return cached;
        }
        int32_t inferred = pt_mtl_infer_host_apple_family_from_sysctl();
        if (inferred > 0) {
            os_unfair_lock_lock(&s_mtl_host_fam_lock);
            if (s_mtl_host_max_apple_family == 0) {
                s_mtl_host_max_apple_family = inferred;
            }
            cached = s_mtl_host_max_apple_family;
            os_unfair_lock_unlock(&s_mtl_host_fam_lock);
        }
        return cached;
    }
    SEL sel = sel_registerName("supportsFamily:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_supports_family_imps, dev, &pushed);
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
        int32_t inferred = pt_mtl_infer_host_apple_family_from_sysctl();
        if (inferred > 0) {
            os_unfair_lock_lock(&s_mtl_host_fam_lock);
            if (s_mtl_host_max_apple_family == 0) {
                s_mtl_host_max_apple_family = inferred;
            }
            cached = s_mtl_host_max_apple_family;
            os_unfair_lock_unlock(&s_mtl_host_fam_lock);
        }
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

static BOOL pt_mtl_effective_gpu_identity_override(id dev,
                                                   NSString **outName,
                                                   NSString **outArch,
                                                   const char **outArchCStr,
                                                   const char **outGen,
                                                   uint32_t *outCores) {
    int32_t profileFam = pt_get_spoofed_max_apple_gpu_family();
    int32_t hostFam = pt_mtl_host_max_apple_family(dev);
    if (hostFam <= 0 || hostFam >= profileFam) {
        return NO;
    }
    const pt_device_profile_t *prof = pt_get_active_device_profile();
    BOOL isIPad = (prof != NULL && prof->is_ipad);
    NSString *name = nil;
    NSString *arch = nil;
    const char *archCStr = NULL;
    const char *gen = NULL;
    uint32_t cores = 0;
    if (hostFam <= 1007) {
        if (isIPad) {
            name = @"Apple M1 GPU";
            arch = @"applegpu_g13g";
            archCStr = "applegpu_g13g";
            gen = "G13G";
            cores = 8U;
        } else {
            name = @"Apple A14 GPU";
            arch = @"applegpu_g13p";
            archCStr = "applegpu_g13p";
            gen = "G13P";
            cores = 4U;
        }
    } else if (hostFam == 1008) {
        if (isIPad) {
            name = @"Apple M2 GPU";
            arch = @"applegpu_g14g";
            archCStr = "applegpu_g14g";
            gen = "G14G";
            cores = 10U;
        } else {
            name = @"Apple A16 GPU";
            arch = @"applegpu_g15p";
            archCStr = "applegpu_g15p";
            gen = "G15P";
            cores = 5U;
        }
    } else if (hostFam == 1009) {
        if (isIPad) {
            name = @"Apple M3 GPU";
            arch = @"applegpu_g15g";
            archCStr = "applegpu_g15g";
            gen = "G15G";
            cores = 10U;
        } else {
            name = @"Apple A18 Pro GPU";
            arch = @"applegpu_g17p";
            archCStr = "applegpu_g17p";
            gen = "G17P";
            cores = 6U;
        }
    } else {
        return NO;
    }
    if (outName != NULL) *outName = name;
    if (outArch != NULL) *outArch = arch;
    if (outArchCStr != NULL) *outArchCStr = archCStr;
    if (outGen != NULL) *outGen = gen;
    if (outCores != NULL) *outCores = cores;
    return YES;
}

__attribute__((visibility("hidden"))) const char *pt_get_effective_gpu_gen_cstr(void) {
    const pt_device_profile_t *prof = pt_get_active_device_profile();
    const char *overrideGen = NULL;
    if (pt_mtl_effective_gpu_identity_override(nil, NULL, NULL, NULL, &overrideGen, NULL) &&
        overrideGen != NULL && overrideGen[0] != '\0') {
        return overrideGen;
    }
    return (prof != NULL && prof->gpu_gen != NULL && prof->gpu_gen[0] != '\0') ? prof->gpu_gen : "G13G";
}

__attribute__((visibility("hidden"))) const char *pt_get_effective_gpu_arch_cstr(void) {
    const char *overrideArch = NULL;
    if (pt_mtl_effective_gpu_identity_override(nil, NULL, NULL, &overrideArch, NULL, NULL) &&
        overrideArch != NULL && overrideArch[0] != '\0') {
        return overrideArch;
    }
    const char *arch = pt_get_spoofed_gpu_arch_cstr();
    return (arch != NULL && arch[0] != '\0') ? arch : "applegpu_g13g";
}

__attribute__((visibility("hidden"))) uint32_t pt_get_effective_gpu_cores(void) {
    uint32_t overrideCores = 0;
    if (pt_mtl_effective_gpu_identity_override(nil, NULL, NULL, NULL, NULL, &overrideCores) &&
        overrideCores > 0U) {
        return overrideCores;
    }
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
    NSString *overrideName = nil;
    if (pt_mtl_effective_gpu_identity_override(dev, &overrideName, NULL, NULL, NULL, NULL) &&
        overrideName.length > 0) {
        return overrideName;
    }
    return pt_mtl_spoofed_gpu_name_string();
}

static NSString *ps_mtl_sanitize_device_description(id dev, NSString *rawDesc) {
    if (rawDesc.length == 0) {
        return rawDesc;
    }
    const pt_device_profile_t *prof = pt_get_active_device_profile();
    const char *gpuGen = (prof != NULL && prof->gpu_gen != NULL && prof->gpu_gen[0] != '\0')
        ? prof->gpu_gen
        : "G13G";
    NSString *overrideName = nil;
    const char *overrideGen = NULL;
    if (pt_mtl_effective_gpu_identity_override(dev, &overrideName, NULL, NULL, &overrideGen, NULL) &&
        overrideGen != NULL && overrideGen[0] != '\0') {
        gpuGen = overrideGen;
    }
    NSString *spoofedClassTag = [NSString stringWithFormat:@"AGX%sDevice", gpuGen];
    NSString *spoofedGpuName = (overrideName.length > 0) ? overrideName : pt_mtl_spoofed_gpu_name_string();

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
        BOOL pushed = NO;
        IMP origNameIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_name_imps, dev, &pushed);
        NSString *rawName = nil;
        if (origNameIMP != NULL) {
            @try {
                rawName = ((NSString *(*)(id, SEL))origNameIMP)(dev, @selector(name));
            } @finally {
                ps_pop_orig_imp_frame(pushed);
            }
        }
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
        BOOL pushed = NO;
        IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_name_imps, self, &pushed);
        if (origIMP != NULL) {
            @try {
                return ((NSString *(*)(id, SEL))origIMP)(self, @selector(name));
            } @finally {
                ps_pop_orig_imp_frame(pushed);
            }
        }
    }
    return pt_mtl_spoofed_gpu_name_string_for_device(self);
}

- (NSString *) pm_ps_mtl_description {
    const void *caller = __builtin_return_address(0);
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_description_imps, self, &pushed);
    NSString *orig = nil;
    if (origIMP != NULL) {
        @try {
            orig = ((NSString *(*)(id, SEL))origIMP)(self, @selector(description));
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    if (orig.length > 0 && pt_is_bypass_enabled() && !ps_is_effective_system_or_playtools_caller(caller)) {
        return ps_mtl_sanitize_device_description(self, orig);
    }
    return orig;
}

- (NSString *) pm_ps_mtl_debugDescription {
    const void *caller = __builtin_return_address(0);
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_debug_description_imps, self, &pushed);
    NSString *orig = nil;
    if (origIMP != NULL) {
        @try {
            orig = ((NSString *(*)(id, SEL))origIMP)(self, @selector(debugDescription));
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    if (orig.length > 0 && pt_is_bypass_enabled() && !ps_is_effective_system_or_playtools_caller(caller)) {
        return ps_mtl_sanitize_device_description(self, orig);
    }
    return orig;
}

- (NSString *) pm_ps_mtl_formattedDescription:(NSUInteger)indent {
    const void *caller = __builtin_return_address(0);
    SEL sel = sel_registerName("formattedDescription:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_formatted_description_imps, self, &pushed);
    NSString *orig = nil;
    if (origIMP != NULL) {
        @try {
            orig = ((NSString *(*)(id, SEL, NSUInteger))origIMP)(self, sel, indent);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    if (orig.length > 0 && pt_is_bypass_enabled() && !ps_is_effective_system_or_playtools_caller(caller)) {
        return ps_mtl_sanitize_device_description(self, orig);
    }
    return orig;
}

- (uint64_t) pm_ps_mtl_recommendedMaxWorkingSetSize {
    SEL sel = sel_registerName("recommendedMaxWorkingSetSize");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_working_set_imps, self, &pushed);
    uint64_t orig = 0;
    if (origIMP != NULL) {
        @try {
            orig = ((uint64_t (*)(id, SEL))origIMP)(self, sel);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    if (pt_is_bypass_enabled() && !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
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
    SEL sel = sel_registerName("maxBufferLength");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_max_buf_imps, self, &pushed);
    NSUInteger orig = 0;
    if (origIMP != NULL) {
        @try {
            orig = ((NSUInteger (*)(id, SEL))origIMP)(self, sel);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    if (pt_is_bypass_enabled() && !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        uint64_t cap = ps_mtl_max_buffer_cap();
        if (cap > 0 && (uint64_t)orig > cap) {
            return (NSUInteger)cap;
        }
    }
    return orig;
}

- (BOOL) pm_ps_mtl_supportsFamily:(NSInteger)gpuFamily {
    SEL sel = sel_registerName("supportsFamily:");
    if (pt_is_bypass_enabled() && !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        // Hide macOS (2000..2999) and Mac Catalyst (4000..4999) GPU families on spoofed iOS
        if ((gpuFamily >= 2000 && gpuFamily < 3000) || (gpuFamily >= 4000 && gpuFamily < 5000)) {
            pt_shield_hit(PT_SHIELD_METAL_GPU_SPOOF);
            return NO;
        }
        int32_t maxAppleFam = pt_mtl_effective_max_apple_gpu_family(self);
        if (gpuFamily >= 1001 && gpuFamily < 1100 && gpuFamily > (NSInteger)maxAppleFam) {
            pt_shield_hit(PT_SHIELD_METAL_GPU_SPOOF);
            return NO;
        }
        if (gpuFamily == 3002 && maxAppleFam < 1004) { // MTLGPUFamilyCommon2 requires Apple4+
            pt_shield_hit(PT_SHIELD_METAL_GPU_SPOOF);
            return NO;
        }
        if (gpuFamily == 3003 && maxAppleFam < 1005) { // MTLGPUFamilyCommon3 requires Apple5+
            pt_shield_hit(PT_SHIELD_METAL_GPU_SPOOF);
            return NO;
        }
        if (gpuFamily == 5001 && (pt_is_compat13_7_active() || maxAppleFam < 1007)) {
            // MTLGPUFamilyMetal3 introduced in iOS 16 and requires Apple7+
            pt_shield_hit(PT_SHIELD_METAL_GPU_SPOOF);
            return NO;
        }
        if (gpuFamily == 5002 &&
            (pt_get_reported_ios_version_override(NULL) != NULL || maxAppleFam < 1007)) {
            // MTLGPUFamilyMetal4 does not exist on iOS 13.7/18.3 and requires Apple7+
            pt_shield_hit(PT_SHIELD_METAL_GPU_SPOOF);
            return NO;
        }
    }
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_supports_family_imps, &s_mtl_cache_supports_family, self, &pushed);
    if (origIMP != NULL) {
        @try {
            return ((BOOL (*)(id, SEL, NSInteger))origIMP)(self, sel, gpuFamily);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    return NO;
}

- (BOOL) pm_ps_mtl_supportsFeatureSet:(NSUInteger)featureSet {
    SEL sel = sel_registerName("supportsFeatureSet:");
    if (pt_is_bypass_enabled() && !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        // macOS (10000+) and tvOS (30000+) feature sets do not exist on iOS
        if (featureSet >= 10000U) {
            return NO;
        }
        int32_t maxAppleFam = pt_mtl_effective_max_apple_gpu_family(self);
        if ((featureSet == 11U || featureSet == 15U) && maxAppleFam < 1004) {
            return NO;
        }
        if (featureSet == 16U && maxAppleFam < 1005) {
            return NO;
        }
        if (featureSet <= 16U) {
            return YES;
        }
    }
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_supports_fset_imps, &s_mtl_cache_supports_fset, self, &pushed);
    if (origIMP != NULL) {
        @try {
            return ((BOOL (*)(id, SEL, NSUInteger))origIMP)(self, sel, featureSet);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    return NO;
}

- (BOOL) pm_ps_mtl_supportsBCTextureCompression {
    if (pt_is_bypass_enabled() && !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return NO;
    }
    SEL sel = sel_registerName("supportsBCTextureCompression");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_supports_bc_imps, self, &pushed);
    if (origIMP != NULL) {
        @try {
            return ((BOOL (*)(id, SEL))origIMP)(self, sel);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    return NO;
}

- (BOOL) pm_ps_mtl_supports32BitFloatFiltering {
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)) &&
        (pt_is_compat13_7_active() || pt_mtl_effective_max_apple_gpu_family(self) < 1007)) {
        return NO;
    }
    SEL sel = sel_registerName("supports32BitFloatFiltering");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_supports_32f_imps, self, &pushed);
    if (origIMP != NULL) {
        @try {
            return ((BOOL (*)(id, SEL))origIMP)(self, sel);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    return NO;
}

- (BOOL) pm_ps_mtl_isLowPower {
    if (pt_is_bypass_enabled() && !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return NO;
    }
    SEL sel = sel_registerName("isLowPower");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_is_low_power_imps, self, &pushed);
    if (origIMP != NULL) {
        @try {
            return ((BOOL (*)(id, SEL))origIMP)(self, sel);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    return NO;
}

- (BOOL) pm_ps_mtl_isHeadless {
    if (pt_is_bypass_enabled() && !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return NO;
    }
    SEL sel = sel_registerName("isHeadless");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_is_headless_imps, self, &pushed);
    if (origIMP != NULL) {
        @try {
            return ((BOOL (*)(id, SEL))origIMP)(self, sel);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    return NO;
}

- (BOOL) pm_ps_mtl_isRemovable {
    if (pt_is_bypass_enabled() && !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return NO;
    }
    SEL sel = sel_registerName("isRemovable");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_is_removable_imps, self, &pushed);
    if (origIMP != NULL) {
        @try {
            return ((BOOL (*)(id, SEL))origIMP)(self, sel);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    return NO;
}

- (NSUInteger) pm_ps_mtl_location {
    if (pt_is_bypass_enabled() && !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return 0; // MTLDeviceLocationBuiltIn
    }
    SEL sel = sel_registerName("location");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_location_imps, self, &pushed);
    if (origIMP != NULL) {
        @try {
            return ((NSUInteger (*)(id, SEL))origIMP)(self, sel);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    return 0;
}

- (NSUInteger) pm_ps_mtl_locationNumber {
    if (pt_is_bypass_enabled() && !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return 0;
    }
    SEL sel = sel_registerName("locationNumber");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_location_number_imps, self, &pushed);
    if (origIMP != NULL) {
        @try {
            return ((NSUInteger (*)(id, SEL))origIMP)(self, sel);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    return 0;
}

- (uint64_t) pm_ps_mtl_peerGroupID {
    if (pt_is_bypass_enabled() && !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return 0ULL;
    }
    SEL sel = sel_registerName("peerGroupID");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_peer_group_id_imps, self, &pushed);
    if (origIMP != NULL) {
        @try {
            return ((uint64_t (*)(id, SEL))origIMP)(self, sel);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    return 0ULL;
}

- (uint32_t) pm_ps_mtl_peerIndex {
    if (pt_is_bypass_enabled() && !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return 0U;
    }
    SEL sel = sel_registerName("peerIndex");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_peer_index_imps, self, &pushed);
    if (origIMP != NULL) {
        @try {
            return ((uint32_t (*)(id, SEL))origIMP)(self, sel);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    return 0U;
}

- (uint32_t) pm_ps_mtl_peerCount {
    if (pt_is_bypass_enabled() && !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return 0U;
    }
    SEL sel = sel_registerName("peerCount");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_peer_count_imps, self, &pushed);
    if (origIMP != NULL) {
        @try {
            return ((uint32_t (*)(id, SEL))origIMP)(self, sel);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    return 0U;
}

- (BOOL) pm_ps_mtl_supportsRaytracing {
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)) &&
        (pt_is_compat13_7_active() || pt_mtl_effective_max_apple_gpu_family(self) < 1007)) {
        return NO;
    }
    SEL sel = sel_registerName("supportsRaytracing");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_supports_rt_imps, self, &pushed);
    if (origIMP != NULL) {
        @try {
            return ((BOOL (*)(id, SEL))origIMP)(self, sel);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    return NO;
}

- (BOOL) pm_ps_mtl_supportsRaytracingFromRender {
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)) &&
        (pt_is_compat13_7_active() || pt_mtl_effective_max_apple_gpu_family(self) < 1007)) {
        return NO;
    }
    SEL sel = sel_registerName("supportsRaytracingFromRender");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_supports_rt_render_imps, self, &pushed);
    if (origIMP != NULL) {
        @try {
            return ((BOOL (*)(id, SEL))origIMP)(self, sel);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    return NO;
}

- (BOOL) pm_ps_mtl_supportsPrimitiveMotionBlur {
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)) &&
        (pt_is_compat13_7_active() || pt_mtl_effective_max_apple_gpu_family(self) < 1007)) {
        return NO;
    }
    SEL sel = sel_registerName("supportsPrimitiveMotionBlur");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_supports_motion_blur_imps, self, &pushed);
    if (origIMP != NULL) {
        @try {
            return ((BOOL (*)(id, SEL))origIMP)(self, sel);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    return NO;
}

- (BOOL) pm_ps_mtl_supportsFunctionPointers {
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)) &&
        (pt_is_compat13_7_active() || pt_mtl_effective_max_apple_gpu_family(self) < 1006)) {
        return NO;
    }
    SEL sel = sel_registerName("supportsFunctionPointers");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_supports_fn_ptr_imps, self, &pushed);
    if (origIMP != NULL) {
        @try {
            return ((BOOL (*)(id, SEL))origIMP)(self, sel);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    return NO;
}

- (BOOL) pm_ps_mtl_supportsFunctionPointersFromRender {
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)) &&
        (pt_is_compat13_7_active() || pt_mtl_effective_max_apple_gpu_family(self) < 1006)) {
        return NO;
    }
    SEL sel = sel_registerName("supportsFunctionPointersFromRender");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_supports_fn_ptr_render_imps, self, &pushed);
    if (origIMP != NULL) {
        @try {
            return ((BOOL (*)(id, SEL))origIMP)(self, sel);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    return NO;
}

- (BOOL) pm_ps_mtl_supportsDynamicLibraries {
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)) &&
        (pt_is_compat13_7_active() || pt_mtl_effective_max_apple_gpu_family(self) < 1006)) {
        return NO;
    }
    SEL sel = sel_registerName("supportsDynamicLibraries");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_supports_dyn_lib_imps, self, &pushed);
    if (origIMP != NULL) {
        @try {
            return ((BOOL (*)(id, SEL))origIMP)(self, sel);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    return NO;
}

- (BOOL) pm_ps_mtl_supportsRenderDynamicLibraries {
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)) &&
        (pt_is_compat13_7_active() || pt_mtl_effective_max_apple_gpu_family(self) < 1006)) {
        return NO;
    }
    SEL sel = sel_registerName("supportsRenderDynamicLibraries");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_supports_render_dyn_lib_imps, self, &pushed);
    if (origIMP != NULL) {
        @try {
            return ((BOOL (*)(id, SEL))origIMP)(self, sel);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    return NO;
}

- (BOOL) pm_ps_mtl_supportsPullModelInterpolation {
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)) &&
        (pt_is_compat13_7_active() || pt_mtl_effective_max_apple_gpu_family(self) < 1007)) {
        return NO;
    }
    SEL sel = sel_registerName("supportsPullModelInterpolation");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_supports_pull_interp_imps, self, &pushed);
    if (origIMP != NULL) {
        @try {
            return ((BOOL (*)(id, SEL))origIMP)(self, sel);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    return NO;
}

- (BOOL) pm_ps_mtl_supportsShaderBarycentricCoordinates {
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)) &&
        (pt_is_compat13_7_active() || pt_mtl_effective_max_apple_gpu_family(self) < 1007)) {
        return NO;
    }
    SEL sel = sel_registerName("supportsShaderBarycentricCoordinates");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_supports_barycentric_imps, self, &pushed);
    if (origIMP != NULL) {
        @try {
            return ((BOOL (*)(id, SEL))origIMP)(self, sel);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    return NO;
}

- (BOOL) pm_ps_mtl_areBarycentricCoordsSupported {
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)) &&
        (pt_is_compat13_7_active() || pt_mtl_effective_max_apple_gpu_family(self) < 1007)) {
        return NO;
    }
    SEL sel = sel_registerName("areBarycentricCoordsSupported");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_are_barycentric_imps, self, &pushed);
    if (origIMP != NULL) {
        @try {
            return ((BOOL (*)(id, SEL))origIMP)(self, sel);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    return NO;
}

- (BOOL) pm_ps_mtl_supportsQueryTextureLOD {
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)) &&
        (pt_is_compat13_7_active() || pt_mtl_effective_max_apple_gpu_family(self) < 1004)) {
        return NO;
    }
    SEL sel = sel_registerName("supportsQueryTextureLOD");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_supports_query_lod_imps, self, &pushed);
    if (origIMP != NULL) {
        @try {
            return ((BOOL (*)(id, SEL))origIMP)(self, sel);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    return NO;
}

- (BOOL) pm_ps_mtl_supports32BitMSAA {
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)) &&
        (pt_is_compat13_7_active() || pt_mtl_effective_max_apple_gpu_family(self) < 1007)) {
        return NO;
    }
    SEL sel = sel_registerName("supports32BitMSAA");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_supports_32bit_msaa_imps, self, &pushed);
    if (origIMP != NULL) {
        @try {
            return ((BOOL (*)(id, SEL))origIMP)(self, sel);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    return NO;
}

- (BOOL) pm_ps_mtl_supportsCounterSampling:(NSUInteger)samplingPoint {
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)) &&
        (pt_is_compat13_7_active() || pt_mtl_effective_max_apple_gpu_family(self) < 1005)) {
        return NO;
    }
    SEL sel = sel_registerName("supportsCounterSampling:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_supports_counter_sampling_imps, self, &pushed);
    if (origIMP != NULL) {
        @try {
            return ((BOOL (*)(id, SEL, NSUInteger))origIMP)(self, sel, samplingPoint);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    return NO;
}

- (NSArray *) pm_ps_mtl_counterSets {
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)) &&
        pt_is_compat13_7_active()) {
        return nil;
    }
    SEL sel = sel_registerName("counterSets");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_counter_sets_imps, self, &pushed);
    if (origIMP != NULL) {
        @try {
            return ((NSArray *(*)(id, SEL))origIMP)(self, sel);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    return nil;
}

- (NSUInteger) pm_ps_mtl_sparseTileSizeInBytes {
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)) &&
        pt_mtl_effective_max_apple_gpu_family(self) <= 1005) {
        return 0U;
    }
    SEL sel = sel_registerName("sparseTileSizeInBytes");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_sparse_tile_size_imps, self, &pushed);
    if (origIMP != NULL) {
        @try {
            return ((NSUInteger (*)(id, SEL))origIMP)(self, sel);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    return 0U;
}

- (BOOL) pm_ps_mtl_rasterOrderGroupsSupported {
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)) &&
        pt_mtl_effective_max_apple_gpu_family(self) <= 1003) {
        return NO;
    }
    SEL sel = sel_registerName("areRasterOrderGroupsSupported");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_raster_order_groups_imps, self, &pushed);
    if (origIMP != NULL) {
        @try {
            return ((BOOL (*)(id, SEL))origIMP)(self, sel);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    return NO;
}

- (NSUInteger) pm_ps_mtl_argumentBuffersSupport {
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)) &&
        pt_mtl_effective_max_apple_gpu_family(self) <= 1006) {
        return 0U; // MTLArgumentBuffersTier1 (Apple6/A13 and older)
    }
    SEL sel = sel_registerName("argumentBuffersSupport");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_arg_buffers_imps, self, &pushed);
    if (origIMP != NULL) {
        @try {
            return ((NSUInteger (*)(id, SEL))origIMP)(self, sel);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    return 0U;
}

- (NSUInteger) pm_ps_mtl_readWriteTextureSupport {
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)) &&
        pt_mtl_effective_max_apple_gpu_family(self) <= 1003) {
        return 0U; // MTLReadWriteTextureTierNone (Apple3/A9X and older)
    }
    SEL sel = sel_registerName("readWriteTextureSupport");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_rw_tex_imps, self, &pushed);
    if (origIMP != NULL) {
        @try {
            return ((NSUInteger (*)(id, SEL))origIMP)(self, sel);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    return 1U;
}

- (PSMTLSize) pm_ps_mtl_maxThreadsPerThreadgroup {
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)) &&
        pt_mtl_effective_max_apple_gpu_family(self) <= 1003) {
        return (PSMTLSize){ 512, 512, 512 };
    }
    SEL sel = sel_registerName("maxThreadsPerThreadgroup");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_max_threads_tg_imps, self, &pushed);
    if (origIMP != NULL) {
        @try {
            return ((PSMTLSize (*)(id, SEL))origIMP)(self, sel);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    return (PSMTLSize){ 1024, 1024, 1024 };
}

- (NSUInteger) pm_ps_mtl_maxThreadgroupMemoryLength {
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)) &&
        pt_mtl_effective_max_apple_gpu_family(self) <= 1003) {
        return 16384U;
    }
    SEL sel = sel_registerName("maxThreadgroupMemoryLength");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_max_tg_mem_imps, self, &pushed);
    if (origIMP != NULL) {
        @try {
            return ((NSUInteger (*)(id, SEL))origIMP)(self, sel);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    return 32768U;
}

- (NSString *) pm_ps_mtl_arch_name {
    SEL sel = @selector(name);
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
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_arch_name_imps, self, &pushed);
    if (origIMP != NULL) {
        @try {
            return ((NSString *(*)(id, SEL))origIMP)(self, sel);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    return @"applegpu_g13g";
}

- (id) pm_ps_mtl_architecture {
    if (pt_is_bypass_enabled() &&
        pt_is_compat13_7_active() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return nil;
    }
    (void)pt_mtl_host_max_apple_family(self);
    SEL sel = sel_registerName("architecture");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_architecture_imps, self, &pushed);
    id arch = nil;
    if (origIMP != NULL) {
        @try {
            arch = ((id (*)(id, SEL))origIMP)(self, sel);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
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

- (id) pm_ps_mtl_newLibraryWithSource:(NSString *)source options:(id)options error:(NSError **)error NS_RETURNS_RETAINED {
    const void *caller = __builtin_return_address(0);
    NSString *nearestSource = nil;
    id compileOptionsCopy = nil;
    BOOL appCaller = !ps_is_effective_system_or_playtools_caller(caller);
    if (appCaller) {
        NSError *rejectError = nil;
        if (pt_mtl_should_reject_source_for_compat13(source, options, &rejectError)) {
            if (error != NULL) {
                *error = rejectError;
            }
            return nil;
        }
        pt_mtl_prepare_options_and_source(source, options, caller, &source, &options, &nearestSource);
        if (nearestSource != nil && options != nil && [options respondsToSelector:@selector(copy)]) {
            compileOptionsCopy = [options copy];
        }
    }
    uint64_t compileT0 = appCaller ? pt_telemetry_continuous_ns_now() : 0ULL;
    SEL sel = sel_registerName("newLibraryWithSource:options:error:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_new_lib_sync_imps, self, &pushed);
    id lib = nil;
    if (origIMP != NULL) {
        typedef id (*PTMTLNewLibSyncOrigFn)(id, SEL, NSString *, id, NSError **) NS_RETURNS_RETAINED;
        @try {
            lib = ((PTMTLNewLibSyncOrigFn)origIMP)(self, sel, source, options, error);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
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
        if (pt_mtl_should_reject_source_for_compat13(source, options, &rejectError)) {
            if (completionHandler != nil) {
                completionHandler(nil, rejectError);
            }
            return;
        }
        pt_mtl_prepare_options_and_source(source, options, caller, &source, &options, &nearestSource);
        if (nearestSource != nil && options != nil && [options respondsToSelector:@selector(copy)]) {
            compileOptionsCopy = [options copy];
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
    SEL sel = sel_registerName("newLibraryWithSource:options:completionHandler:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_new_lib_async_imps, self, &pushed);
    if (origIMP != NULL) {
        @try {
            ((void (*)(id, SEL, NSString *, id, id))origIMP)(self, sel, source, options, effectiveHandler);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
}

- (id) pm_ps_mtl_newLibraryWithData:(id)data error:(NSError **)error NS_RETURNS_RETAINED {
    const void *caller = __builtin_return_address(0);
    BOOL appCaller = !ps_is_effective_system_or_playtools_caller(caller);
    if (appCaller) {
        NSError *rejectError = nil;
        if (pt_mtl_should_reject_metallib_dispatch_data_for_compat13(data, &rejectError)) {
            if (error != NULL) {
                *error = rejectError;
            }
            return nil;
        }
    }
    SEL sel = sel_registerName("newLibraryWithData:error:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_new_lib_data_imps, self, &pushed);
    id lib = nil;
    if (origIMP != NULL) {
        typedef id (*Fn)(id, SEL, id, NSError **) NS_RETURNS_RETAINED;
        @try {
            lib = ((Fn)origIMP)(self, sel, data, error);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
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
    const void *caller = __builtin_return_address(0);
    BOOL appCaller = !ps_is_effective_system_or_playtools_caller(caller);
    if (appCaller && [url isKindOfClass:[NSURL class]] && [url isFileURL]) {
        NSError *rejectError = nil;
        if (pt_mtl_should_reject_metallib_path_for_compat13(url.path, &rejectError)) {
            if (error != NULL) {
                *error = rejectError;
            }
            return nil;
        }
    }
    SEL sel = sel_registerName("newLibraryWithURL:error:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_new_lib_url_imps, self, &pushed);
    id lib = nil;
    if (origIMP != NULL) {
        typedef id (*Fn)(id, SEL, NSURL *, NSError **) NS_RETURNS_RETAINED;
        @try {
            lib = ((Fn)origIMP)(self, sel, url, error);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    if (lib != nil) {
        if (appCaller && [url isKindOfClass:[NSURL class]] && [url isFileURL]) {
            ps_mtl_attach_library_32f_path_if_needed(lib, self, url.path);
        } else {
            ps_swizzle_mtl_library_class(object_getClass(lib));
        }
    }
    return lib;
}

- (id) pm_ps_mtl_newLibraryWithFile:(NSString *)filepath error:(NSError **)error NS_RETURNS_RETAINED {
    const void *caller = __builtin_return_address(0);
    BOOL appCaller = !ps_is_effective_system_or_playtools_caller(caller);
    if (appCaller && [filepath isKindOfClass:[NSString class]]) {
        NSError *rejectError = nil;
        if (pt_mtl_should_reject_metallib_path_for_compat13(filepath, &rejectError)) {
            if (error != NULL) {
                *error = rejectError;
            }
            return nil;
        }
    }
    SEL sel = sel_registerName("newLibraryWithFile:error:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_new_lib_file_imps, self, &pushed);
    id lib = nil;
    if (origIMP != NULL) {
        typedef id (*Fn)(id, SEL, NSString *, NSError **) NS_RETURNS_RETAINED;
        @try {
            lib = ((Fn)origIMP)(self, sel, filepath, error);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    if (lib != nil) {
        if (appCaller && [filepath isKindOfClass:[NSString class]]) {
            ps_mtl_attach_library_32f_path_if_needed(lib, self, filepath);
        } else {
            ps_swizzle_mtl_library_class(object_getClass(lib));
        }
    }
    return lib;
}

- (id) pm_ps_mtl_newDefaultLibrary NS_RETURNS_RETAINED {
    const void *caller = __builtin_return_address(0);
    BOOL appCaller = !ps_is_effective_system_or_playtools_caller(caller);
    SEL sel = sel_registerName("newDefaultLibrary");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_new_default_lib_imps, self, &pushed);
    id lib = nil;
    if (origIMP != NULL) {
        typedef id (*Fn)(id, SEL) NS_RETURNS_RETAINED;
        @try {
            lib = ((Fn)origIMP)(self, sel);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    if (lib != nil) {
        NSString *defaultPath = appCaller ? [[NSBundle mainBundle] pathForResource:@"default" ofType:@"metallib"] : nil;
        if (defaultPath.length > 0) {
            ps_mtl_attach_library_32f_path_if_needed(lib, self, defaultPath);
        } else {
            ps_swizzle_mtl_library_class(object_getClass(lib));
        }
    }
    return lib;
}

- (id) pm_ps_mtl_newDefaultLibraryWithBundle:(NSBundle *)bundle error:(NSError **)error NS_RETURNS_RETAINED {
    const void *caller = __builtin_return_address(0);
    BOOL appCaller = !ps_is_effective_system_or_playtools_caller(caller);
    SEL sel = sel_registerName("newDefaultLibraryWithBundle:error:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_new_default_lib_bundle_imps, self, &pushed);
    id lib = nil;
    if (origIMP != NULL) {
        typedef id (*Fn)(id, SEL, NSBundle *, NSError **) NS_RETURNS_RETAINED;
        @try {
            lib = ((Fn)origIMP)(self, sel, bundle, error);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    if (lib != nil) {
        NSString *defaultPath = (appCaller && [bundle isKindOfClass:[NSBundle class]])
            ? [bundle pathForResource:@"default" ofType:@"metallib"]
            : nil;
        if (defaultPath.length > 0) {
            ps_mtl_attach_library_32f_path_if_needed(lib, self, defaultPath);
        } else {
            ps_swizzle_mtl_library_class(object_getClass(lib));
        }
    }
    return lib;
}

- (id) pm_ps_mtl_newArgumentEncoderWithArguments:(id)arguments NS_RETURNS_RETAINED {
    SEL sel = sel_registerName("newArgumentEncoderWithArguments:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_dev_new_arg_enc_args_imps, self, &pushed);
    id enc = nil;
    if (origIMP != NULL) {
        typedef id (*Fn)(id, SEL, id) NS_RETURNS_RETAINED;
        @try {
            enc = ((Fn)origIMP)(self, sel, arguments);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    if (enc != nil) {
        ps_swizzle_mtl_argument_encoder_class(object_getClass(enc));
    }
    return enc;
}

- (id) pm_ps_mtl_lib_newFunctionWithName:(NSString *)name NS_RETURNS_RETAINED {
    const void *caller = __builtin_return_address(0);
    BOOL appCaller = !ps_is_effective_system_or_playtools_caller(caller);
    SEL sel = sel_registerName("newFunctionWithName:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_lib_new_fn_imps, self, &pushed);
    id fn = nil;
    if (origIMP != NULL) {
        typedef id (*PTMTLLibNewFnOrigFn)(id, SEL, NSString *) NS_RETURNS_RETAINED;
        @try {
            fn = ((PTMTLLibNewFnOrigFn)origIMP)(self, sel, name);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    if (fn != nil) {
        if (appCaller) {
            ps_mtl_attach_function_32f_info(fn, self, name, nil);
        } else {
            ps_swizzle_mtl_function_class(object_getClass(fn));
        }
    }
    return fn;
}

- (id) pm_ps_mtl_lib_newFunctionWithName:(NSString *)name
                          constantValues:(id)constantValues
                                   error:(NSError **)error NS_RETURNS_RETAINED {
    const void *caller = __builtin_return_address(0);
    BOOL appCaller = !ps_is_effective_system_or_playtools_caller(caller);
    SEL sel = sel_registerName("newFunctionWithName:constantValues:error:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_lib_new_fn_const_imps, self, &pushed);
    id fn = nil;
    if (origIMP != NULL) {
        typedef id (*PTMTLLibNewFnConstOrigFn)(id, SEL, NSString *, id, NSError **) NS_RETURNS_RETAINED;
        @try {
            fn = ((PTMTLLibNewFnConstOrigFn)origIMP)(self, sel, name, constantValues, error);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    if (fn != nil) {
        if (appCaller) {
            ps_mtl_attach_function_32f_info(fn, self, name, constantValues);
        } else {
            ps_swizzle_mtl_function_class(object_getClass(fn));
        }
    }
    return fn;
}

- (void) pm_ps_mtl_lib_newFunctionWithName:(NSString *)name
                            constantValues:(id)constantValues
                         completionHandler:(void (^)(id function, NSError *error))completionHandler {
    const void *caller = __builtin_return_address(0);
    BOOL appCaller = !ps_is_effective_system_or_playtools_caller(caller);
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
    SEL sel = sel_registerName("newFunctionWithName:constantValues:completionHandler:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_lib_new_fn_const_async_imps, self, &pushed);
    if (origIMP != NULL) {
        @try {
            ((void (*)(id, SEL, NSString *, id, id))origIMP)(self, sel, name, constantValues, effectiveHandler);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
}

- (id) pm_ps_mtl_fn_newArgumentEncoderWithBufferIndex:(NSUInteger)bufferIndex NS_RETURNS_RETAINED {
    SEL sel = sel_registerName("newArgumentEncoderWithBufferIndex:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_fn_new_arg_enc_imps, self, &pushed);
    id enc = nil;
    if (origIMP != NULL) {
        typedef id (*Fn)(id, SEL, NSUInteger) NS_RETURNS_RETAINED;
        @try {
            enc = ((Fn)origIMP)(self, sel, bufferIndex);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    if (enc != nil) {
        ps_swizzle_mtl_argument_encoder_class(object_getClass(enc));
    }
    return enc;
}

- (id) pm_ps_mtl_fn_newArgumentEncoderWithBufferIndex:(NSUInteger)bufferIndex
                                           reflection:(id __autoreleasing *)reflection NS_RETURNS_RETAINED {
    SEL sel = sel_registerName("newArgumentEncoderWithBufferIndex:reflection:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_fn_new_arg_enc_refl_imps, self, &pushed);
    id enc = nil;
    if (origIMP != NULL) {
        typedef id (*Fn)(id, SEL, NSUInteger, id __autoreleasing *) NS_RETURNS_RETAINED;
        @try {
            enc = ((Fn)origIMP)(self, sel, bufferIndex, reflection);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    if (enc != nil) {
        ps_swizzle_mtl_argument_encoder_class(object_getClass(enc));
    }
    return enc;
}

- (void) pm_ps_mtl_argenc_setArgumentBuffer:(id)argumentBuffer offset:(NSUInteger)offset {
    const void *caller = __builtin_return_address(0);
    BOOL appCaller = !ps_is_effective_system_or_playtools_caller(caller);
    if (appCaller) {
        PSMTLArgEncoderState *state = ps_mtl_arg_encoder_state(self, argumentBuffer != nil);
        if (state != nil) {
            @synchronized (state) {
                state->_origBuffer = argumentBuffer;
                state->_startOffset = offset;
                state->_arrayElement = 0U;
                state->_hasArrayElement = NO;
            }
        }
        if (argumentBuffer != nil) {
            PSMTLArgBuffer32FInfo *binfo = ps_mtl_arg_buffer_info(argumentBuffer, YES);
            if (binfo != nil) {
                @synchronized (argumentBuffer) {
                    binfo->_argEncoder = self;
                    binfo->_lastStartOffset = offset;
                    binfo->_lastArrayElement = 0U;
                    binfo->_lastHasArrayElement = NO;
                }
            }
        }
    }
    SEL sel = sel_registerName("setArgumentBuffer:offset:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_argenc_set_buf_imps, &s_mtl_cache_argenc_set_buf, self, &pushed);
    if (origIMP != NULL) {
        @try {
            ((void (*)(id, SEL, id, NSUInteger))origIMP)(self, sel, argumentBuffer, offset);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
}

- (void) pm_ps_mtl_argenc_setArgumentBuffer:(id)argumentBuffer
                                startOffset:(NSUInteger)startOffset
                               arrayElement:(NSUInteger)arrayElement {
    const void *caller = __builtin_return_address(0);
    BOOL appCaller = !ps_is_effective_system_or_playtools_caller(caller);
    if (appCaller) {
        PSMTLArgEncoderState *state = ps_mtl_arg_encoder_state(self, argumentBuffer != nil);
        if (state != nil) {
            @synchronized (state) {
                state->_origBuffer = argumentBuffer;
                state->_startOffset = startOffset;
                state->_arrayElement = arrayElement;
                state->_hasArrayElement = YES;
            }
        }
        if (argumentBuffer != nil) {
            PSMTLArgBuffer32FInfo *binfo = ps_mtl_arg_buffer_info(argumentBuffer, YES);
            if (binfo != nil) {
                @synchronized (argumentBuffer) {
                    binfo->_argEncoder = self;
                    binfo->_lastStartOffset = startOffset;
                    binfo->_lastArrayElement = arrayElement;
                    binfo->_lastHasArrayElement = YES;
                }
            }
        }
    }
    SEL sel = sel_registerName("setArgumentBuffer:startOffset:arrayElement:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_argenc_set_buf_arr_imps, &s_mtl_cache_argenc_set_buf_arr, self, &pushed);
    if (origIMP != NULL) {
        @try {
            ((void (*)(id, SEL, id, NSUInteger, NSUInteger))origIMP)(
                self, sel, argumentBuffer, startOffset, arrayElement);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
}

- (void) pm_ps_mtl_argenc_setSamplerState:(id)sampler atIndex:(NSUInteger)index {
    const void *caller = __builtin_return_address(0);
    SEL sel = sel_registerName("setSamplerState:atIndex:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_argenc_set_samp_imps, &s_mtl_cache_argenc_set_samp, self, &pushed);
    if (origIMP == NULL) {
        return;
    }
    @try {
        ((void (*)(id, SEL, id, NSUInteger))origIMP)(self, sel, sampler, index);
    } @finally {
        ps_pop_orig_imp_frame(pushed);
    }
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(caller) &&
        (pt_is_compat13_7_active() || pt_get_spoofed_max_apple_gpu_family() < 1007)) {
        PSMTLArgEncoderState *state = ps_mtl_arg_encoder_state(self, NO);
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
            return;
        }
        PSMTLArgBuffer32FInfo *binfo = ps_mtl_arg_buffer_info(origBuf, YES);
        BOOL shouldMirrorNow = NO;
        id nearestBuf = nil;
        if (binfo != nil) {
            @synchronized (origBuf) {
                if (sampler != nil) {
                    binfo->_encodedSamplersByIndex[@(index)] = sampler;
                } else {
                    [binfo->_encodedSamplersByIndex removeObjectForKey:@(index)];
                }
                nearestBuf = binfo->_nearestBuffer;
                shouldMirrorNow = (nearestBuf != nil || binfo->_contains32FTexture);
            }
        }
        id fallback = (sampler != nil) ? objc_getAssociatedObject(sampler, &kPSMTLSamplerNearestFallbackKey) : nil;
        if (shouldMirrorNow || fallback != nil) {
            if (nearestBuf == nil) {
                nearestBuf = ps_mtl_arg_buffer_ensure_nearest(origBuf);
                return; // First creation already synced _encodedSamplersByIndex onto nearestBuf
            }
            id targetSampler = fallback ?: sampler;
            @synchronized (self) {
                ps_mtl_arg_encoder_bind_orig_imp(self, nearestBuf, off, elem, hasElem);
                BOOL pushed2 = NO;
                IMP imp2 = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_argenc_set_samp_imps, &s_mtl_cache_argenc_set_samp, self, &pushed2);
                @try {
                    if (imp2 != NULL) {
                        ((void (*)(id, SEL, id, NSUInteger))imp2)(self, sel, targetSampler, index);
                    }
                } @finally {
                    ps_pop_orig_imp_frame(pushed2);
                    ps_mtl_arg_encoder_bind_orig_imp(self, origBuf, off, elem, hasElem);
                }
            }
        }
    }
}

- (void) pm_ps_mtl_argenc_setSamplerStates:(const id __unsafe_unretained *)samplers withRange:(NSRange)range {
    const void *caller = __builtin_return_address(0);
    SEL sel = sel_registerName("setSamplerStates:withRange:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_argenc_set_samps_imps, &s_mtl_cache_argenc_set_samps, self, &pushed);
    if (origIMP == NULL) {
        return;
    }
    @try {
        ((void (*)(id, SEL, const id __unsafe_unretained *, NSRange))origIMP)(self, sel, samplers, range);
    } @finally {
        ps_pop_orig_imp_frame(pushed);
    }
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(caller) &&
        (pt_is_compat13_7_active() || pt_get_spoofed_max_apple_gpu_family() < 1007) &&
        samplers != NULL && range.length > 0 && range.length <= 256) {
        PSMTLArgEncoderState *state = ps_mtl_arg_encoder_state(self, NO);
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
            return;
        }
        PSMTLArgBuffer32FInfo *binfo = ps_mtl_arg_buffer_info(origBuf, YES);
        BOOL shouldMirrorNow = NO;
        id nearestBuf = nil;
        if (binfo != nil) {
            @synchronized (origBuf) {
                for (NSUInteger i = 0; i < range.length; i++) {
                    id s = samplers[i];
                    NSNumber *idxKey = @(range.location + i);
                    if (s != nil) {
                        binfo->_encodedSamplersByIndex[idxKey] = s;
                    } else {
                        [binfo->_encodedSamplersByIndex removeObjectForKey:idxKey];
                    }
                }
                nearestBuf = binfo->_nearestBuffer;
                shouldMirrorNow = (nearestBuf != nil || binfo->_contains32FTexture);
            }
        }
        id __unsafe_unretained stackBuf[256];
        BOOL anyFallback = NO;
        for (NSUInteger i = 0; i < range.length; i++) {
            id s = samplers[i];
            id fb = (s != nil) ? objc_getAssociatedObject(s, &kPSMTLSamplerNearestFallbackKey) : nil;
            stackBuf[i] = fb ?: s;
            if (fb != nil) {
                anyFallback = YES;
            }
        }
        if (anyFallback || shouldMirrorNow) {
            if (nearestBuf == nil) {
                nearestBuf = ps_mtl_arg_buffer_ensure_nearest(origBuf);
                return;
            }
            @synchronized (self) {
                ps_mtl_arg_encoder_bind_orig_imp(self, nearestBuf, off, elem, hasElem);
                BOOL pushed2 = NO;
                IMP imp2 = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_argenc_set_samps_imps, &s_mtl_cache_argenc_set_samps, self, &pushed2);
                @try {
                    if (imp2 != NULL) {
                        ((void (*)(id, SEL, const id __unsafe_unretained *, NSRange))imp2)(
                            self, sel, anyFallback ? stackBuf : samplers, range);
                    }
                } @finally {
                    ps_pop_orig_imp_frame(pushed2);
                    ps_mtl_arg_encoder_bind_orig_imp(self, origBuf, off, elem, hasElem);
                }
            }
        }
    }
}

- (void) pm_ps_mtl_argenc_setTexture:(id)texture atIndex:(NSUInteger)index {
    const void *caller = __builtin_return_address(0);
    SEL sel = sel_registerName("setTexture:atIndex:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_argenc_set_tex_imps, &s_mtl_cache_argenc_set_tex, self, &pushed);
    if (origIMP == NULL) {
        return;
    }
    @try {
        ((void (*)(id, SEL, id, NSUInteger))origIMP)(self, sel, texture, index);
    } @finally {
        ps_pop_orig_imp_frame(pushed);
    }
    if (!ps_is_effective_system_or_playtools_caller(caller)) {
        PSMTLArgEncoderState *state = ps_mtl_arg_encoder_state(self, NO);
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
            return;
        }
        BOOL is32F = ps_mtl_texture_is_32f(texture);
        PSMTLArgBuffer32FInfo *binfo = ps_mtl_arg_buffer_info(origBuf, is32F);
        id nearestBuf = nil;
        BOOL needsSyncCreate = NO;
        if (binfo != nil) {
            @synchronized (origBuf) {
                if (is32F) {
                    [binfo->_encoded32FTexIndices addObject:@(index)];
                    binfo->_contains32FTexture = YES;
                } else {
                    [binfo->_encoded32FTexIndices removeObject:@(index)];
                    binfo->_contains32FTexture = (binfo->_encoded32FTexIndices.count > 0);
                }
                nearestBuf = binfo->_nearestBuffer;
                needsSyncCreate = (nearestBuf == nil && binfo->_contains32FTexture);
            }
        }
        if (needsSyncCreate) {
            nearestBuf = ps_mtl_arg_buffer_sync_from_orig(origBuf, binfo, 0);
            if (nearestBuf != nil) {
                @synchronized (self) {
                    ps_mtl_arg_encoder_bind_orig_imp(self, nearestBuf, off, elem, hasElem);
                    BOOL pushed2 = NO;
                    IMP imp2 = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_argenc_set_tex_imps, &s_mtl_cache_argenc_set_tex, self, &pushed2);
                    @try {
                        if (imp2 != NULL) {
                            ((void (*)(id, SEL, id, NSUInteger))imp2)(self, sel, texture, index);
                        }
                    } @finally {
                        ps_pop_orig_imp_frame(pushed2);
                        ps_mtl_arg_encoder_bind_orig_imp(self, origBuf, off, elem, hasElem);
                    }
                }
            }
        } else if (nearestBuf != nil) {
            @synchronized (self) {
                ps_mtl_arg_encoder_bind_orig_imp(self, nearestBuf, off, elem, hasElem);
                BOOL pushed2 = NO;
                IMP imp2 = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_argenc_set_tex_imps, &s_mtl_cache_argenc_set_tex, self, &pushed2);
                @try {
                    if (imp2 != NULL) {
                        ((void (*)(id, SEL, id, NSUInteger))imp2)(self, sel, texture, index);
                    }
                } @finally {
                    ps_pop_orig_imp_frame(pushed2);
                    ps_mtl_arg_encoder_bind_orig_imp(self, origBuf, off, elem, hasElem);
                }
            }
        }
    }
}

- (void) pm_ps_mtl_argenc_setTextures:(const id __unsafe_unretained *)textures withRange:(NSRange)range {
    const void *caller = __builtin_return_address(0);
    SEL sel = sel_registerName("setTextures:withRange:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_argenc_set_texs_imps, &s_mtl_cache_argenc_set_texs, self, &pushed);
    if (origIMP == NULL) {
        return;
    }
    @try {
        ((void (*)(id, SEL, const id __unsafe_unretained *, NSRange))origIMP)(self, sel, textures, range);
    } @finally {
        ps_pop_orig_imp_frame(pushed);
    }
    if (!ps_is_effective_system_or_playtools_caller(caller)) {
        PSMTLArgEncoderState *state = ps_mtl_arg_encoder_state(self, NO);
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
                for (NSUInteger i = 0; i < range.length; i++) {
                    id tex = (textures != NULL) ? textures[i] : nil;
                    NSNumber *idxKey = @(range.location + i);
                    if (ps_mtl_texture_is_32f(tex)) {
                        [binfo->_encoded32FTexIndices addObject:idxKey];
                    } else {
                        [binfo->_encoded32FTexIndices removeObject:idxKey];
                    }
                }
                binfo->_contains32FTexture = (binfo->_encoded32FTexIndices.count > 0);
                nearestBuf = binfo->_nearestBuffer;
                needsSyncCreate = (nearestBuf == nil && binfo->_contains32FTexture);
            }
        }
        if (needsSyncCreate) {
            nearestBuf = ps_mtl_arg_buffer_sync_from_orig(origBuf, binfo, 0);
        }
        if (nearestBuf != nil) {
            @synchronized (self) {
                ps_mtl_arg_encoder_bind_orig_imp(self, nearestBuf, off, elem, hasElem);
                BOOL pushed2 = NO;
                IMP imp2 = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_argenc_set_texs_imps, &s_mtl_cache_argenc_set_texs, self, &pushed2);
                @try {
                    if (imp2 != NULL) {
                        ((void (*)(id, SEL, const id __unsafe_unretained *, NSRange))imp2)(self, sel, textures, range);
                    }
                } @finally {
                    ps_pop_orig_imp_frame(pushed2);
                    ps_mtl_arg_encoder_bind_orig_imp(self, origBuf, off, elem, hasElem);
                }
            }
        }
    }
}

- (void) pm_ps_mtl_argenc_setBuffer:(id)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index {
    const void *caller = __builtin_return_address(0);
    SEL sel = sel_registerName("setBuffer:offset:atIndex:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_argenc_set_dbuf_imps, &s_mtl_cache_argenc_set_dbuf, self, &pushed);
    if (origIMP == NULL) {
        return;
    }
    @try {
        ((void (*)(id, SEL, id, NSUInteger, NSUInteger))origIMP)(self, sel, buffer, offset, index);
    } @finally {
        ps_pop_orig_imp_frame(pushed);
    }
    if (!ps_is_effective_system_or_playtools_caller(caller)) {
        PSMTLArgEncoderState *state = ps_mtl_arg_encoder_state(self, NO);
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
            return;
        }
        PSMTLArgBuffer32FInfo *nestedInfo = (buffer != nil && buffer != origBuf)
            ? objc_getAssociatedObject(buffer, &kPSMTLArgBuffer32FInfoKey)
            : nil;
        BOOL nestedHas32F = NO;
        if (nestedInfo != nil) {
            @synchronized (buffer) {
                nestedHas32F = nestedInfo->_contains32FTexture;
            }
        }
        PSMTLArgBuffer32FInfo *binfo = ps_mtl_arg_buffer_info(origBuf, (buffer != nil));
        id nearestBuf = nil;
        BOOL needsSyncCreate = NO;
        if (binfo != nil) {
            @synchronized (origBuf) {
                if (buffer != nil) {
                    binfo->_encodedBuffersByIndex[@(index)] = @[buffer, @(offset)];
                } else {
                    [binfo->_encodedBuffersByIndex removeObjectForKey:@(index)];
                }
                if (nestedHas32F) {
                    binfo->_contains32FTexture = YES;
                }
                nearestBuf = binfo->_nearestBuffer;
                needsSyncCreate = (nearestBuf == nil && binfo->_contains32FTexture);
            }
        }
        if (needsSyncCreate) {
            ps_mtl_arg_buffer_sync_from_orig(origBuf, binfo, 0);
        } else if (nearestBuf != nil) {
            id targetBuf = (nestedInfo != nil && (nestedHas32F || nearestBuf != nil))
                ? (ps_mtl_arg_buffer_sync_from_orig(buffer, nestedInfo, 1) ?: buffer)
                : buffer;
            @synchronized (self) {
                ps_mtl_arg_encoder_bind_orig_imp(self, nearestBuf, off, elem, hasElem);
                BOOL pushed2 = NO;
                IMP imp2 = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_argenc_set_dbuf_imps, &s_mtl_cache_argenc_set_dbuf, self, &pushed2);
                @try {
                    if (imp2 != NULL) {
                        ((void (*)(id, SEL, id, NSUInteger, NSUInteger))imp2)(self, sel, targetBuf, offset, index);
                    }
                } @finally {
                    ps_pop_orig_imp_frame(pushed2);
                    ps_mtl_arg_encoder_bind_orig_imp(self, origBuf, off, elem, hasElem);
                }
            }
        }
    }
}

- (void) pm_ps_mtl_argenc_setBuffers:(const id __unsafe_unretained *)buffers
                             offsets:(const NSUInteger *)offsets
                           withRange:(NSRange)range {
    const void *caller = __builtin_return_address(0);
    SEL sel = sel_registerName("setBuffers:offsets:withRange:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_argenc_set_dbufs_imps, &s_mtl_cache_argenc_set_dbufs, self, &pushed);
    if (origIMP == NULL) {
        return;
    }
    @try {
        ((void (*)(id, SEL, const id __unsafe_unretained *, const NSUInteger *, NSRange))origIMP)(
            self, sel, buffers, offsets, range);
    } @finally {
        ps_pop_orig_imp_frame(pushed);
    }
    if (!ps_is_effective_system_or_playtools_caller(caller) && range.length > 0 && range.length <= 256) {
        PSMTLArgEncoderState *state = ps_mtl_arg_encoder_state(self, NO);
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
                stackBufs[i] = ps_mtl_arg_buffer_sync_from_orig(b, ni, 1) ?: b;
            } else {
                stackBufs[i] = b;
            }
        }
        PSMTLArgBuffer32FInfo *binfo = ps_mtl_arg_buffer_info(origBuf, (buffers != NULL));
        id nearestBuf = nil;
        BOOL needsSyncCreate = NO;
        if (binfo != nil) {
            @synchronized (origBuf) {
                for (NSUInteger i = 0; i < range.length; i++) {
                    id b = (buffers != NULL) ? buffers[i] : nil;
                    NSUInteger o = (offsets != NULL) ? offsets[i] : 0U;
                    NSNumber *idxKey = @(range.location + i);
                    if (b != nil) {
                        binfo->_encodedBuffersByIndex[idxKey] = @[b, @(o)];
                    } else {
                        [binfo->_encodedBuffersByIndex removeObjectForKey:idxKey];
                    }
                }
                if (anyNested32F) {
                    binfo->_contains32FTexture = YES;
                }
                nearestBuf = binfo->_nearestBuffer;
                needsSyncCreate = (nearestBuf == nil && binfo->_contains32FTexture);
            }
        }
        if (needsSyncCreate) {
            ps_mtl_arg_buffer_sync_from_orig(origBuf, binfo, 0);
        } else if (nearestBuf != nil) {
            @synchronized (self) {
                ps_mtl_arg_encoder_bind_orig_imp(self, nearestBuf, off, elem, hasElem);
                BOOL pushed2 = NO;
                IMP imp2 = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_argenc_set_dbufs_imps, &s_mtl_cache_argenc_set_dbufs, self, &pushed2);
                @try {
                    if (imp2 != NULL) {
                        ((void (*)(id, SEL, const id __unsafe_unretained *, const NSUInteger *, NSRange))imp2)(
                            self, sel, anyNested ? stackBufs : buffers, offsets, range);
                    }
                } @finally {
                    ps_pop_orig_imp_frame(pushed2);
                    ps_mtl_arg_encoder_bind_orig_imp(self, origBuf, off, elem, hasElem);
                }
            }
        }
    }
}

- (void) pm_ps_mtl_argenc_setRenderPipelineState:(id)pipeline atIndex:(NSUInteger)index {
    const void *caller = __builtin_return_address(0);
    SEL sel = sel_registerName("setRenderPipelineState:atIndex:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_argenc_set_rpipe_imps, &s_mtl_cache_argenc_set_rpipe, self, &pushed);
    if (origIMP == NULL) {
        return;
    }
    @try {
        ((void (*)(id, SEL, id, NSUInteger))origIMP)(self, sel, pipeline, index);
    } @finally {
        ps_pop_orig_imp_frame(pushed);
    }
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(caller) &&
        (pt_is_compat13_7_active() || pt_get_spoofed_max_apple_gpu_family() < 1007)) {
        PSMTLArgEncoderState *state = ps_mtl_arg_encoder_state(self, NO);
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
            return;
        }
        PSMTLArgBuffer32FInfo *binfo = ps_mtl_arg_buffer_info(origBuf, pipeline != nil);
        id nearestBuf = nil;
        if (binfo != nil) {
            @synchronized (origBuf) {
                if (pipeline != nil) {
                    binfo->_encodedRenderPipelinesByIndex[@(index)] = pipeline;
                } else {
                    [binfo->_encodedRenderPipelinesByIndex removeObjectForKey:@(index)];
                }
                nearestBuf = binfo->_nearestBuffer;
            }
        }
        if (nearestBuf != nil) {
            PSMTLPipeline32FInfo *pinfo = (pipeline != nil) ? objc_getAssociatedObject(pipeline, &kPSMTLPipeline32FInfoKey) : nil;
            id targetPipe = (pinfo != nil) ? ([pinfo nearestPipeline] ?: pipeline) : pipeline;
            @synchronized (self) {
                ps_mtl_arg_encoder_bind_orig_imp(self, nearestBuf, off, elem, hasElem);
                BOOL pushed2 = NO;
                IMP imp2 = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_argenc_set_rpipe_imps, &s_mtl_cache_argenc_set_rpipe, self, &pushed2);
                @try {
                    if (imp2 != NULL) {
                        ((void (*)(id, SEL, id, NSUInteger))imp2)(self, sel, targetPipe, index);
                    }
                } @finally {
                    ps_pop_orig_imp_frame(pushed2);
                    ps_mtl_arg_encoder_bind_orig_imp(self, origBuf, off, elem, hasElem);
                }
            }
        }
    }
}

- (void) pm_ps_mtl_argenc_setRenderPipelineStates:(const id __unsafe_unretained *)pipelines withRange:(NSRange)range {
    const void *caller = __builtin_return_address(0);
    SEL sel = sel_registerName("setRenderPipelineStates:withRange:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_argenc_set_rpipes_imps, &s_mtl_cache_argenc_set_rpipes, self, &pushed);
    if (origIMP == NULL) {
        return;
    }
    @try {
        ((void (*)(id, SEL, const id __unsafe_unretained *, NSRange))origIMP)(self, sel, pipelines, range);
    } @finally {
        ps_pop_orig_imp_frame(pushed);
    }
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(caller) &&
        (pt_is_compat13_7_active() || pt_get_spoofed_max_apple_gpu_family() < 1007) &&
        range.length > 0 && range.length <= 256) {
        PSMTLArgEncoderState *state = ps_mtl_arg_encoder_state(self, NO);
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
            return;
        }
        PSMTLArgBuffer32FInfo *binfo = ps_mtl_arg_buffer_info(origBuf, pipelines != NULL);
        id nearestBuf = nil;
        if (binfo != nil) {
            @synchronized (origBuf) {
                for (NSUInteger i = 0; i < range.length; i++) {
                    id p = (pipelines != NULL) ? pipelines[i] : nil;
                    NSNumber *idxKey = @(range.location + i);
                    if (p != nil) {
                        binfo->_encodedRenderPipelinesByIndex[idxKey] = p;
                    } else {
                        [binfo->_encodedRenderPipelinesByIndex removeObjectForKey:idxKey];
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
            @synchronized (self) {
                ps_mtl_arg_encoder_bind_orig_imp(self, nearestBuf, off, elem, hasElem);
                BOOL pushed2 = NO;
                IMP imp2 = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_argenc_set_rpipes_imps, &s_mtl_cache_argenc_set_rpipes, self, &pushed2);
                @try {
                    if (imp2 != NULL) {
                        ((void (*)(id, SEL, const id __unsafe_unretained *, NSRange))imp2)(self, sel, stackPipes, range);
                    }
                } @finally {
                    ps_pop_orig_imp_frame(pushed2);
                    ps_mtl_arg_encoder_bind_orig_imp(self, origBuf, off, elem, hasElem);
                }
            }
        }
    }
}

- (void) pm_ps_mtl_argenc_setComputePipelineState:(id)pipeline atIndex:(NSUInteger)index {
    const void *caller = __builtin_return_address(0);
    SEL sel = sel_registerName("setComputePipelineState:atIndex:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_argenc_set_cpipe_imps, &s_mtl_cache_argenc_set_cpipe, self, &pushed);
    if (origIMP == NULL) {
        return;
    }
    @try {
        ((void (*)(id, SEL, id, NSUInteger))origIMP)(self, sel, pipeline, index);
    } @finally {
        ps_pop_orig_imp_frame(pushed);
    }
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(caller) &&
        (pt_is_compat13_7_active() || pt_get_spoofed_max_apple_gpu_family() < 1007)) {
        PSMTLArgEncoderState *state = ps_mtl_arg_encoder_state(self, NO);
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
            return;
        }
        PSMTLArgBuffer32FInfo *binfo = ps_mtl_arg_buffer_info(origBuf, pipeline != nil);
        id nearestBuf = nil;
        if (binfo != nil) {
            @synchronized (origBuf) {
                if (pipeline != nil) {
                    binfo->_encodedComputePipelinesByIndex[@(index)] = pipeline;
                } else {
                    [binfo->_encodedComputePipelinesByIndex removeObjectForKey:@(index)];
                }
                nearestBuf = binfo->_nearestBuffer;
            }
        }
        if (nearestBuf != nil) {
            PSMTLPipeline32FInfo *pinfo = (pipeline != nil) ? objc_getAssociatedObject(pipeline, &kPSMTLPipeline32FInfoKey) : nil;
            id targetPipe = (pinfo != nil) ? ([pinfo nearestPipeline] ?: pipeline) : pipeline;
            @synchronized (self) {
                ps_mtl_arg_encoder_bind_orig_imp(self, nearestBuf, off, elem, hasElem);
                BOOL pushed2 = NO;
                IMP imp2 = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_argenc_set_cpipe_imps, &s_mtl_cache_argenc_set_cpipe, self, &pushed2);
                @try {
                    if (imp2 != NULL) {
                        ((void (*)(id, SEL, id, NSUInteger))imp2)(self, sel, targetPipe, index);
                    }
                } @finally {
                    ps_pop_orig_imp_frame(pushed2);
                    ps_mtl_arg_encoder_bind_orig_imp(self, origBuf, off, elem, hasElem);
                }
            }
        }
    }
}

- (void) pm_ps_mtl_argenc_setComputePipelineStates:(const id __unsafe_unretained *)pipelines withRange:(NSRange)range {
    const void *caller = __builtin_return_address(0);
    SEL sel = sel_registerName("setComputePipelineStates:withRange:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_argenc_set_cpipes_imps, &s_mtl_cache_argenc_set_cpipes, self, &pushed);
    if (origIMP == NULL) {
        return;
    }
    @try {
        ((void (*)(id, SEL, const id __unsafe_unretained *, NSRange))origIMP)(self, sel, pipelines, range);
    } @finally {
        ps_pop_orig_imp_frame(pushed);
    }
    if (pt_is_bypass_enabled() &&
        !ps_is_effective_system_or_playtools_caller(caller) &&
        (pt_is_compat13_7_active() || pt_get_spoofed_max_apple_gpu_family() < 1007) &&
        range.length > 0 && range.length <= 256) {
        PSMTLArgEncoderState *state = ps_mtl_arg_encoder_state(self, NO);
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
            return;
        }
        PSMTLArgBuffer32FInfo *binfo = ps_mtl_arg_buffer_info(origBuf, pipelines != NULL);
        id nearestBuf = nil;
        if (binfo != nil) {
            @synchronized (origBuf) {
                for (NSUInteger i = 0; i < range.length; i++) {
                    id p = (pipelines != NULL) ? pipelines[i] : nil;
                    NSNumber *idxKey = @(range.location + i);
                    if (p != nil) {
                        binfo->_encodedComputePipelinesByIndex[idxKey] = p;
                    } else {
                        [binfo->_encodedComputePipelinesByIndex removeObjectForKey:idxKey];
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
            @synchronized (self) {
                ps_mtl_arg_encoder_bind_orig_imp(self, nearestBuf, off, elem, hasElem);
                BOOL pushed2 = NO;
                IMP imp2 = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_argenc_set_cpipes_imps, &s_mtl_cache_argenc_set_cpipes, self, &pushed2);
                @try {
                    if (imp2 != NULL) {
                        ((void (*)(id, SEL, const id __unsafe_unretained *, NSRange))imp2)(self, sel, stackPipes, range);
                    }
                } @finally {
                    ps_pop_orig_imp_frame(pushed2);
                    ps_mtl_arg_encoder_bind_orig_imp(self, origBuf, off, elem, hasElem);
                }
            }
        }
    }
}

- (id) pm_ps_mtl_newComputePipelineStateWithFunction:(id)function error:(NSError **)error NS_RETURNS_RETAINED {
    const void *caller = __builtin_return_address(0);
    BOOL appCaller = !ps_is_effective_system_or_playtools_caller(caller);
    uint64_t compileT0 = appCaller ? pt_telemetry_continuous_ns_now() : 0ULL;
    SEL sel = sel_registerName("newComputePipelineStateWithFunction:error:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_new_comp_pipe_fn_imps, &s_mtl_cache_new_comp_pipe_fn, self, &pushed);
    id pipe = nil;
    if (origIMP != NULL) {
        typedef id (*Fn)(id, SEL, id, NSError **) NS_RETURNS_RETAINED;
        @try {
            pipe = ((Fn)origIMP)(self, sel, function, error);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    if (appCaller) {
        pt_mtl_record_compile_since(compileT0);
        if (pipe != nil && ps_mtl_needs_32f_emulation()) {
            ps_mtl_attach_compute_pipeline_32f_info(pipe, self, function, nil, NO, 0U);
        }
    }
    return pipe;
}

- (void) pm_ps_mtl_newComputePipelineStateWithFunction:(id)function
                                     completionHandler:(void (^)(id pipeline, NSError *error))completionHandler {
    const void *caller = __builtin_return_address(0);
    BOOL appCaller = !ps_is_effective_system_or_playtools_caller(caller);
    uint64_t compileT0 = appCaller ? pt_telemetry_continuous_ns_now() : 0ULL;
    void (^effectiveHandler)(id, NSError *) = completionHandler;
    if (appCaller && completionHandler != nil) {
        BOOL attach32F = (ps_mtl_needs_32f_emulation() && function != nil &&
                          objc_getAssociatedObject(function, &kPSMTLFunction32FInfoKey) != nil);
        id dev = self;
        void (^origHandler)(id, NSError *) = [completionHandler copy];
        effectiveHandler = ^(id pipe, NSError *error) {
            pt_mtl_record_compile_since(compileT0);
            if (attach32F && pipe != nil) {
                ps_mtl_attach_compute_pipeline_32f_info(pipe, dev, function, nil, NO, 0U);
            }
            origHandler(pipe, error);
        };
    }
    SEL sel = sel_registerName("newComputePipelineStateWithFunction:completionHandler:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_new_comp_pipe_fn_async_imps, &s_mtl_cache_new_comp_pipe_fn_async, self, &pushed);
    if (origIMP != NULL) {
        @try {
            ((void (*)(id, SEL, id, id))origIMP)(self, sel, function, effectiveHandler);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
}

- (id) pm_ps_mtl_newComputePipelineStateWithFunction:(id)function
                                             options:(NSUInteger)options
                                          reflection:(id __autoreleasing *)reflection
                                               error:(NSError **)error NS_RETURNS_RETAINED {
    const void *caller = __builtin_return_address(0);
    BOOL appCaller = !ps_is_effective_system_or_playtools_caller(caller);
    uint64_t compileT0 = appCaller ? pt_telemetry_continuous_ns_now() : 0ULL;
    SEL sel = sel_registerName("newComputePipelineStateWithFunction:options:reflection:error:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_new_comp_pipe_fn_opts_imps, &s_mtl_cache_new_comp_pipe_fn_opts, self, &pushed);
    id pipe = nil;
    if (origIMP != NULL) {
        typedef id (*Fn)(id, SEL, id, NSUInteger, id __autoreleasing *, NSError **) NS_RETURNS_RETAINED;
        @try {
            pipe = ((Fn)origIMP)(self, sel, function, options, reflection, error);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    if (appCaller) {
        pt_mtl_record_compile_since(compileT0);
        if (pipe != nil && ps_mtl_needs_32f_emulation()) {
            ps_mtl_attach_compute_pipeline_32f_info(pipe, self, function, nil, YES, options);
        }
    }
    return pipe;
}

- (void) pm_ps_mtl_newComputePipelineStateWithFunction:(id)function
                                               options:(NSUInteger)options
                                     completionHandler:(void (^)(id pipeline, id reflection, NSError *error))completionHandler {
    const void *caller = __builtin_return_address(0);
    BOOL appCaller = !ps_is_effective_system_or_playtools_caller(caller);
    uint64_t compileT0 = appCaller ? pt_telemetry_continuous_ns_now() : 0ULL;
    void (^effectiveHandler)(id, id, NSError *) = completionHandler;
    if (appCaller && completionHandler != nil) {
        BOOL attach32F = (ps_mtl_needs_32f_emulation() && function != nil &&
                          objc_getAssociatedObject(function, &kPSMTLFunction32FInfoKey) != nil);
        id dev = self;
        void (^origHandler)(id, id, NSError *) = [completionHandler copy];
        effectiveHandler = ^(id pipe, id refl, NSError *error) {
            pt_mtl_record_compile_since(compileT0);
            if (attach32F && pipe != nil) {
                ps_mtl_attach_compute_pipeline_32f_info(pipe, dev, function, nil, YES, options);
            }
            origHandler(pipe, refl, error);
        };
    }
    SEL sel = sel_registerName("newComputePipelineStateWithFunction:options:completionHandler:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_new_comp_pipe_fn_opts_async_imps, &s_mtl_cache_new_comp_pipe_fn_opts_async, self, &pushed);
    if (origIMP != NULL) {
        @try {
            ((void (*)(id, SEL, id, NSUInteger, id))origIMP)(self, sel, function, options, effectiveHandler);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
}

- (id) pm_ps_mtl_newComputePipelineStateWithDescriptor:(id)descriptor
                                                 error:(NSError **)error NS_RETURNS_RETAINED {
    const void *caller = __builtin_return_address(0);
    BOOL appCaller = !ps_is_effective_system_or_playtools_caller(caller);
    uint64_t compileT0 = appCaller ? pt_telemetry_continuous_ns_now() : 0ULL;
    SEL sel = sel_registerName("newComputePipelineStateWithDescriptor:error:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_new_comp_pipe_desc_imps, &s_mtl_cache_new_comp_pipe_desc, self, &pushed);
    id pipe = nil;
    if (origIMP != NULL) {
        typedef id (*Fn)(id, SEL, id, NSError **) NS_RETURNS_RETAINED;
        @try {
            pipe = ((Fn)origIMP)(self, sel, descriptor, error);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    if (appCaller) {
        pt_mtl_record_compile_since(compileT0);
        if (pipe != nil && ps_mtl_needs_32f_emulation()) {
            ps_mtl_attach_compute_pipeline_32f_info(pipe, self, nil, descriptor, NO, 0U);
        }
    }
    return pipe;
}

- (void) pm_ps_mtl_newComputePipelineStateWithDescriptor:(id)descriptor
                                       completionHandler:(void (^)(id pipeline, NSError *error))completionHandler {
    const void *caller = __builtin_return_address(0);
    BOOL appCaller = !ps_is_effective_system_or_playtools_caller(caller);
    uint64_t compileT0 = appCaller ? pt_telemetry_continuous_ns_now() : 0ULL;
    void (^effectiveHandler)(id, NSError *) = completionHandler;
    if (appCaller && completionHandler != nil) {
        BOOL attach32F = (ps_mtl_needs_32f_emulation() && descriptor != nil);
        id dev = self;
        id descCopy = (attach32F && [descriptor respondsToSelector:@selector(copy)]) ? [descriptor copy] : nil;
        void (^origHandler)(id, NSError *) = [completionHandler copy];
        effectiveHandler = ^(id pipe, NSError *error) {
            pt_mtl_record_compile_since(compileT0);
            if (attach32F && pipe != nil) {
                ps_mtl_attach_compute_pipeline_32f_info(pipe, dev, nil, descCopy ?: descriptor, NO, 0U);
            }
            origHandler(pipe, error);
        };
    }
    SEL sel = sel_registerName("newComputePipelineStateWithDescriptor:completionHandler:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_new_comp_pipe_desc_async_imps, &s_mtl_cache_new_comp_pipe_desc_async, self, &pushed);
    if (origIMP != NULL) {
        @try {
            ((void (*)(id, SEL, id, id))origIMP)(self, sel, descriptor, effectiveHandler);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
}

- (id) pm_ps_mtl_newComputePipelineStateWithDescriptor:(id)descriptor
                                               options:(NSUInteger)options
                                            reflection:(id __autoreleasing *)reflection
                                                 error:(NSError **)error NS_RETURNS_RETAINED {
    const void *caller = __builtin_return_address(0);
    BOOL appCaller = !ps_is_effective_system_or_playtools_caller(caller);
    uint64_t compileT0 = appCaller ? pt_telemetry_continuous_ns_now() : 0ULL;
    SEL sel = sel_registerName("newComputePipelineStateWithDescriptor:options:reflection:error:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_new_comp_pipe_desc_opts_imps, &s_mtl_cache_new_comp_pipe_desc_opts, self, &pushed);
    id pipe = nil;
    if (origIMP != NULL) {
        typedef id (*Fn)(id, SEL, id, NSUInteger, id __autoreleasing *, NSError **) NS_RETURNS_RETAINED;
        @try {
            pipe = ((Fn)origIMP)(self, sel, descriptor, options, reflection, error);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    if (appCaller) {
        pt_mtl_record_compile_since(compileT0);
        if (pipe != nil && ps_mtl_needs_32f_emulation()) {
            ps_mtl_attach_compute_pipeline_32f_info(pipe, self, nil, descriptor, YES, options);
        }
    }
    return pipe;
}

- (void) pm_ps_mtl_newComputePipelineStateWithDescriptor:(id)descriptor
                                                 options:(NSUInteger)options
                                       completionHandler:(void (^)(id pipeline, id reflection, NSError *error))completionHandler {
    const void *caller = __builtin_return_address(0);
    BOOL appCaller = !ps_is_effective_system_or_playtools_caller(caller);
    uint64_t compileT0 = appCaller ? pt_telemetry_continuous_ns_now() : 0ULL;
    void (^effectiveHandler)(id, id, NSError *) = completionHandler;
    if (appCaller && completionHandler != nil) {
        BOOL attach32F = (ps_mtl_needs_32f_emulation() && descriptor != nil);
        id dev = self;
        id descCopy = (attach32F && [descriptor respondsToSelector:@selector(copy)]) ? [descriptor copy] : nil;
        void (^origHandler)(id, id, NSError *) = [completionHandler copy];
        effectiveHandler = ^(id pipe, id refl, NSError *error) {
            pt_mtl_record_compile_since(compileT0);
            if (attach32F && pipe != nil) {
                ps_mtl_attach_compute_pipeline_32f_info(pipe, dev, nil, descCopy ?: descriptor, YES, options);
            }
            origHandler(pipe, refl, error);
        };
    }
    SEL sel = sel_registerName("newComputePipelineStateWithDescriptor:options:completionHandler:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_new_comp_pipe_desc_opts_async_imps, &s_mtl_cache_new_comp_pipe_desc_opts_async, self, &pushed);
    if (origIMP != NULL) {
        @try {
            ((void (*)(id, SEL, id, NSUInteger, id))origIMP)(self, sel, descriptor, options, effectiveHandler);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
}

- (id) pm_ps_mtl_newRenderPipelineStateWithDescriptor:(id)descriptor error:(NSError **)error NS_RETURNS_RETAINED {
    const void *caller = __builtin_return_address(0);
    BOOL appCaller = !ps_is_effective_system_or_playtools_caller(caller);
    uint64_t compileT0 = appCaller ? pt_telemetry_continuous_ns_now() : 0ULL;
    SEL sel = sel_registerName("newRenderPipelineStateWithDescriptor:error:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_new_rend_pipe_desc_imps, &s_mtl_cache_new_rend_pipe_desc, self, &pushed);
    id pipe = nil;
    if (origIMP != NULL) {
        typedef id (*Fn)(id, SEL, id, NSError **) NS_RETURNS_RETAINED;
        @try {
            pipe = ((Fn)origIMP)(self, sel, descriptor, error);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    if (appCaller) {
        pt_mtl_record_compile_since(compileT0);
        if (pipe != nil && ps_mtl_needs_32f_emulation()) {
            ps_mtl_attach_render_pipeline_32f_info(pipe, self, descriptor, NO, 0U);
        }
    }
    return pipe;
}

- (void) pm_ps_mtl_newRenderPipelineStateWithDescriptor:(id)descriptor
                                      completionHandler:(void (^)(id pipeline, NSError *error))completionHandler {
    const void *caller = __builtin_return_address(0);
    BOOL appCaller = !ps_is_effective_system_or_playtools_caller(caller);
    uint64_t compileT0 = appCaller ? pt_telemetry_continuous_ns_now() : 0ULL;
    void (^effectiveHandler)(id, NSError *) = completionHandler;
    if (appCaller && completionHandler != nil) {
        BOOL attach32F = (ps_mtl_needs_32f_emulation() && descriptor != nil);
        id dev = self;
        id descCopy = (attach32F && [descriptor respondsToSelector:@selector(copy)]) ? [descriptor copy] : nil;
        void (^origHandler)(id, NSError *) = [completionHandler copy];
        effectiveHandler = ^(id pipe, NSError *error) {
            pt_mtl_record_compile_since(compileT0);
            if (attach32F && pipe != nil) {
                ps_mtl_attach_render_pipeline_32f_info(pipe, dev, descCopy ?: descriptor, NO, 0U);
            }
            origHandler(pipe, error);
        };
    }
    SEL sel = sel_registerName("newRenderPipelineStateWithDescriptor:completionHandler:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_new_rend_pipe_desc_async_imps, &s_mtl_cache_new_rend_pipe_desc_async, self, &pushed);
    if (origIMP != NULL) {
        @try {
            ((void (*)(id, SEL, id, id))origIMP)(self, sel, descriptor, effectiveHandler);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
}

- (id) pm_ps_mtl_newRenderPipelineStateWithDescriptor:(id)descriptor
                                              options:(NSUInteger)options
                                           reflection:(id __autoreleasing *)reflection
                                                error:(NSError **)error NS_RETURNS_RETAINED {
    const void *caller = __builtin_return_address(0);
    BOOL appCaller = !ps_is_effective_system_or_playtools_caller(caller);
    uint64_t compileT0 = appCaller ? pt_telemetry_continuous_ns_now() : 0ULL;
    SEL sel = sel_registerName("newRenderPipelineStateWithDescriptor:options:reflection:error:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_new_rend_pipe_desc_opts_imps, &s_mtl_cache_new_rend_pipe_desc_opts, self, &pushed);
    id pipe = nil;
    if (origIMP != NULL) {
        typedef id (*Fn)(id, SEL, id, NSUInteger, id __autoreleasing *, NSError **) NS_RETURNS_RETAINED;
        @try {
            pipe = ((Fn)origIMP)(self, sel, descriptor, options, reflection, error);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    if (appCaller) {
        pt_mtl_record_compile_since(compileT0);
        if (pipe != nil && ps_mtl_needs_32f_emulation()) {
            ps_mtl_attach_render_pipeline_32f_info(pipe, self, descriptor, YES, options);
        }
    }
    return pipe;
}

- (void) pm_ps_mtl_newRenderPipelineStateWithDescriptor:(id)descriptor
                                                options:(NSUInteger)options
                                      completionHandler:(void (^)(id pipeline, id reflection, NSError *error))completionHandler {
    const void *caller = __builtin_return_address(0);
    BOOL appCaller = !ps_is_effective_system_or_playtools_caller(caller);
    uint64_t compileT0 = appCaller ? pt_telemetry_continuous_ns_now() : 0ULL;
    void (^effectiveHandler)(id, id, NSError *) = completionHandler;
    if (appCaller && completionHandler != nil) {
        BOOL attach32F = (ps_mtl_needs_32f_emulation() && descriptor != nil);
        id dev = self;
        id descCopy = (attach32F && [descriptor respondsToSelector:@selector(copy)]) ? [descriptor copy] : nil;
        void (^origHandler)(id, id, NSError *) = [completionHandler copy];
        effectiveHandler = ^(id pipe, id refl, NSError *error) {
            pt_mtl_record_compile_since(compileT0);
            if (attach32F && pipe != nil) {
                ps_mtl_attach_render_pipeline_32f_info(pipe, dev, descCopy ?: descriptor, YES, options);
            }
            origHandler(pipe, refl, error);
        };
    }
    SEL sel = sel_registerName("newRenderPipelineStateWithDescriptor:options:completionHandler:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_new_rend_pipe_desc_opts_async_imps, &s_mtl_cache_new_rend_pipe_desc_opts_async, self, &pushed);
    if (origIMP != NULL) {
        @try {
            ((void (*)(id, SEL, id, NSUInteger, id))origIMP)(self, sel, descriptor, options, effectiveHandler);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
}

- (id) pm_ps_mtl_newTextureWithDescriptor:(id)descriptor NS_RETURNS_RETAINED {
    const void *caller = __builtin_return_address(0);
    SEL sel = sel_registerName("newTextureWithDescriptor:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_new_texture_imps, &s_mtl_cache_new_texture, self, &pushed);
    id tex = nil;
    if (origIMP != NULL) {
        typedef id (*PTMTLNewTexOrigFn)(id, SEL, id) NS_RETURNS_RETAINED;
        @try {
            tex = ((PTMTLNewTexOrigFn)origIMP)(self, sel, descriptor);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    if (tex != nil && descriptor != nil && ps_mtl_needs_32f_emulation() &&
        !ps_is_effective_system_or_playtools_caller(caller)) {
        SEL pfSel = sel_registerName("pixelFormat");
        if ([descriptor respondsToSelector:pfSel]) {
            NSUInteger pf = ((NSUInteger (*)(id, SEL))objc_msgSend)(descriptor, pfSel);
            if (ps_mtl_is_32f_float_format(pf)) {
                objc_setAssociatedObject(tex, &kPSMTLTextureIs32FKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
        }
    }
    return tex;
}

- (id) pm_ps_mtl_newSamplerStateWithDescriptor:(id)descriptor NS_RETURNS_RETAINED {
    const void *caller = __builtin_return_address(0);
    SEL sel = sel_registerName("newSamplerStateWithDescriptor:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_new_sampler_imps, &s_mtl_cache_new_sampler, self, &pushed);
    id sampler = nil;
    typedef id (*PTMTLNewSamplerOrigFn)(id, SEL, id) NS_RETURNS_RETAINED;
    if (origIMP != NULL) {
        @try {
            sampler = ((PTMTLNewSamplerOrigFn)origIMP)(self, sel, descriptor);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    if (origIMP != NULL && sampler != nil && descriptor != nil &&
        ps_mtl_needs_32f_emulation() &&
        !ps_is_effective_system_or_playtools_caller(caller) &&
        [descriptor respondsToSelector:@selector(copy)]) {
        SEL minSel = sel_registerName("minFilter");
        SEL magSel = sel_registerName("magFilter");
        SEL mipSel = sel_registerName("mipFilter");
        NSUInteger minF = [descriptor respondsToSelector:minSel] ? ((NSUInteger (*)(id, SEL))objc_msgSend)(descriptor, minSel) : 0U;
        NSUInteger magF = [descriptor respondsToSelector:magSel] ? ((NSUInteger (*)(id, SEL))objc_msgSend)(descriptor, magSel) : 0U;
        NSUInteger mipF = [descriptor respondsToSelector:mipSel] ? ((NSUInteger (*)(id, SEL))objc_msgSend)(descriptor, mipSel) : 0U;
        if (minF == 1U || magF == 1U || mipF == 2U) {
            id patchedDesc = [descriptor copy];
            if (patchedDesc != nil) {
                SEL setMinSel = sel_registerName("setMinFilter:");
                SEL setMagSel = sel_registerName("setMagFilter:");
                SEL setMipSel = sel_registerName("setMipFilter:");
                if (minF == 1U && [patchedDesc respondsToSelector:setMinSel]) {
                    ((void (*)(id, SEL, NSUInteger))objc_msgSend)(patchedDesc, setMinSel, 0U);
                }
                if (magF == 1U && [patchedDesc respondsToSelector:setMagSel]) {
                    ((void (*)(id, SEL, NSUInteger))objc_msgSend)(patchedDesc, setMagSel, 0U);
                }
                if (mipF == 2U && [patchedDesc respondsToSelector:setMipSel]) {
                    ((void (*)(id, SEL, NSUInteger))objc_msgSend)(patchedDesc, setMipSel, 1U);
                }
                BOOL pushedFallback = NO;
                IMP fallbackIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_new_sampler_imps, &s_mtl_cache_new_sampler, self, &pushedFallback);
                if (fallbackIMP != NULL) {
                    id fallback = nil;
                    @try {
                        fallback = ((PTMTLNewSamplerOrigFn)fallbackIMP)(self, sel, patchedDesc);
                    } @finally {
                        ps_pop_orig_imp_frame(pushedFallback);
                    }
                    if (fallback != nil) {
                        objc_setAssociatedObject(sampler, &kPSMTLSamplerNearestFallbackKey, fallback,
                                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    }
                }
            }
        }
    }
    return sampler;
}

- (id) pm_ps_mtl_newCommandQueue NS_RETURNS_RETAINED {
    SEL sel = sel_registerName("newCommandQueue");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_new_cmdqueue_imps, &s_mtl_cache_new_cmdqueue, self, &pushed);
    id queue = nil;
    if (origIMP != NULL) {
        typedef id (*PTMTLNewCQOrigFn)(id, SEL) NS_RETURNS_RETAINED;
        @try {
            queue = ((PTMTLNewCQOrigFn)origIMP)(self, sel);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    if (queue != nil) {
        ps_swizzle_mtl_command_queue_class(object_getClass(queue));
    }
    return queue;
}

- (id) pm_ps_mtl_newCommandQueueWithMaxCommandBufferCount:(NSUInteger)count NS_RETURNS_RETAINED {
    SEL sel = sel_registerName("newCommandQueueWithMaxCommandBufferCount:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_new_cmdqueue_cnt_imps, &s_mtl_cache_new_cmdqueue_cnt, self, &pushed);
    id queue = nil;
    if (origIMP != NULL) {
        typedef id (*PTMTLNewCQCntOrigFn)(id, SEL, NSUInteger) NS_RETURNS_RETAINED;
        @try {
            queue = ((PTMTLNewCQCntOrigFn)origIMP)(self, sel, count);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    if (queue != nil) {
        ps_swizzle_mtl_command_queue_class(object_getClass(queue));
    }
    return queue;
}

- (id) pm_ps_mtl_newDynamicLibrary:(id)library error:(NSError **)error NS_RETURNS_RETAINED {
    if (pt_is_bypass_enabled() &&
        pt_is_compat13_7_active() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        if (error != NULL) {
            *error = pt_mtl_make_compat13_unsupported_error(@"MTLLibraryErrorDomain", 1, @"Dynamic Metal libraries");
        }
        return nil;
    }
    SEL sel = sel_registerName("newDynamicLibrary:error:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_new_dynlib_imps, self, &pushed);
    if (origIMP != NULL) {
        typedef id (*PTMTLNewDynLibOrigFn)(id, SEL, id, NSError **) NS_RETURNS_RETAINED;
        @try {
            return ((PTMTLNewDynLibOrigFn)origIMP)(self, sel, library, error);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    return nil;
}

- (id) pm_ps_mtl_newDynamicLibraryWithURL:(NSURL *)url error:(NSError **)error NS_RETURNS_RETAINED {
    if (pt_is_bypass_enabled() &&
        pt_is_compat13_7_active() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        if (error != NULL) {
            *error = pt_mtl_make_compat13_unsupported_error(@"MTLLibraryErrorDomain", 1, @"Dynamic Metal libraries");
        }
        return nil;
    }
    SEL sel = sel_registerName("newDynamicLibraryWithURL:error:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_new_dynlib_url_imps, self, &pushed);
    if (origIMP != NULL) {
        typedef id (*PTMTLNewDynLibURLOrigFn)(id, SEL, NSURL *, NSError **) NS_RETURNS_RETAINED;
        @try {
            return ((PTMTLNewDynLibURLOrigFn)origIMP)(self, sel, url, error);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    return nil;
}

- (id) pm_ps_mtl_newVisibleFunctionTableWithDescriptor:(id)descriptor NS_RETURNS_RETAINED {
    if (pt_is_bypass_enabled() &&
        pt_is_compat13_7_active() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return nil;
    }
    SEL sel = sel_registerName("newVisibleFunctionTableWithDescriptor:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_new_vis_fn_tbl_imps, self, &pushed);
    if (origIMP != NULL) {
        typedef id (*PTMTLNewVisFnTblOrigFn)(id, SEL, id) NS_RETURNS_RETAINED;
        @try {
            return ((PTMTLNewVisFnTblOrigFn)origIMP)(self, sel, descriptor);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    return nil;
}

- (id) pm_ps_mtl_newLibraryWithStitchedDescriptor:(id)descriptor error:(NSError **)error NS_RETURNS_RETAINED {
    if (pt_is_bypass_enabled() &&
        pt_is_compat13_7_active() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        if (error != NULL) {
            *error = pt_mtl_make_compat13_unsupported_error(@"MTLLibraryErrorDomain", 1, @"Stitched Metal libraries");
        }
        return nil;
    }
    SEL sel = sel_registerName("newLibraryWithStitchedDescriptor:error:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_new_stitched_lib_imps, self, &pushed);
    if (origIMP != NULL) {
        typedef id (*PTMTLNewStitchedOrigFn)(id, SEL, id, NSError **) NS_RETURNS_RETAINED;
        @try {
            return ((PTMTLNewStitchedOrigFn)origIMP)(self, sel, descriptor, error);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    return nil;
}

- (void) pm_ps_mtl_newLibraryWithStitchedDescriptor:(id)descriptor
                                  completionHandler:(void (^)(id _Nullable, NSError * _Nullable))completionHandler {
    if (pt_is_bypass_enabled() &&
        pt_is_compat13_7_active() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        if (completionHandler != nil) {
            NSError *err = pt_mtl_make_compat13_unsupported_error(@"MTLLibraryErrorDomain", 1, @"Stitched Metal libraries");
            completionHandler(nil, err);
        }
        return;
    }
    SEL sel = sel_registerName("newLibraryWithStitchedDescriptor:completionHandler:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_new_stitched_lib_async_imps, self, &pushed);
    if (origIMP != NULL) {
        @try {
            ((void (*)(id, SEL, id, void (^)(id _Nullable, NSError * _Nullable)))origIMP)(self, sel, descriptor, completionHandler);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
}

- (id) pm_ps_mtl_newAccelerationStructureWithSize:(NSUInteger)size NS_RETURNS_RETAINED {
    if (pt_is_bypass_enabled() &&
        pt_is_compat13_7_active() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return nil;
    }
    SEL sel = sel_registerName("newAccelerationStructureWithSize:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_new_accel_struct_sz_imps, self, &pushed);
    if (origIMP != NULL) {
        typedef id (*PTMTLNewAccelSzOrigFn)(id, SEL, NSUInteger) NS_RETURNS_RETAINED;
        @try {
            return ((PTMTLNewAccelSzOrigFn)origIMP)(self, sel, size);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    return nil;
}

- (id) pm_ps_mtl_newBinaryArchiveWithDescriptor:(id)descriptor error:(NSError **)error NS_RETURNS_RETAINED {
    if (pt_is_bypass_enabled() &&
        pt_is_compat13_7_active() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        if (error != NULL) {
            *error = pt_mtl_make_compat13_unsupported_error(@"MTLBinaryArchiveErrorDomain", 1, @"Binary archives");
        }
        return nil;
    }
    SEL sel = sel_registerName("newBinaryArchiveWithDescriptor:error:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_new_binarch_imps, self, &pushed);
    if (origIMP != NULL) {
        typedef id (*PTMTLNewBinArchOrigFn)(id, SEL, id, NSError **) NS_RETURNS_RETAINED;
        @try {
            return ((PTMTLNewBinArchOrigFn)origIMP)(self, sel, descriptor, error);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    return nil;
}

- (id) pm_ps_mtl_newAccelerationStructureWithDescriptor:(id)descriptor NS_RETURNS_RETAINED {
    if (pt_is_bypass_enabled() &&
        pt_is_compat13_7_active() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return nil;
    }
    SEL sel = sel_registerName("newAccelerationStructureWithDescriptor:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_new_accel_struct_imps, self, &pushed);
    if (origIMP != NULL) {
        typedef id (*PTMTLNewAccelOrigFn)(id, SEL, id) NS_RETURNS_RETAINED;
        @try {
            return ((PTMTLNewAccelOrigFn)origIMP)(self, sel, descriptor);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    return nil;
}

- (id) pm_ps_mtl_newCounterSampleBufferWithDescriptor:(id)descriptor error:(NSError **)error NS_RETURNS_RETAINED {
    if (pt_is_bypass_enabled() &&
        pt_is_compat13_7_active() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        if (error != NULL) {
            *error = pt_mtl_make_compat13_unsupported_error(@"MTLCounterErrorDomain", 1, @"Counter sample buffers");
        }
        return nil;
    }
    SEL sel = sel_registerName("newCounterSampleBufferWithDescriptor:error:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_new_counter_buf_imps, self, &pushed);
    if (origIMP != NULL) {
        typedef id (*PTMTLNewCounterOrigFn)(id, SEL, id, NSError **) NS_RETURNS_RETAINED;
        @try {
            return ((PTMTLNewCounterOrigFn)origIMP)(self, sel, descriptor, error);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    return nil;
}

- (id) pm_ps_mtl_newIntersectionFunctionTableWithDescriptor:(id)descriptor NS_RETURNS_RETAINED {
    if (pt_is_bypass_enabled() &&
        pt_is_compat13_7_active() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        return nil;
    }
    SEL sel = sel_registerName("newIntersectionFunctionTableWithDescriptor:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_new_intersect_tbl_imps, self, &pushed);
    if (origIMP != NULL) {
        typedef id (*PTMTLNewIntersectOrigFn)(id, SEL, id) NS_RETURNS_RETAINED;
        @try {
            return ((PTMTLNewIntersectOrigFn)origIMP)(self, sel, descriptor);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    return nil;
}

- (id) pm_ps_mtl_cq_commandBuffer {
    SEL sel = sel_registerName("commandBuffer");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_cq_cmdbuf_imps, &s_mtl_cache_cq_cmdbuf, self, &pushed);
    id cb = nil;
    if (origIMP != NULL) {
        @try {
            cb = ((id (*)(id, SEL))origIMP)(self, sel);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    if (cb != nil) {
        ps_swizzle_mtl_command_buffer_class(object_getClass(cb));
    }
    return cb;
}

- (id) pm_ps_mtl_cq_commandBufferWithUnretainedReferences {
    SEL sel = sel_registerName("commandBufferWithUnretainedReferences");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_cq_cmdbuf_unret_imps, &s_mtl_cache_cq_cmdbuf_unret, self, &pushed);
    id cb = nil;
    if (origIMP != NULL) {
        @try {
            cb = ((id (*)(id, SEL))origIMP)(self, sel);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    if (cb != nil) {
        ps_swizzle_mtl_command_buffer_class(object_getClass(cb));
    }
    return cb;
}

- (id) pm_ps_mtl_cb_computeCommandEncoder {
    SEL sel = sel_registerName("computeCommandEncoder");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_cb_comp_enc_imps, &s_mtl_cache_cb_comp_enc, self, &pushed);
    id enc = nil;
    if (origIMP != NULL) {
        @try {
            enc = ((id (*)(id, SEL))origIMP)(self, sel);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    if (enc != nil) {
        ps_swizzle_mtl_compute_encoder_class(object_getClass(enc));
    }
    return enc;
}

- (id) pm_ps_mtl_cb_computeCommandEncoderWithDescriptor:(id)descriptor {
    SEL sel = sel_registerName("computeCommandEncoderWithDescriptor:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_cb_comp_enc_desc_imps, &s_mtl_cache_cb_comp_enc_desc, self, &pushed);
    id enc = nil;
    if (origIMP != NULL) {
        @try {
            enc = ((id (*)(id, SEL, id))origIMP)(self, sel, descriptor);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    if (enc != nil) {
        ps_swizzle_mtl_compute_encoder_class(object_getClass(enc));
    }
    return enc;
}

- (id) pm_ps_mtl_cb_computeCommandEncoderWithDispatchType:(NSUInteger)dispatchType {
    SEL sel = sel_registerName("computeCommandEncoderWithDispatchType:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_cb_comp_enc_disp_imps, &s_mtl_cache_cb_comp_enc_disp, self, &pushed);
    id enc = nil;
    if (origIMP != NULL) {
        @try {
            enc = ((id (*)(id, SEL, NSUInteger))origIMP)(self, sel, dispatchType);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    if (enc != nil) {
        ps_swizzle_mtl_compute_encoder_class(object_getClass(enc));
    }
    return enc;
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
            uint32_t gpu_us = 0U, kernel_us = 0U;
            if ([cb respondsToSelector:@selector(GPUStartTime)] && [cb respondsToSelector:@selector(GPUEndTime)]) {
                CFTimeInterval gs = ((CFTimeInterval (*)(id, SEL))objc_msgSend)(cb, sel_registerName("GPUStartTime"));
                CFTimeInterval ge = ((CFTimeInterval (*)(id, SEL))objc_msgSend)(cb, sel_registerName("GPUEndTime"));
                if (ge > gs && gs > 0.0) {
                    double dus = (ge - gs) * 1e6;
                    if (dus > 0.0 && dus < 1e7) {
                        gpu_us = (uint32_t)dus;
                    }
                }
            }
            if ([cb respondsToSelector:@selector(kernelStartTime)] && [cb respondsToSelector:@selector(kernelEndTime)]) {
                CFTimeInterval ks = ((CFTimeInterval (*)(id, SEL))objc_msgSend)(cb, sel_registerName("kernelStartTime"));
                CFTimeInterval ke = ((CFTimeInterval (*)(id, SEL))objc_msgSend)(cb, sel_registerName("kernelEndTime"));
                if (ke > ks && ks > 0.0) {
                    double dus = (ke - ks) * 1e6;
                    if (dus > 0.0 && dus < 1e7) {
                        kernel_us = (uint32_t)dus;
                    }
                }
            }
            if (gpu_us > 0U || kernel_us > 0U) {
                pt_telemetry_record_gpu_pass_us(gpu_us, kernel_us);
            }
        };
        ((void (*)(id, SEL, id))objc_msgSend)(cmdBuf, sel_registerName("addCompletedHandler:"), blk);
    }
}

- (void) pm_ps_mtl_cb_presentDrawable:(id)drawable {
    pt_mtl_record_present(self, drawable);
    SEL sel = sel_registerName("presentDrawable:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_cb_present_imps, &s_mtl_cache_cb_present, self, &pushed);
    if (origIMP != NULL) {
        @try {
            ((void (*)(id, SEL, id))origIMP)(self, sel, drawable);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
}

- (void) pm_ps_mtl_cb_presentDrawable:(id)drawable atTime:(CFTimeInterval)presentationTime {
    pt_mtl_record_present(self, drawable);
    SEL sel = sel_registerName("presentDrawable:atTime:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_cb_present_at_imps, &s_mtl_cache_cb_present_at, self, &pushed);
    if (origIMP != NULL) {
        @try {
            ((void (*)(id, SEL, id, CFTimeInterval))origIMP)(self, sel, drawable, presentationTime);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
}

- (void) pm_ps_mtl_cb_presentDrawable:(id)drawable afterMinimumDuration:(CFTimeInterval)duration {
    pt_mtl_record_present(self, drawable);
    SEL sel = sel_registerName("presentDrawable:afterMinimumDuration:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_cb_present_after_imps, &s_mtl_cache_cb_present_after, self, &pushed);
    if (origIMP != NULL) {
        @try {
            ((void (*)(id, SEL, id, CFTimeInterval))origIMP)(self, sel, drawable, duration);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
}

- (id) pm_ps_mtl_cb_renderCommandEncoderWithDescriptor:(id)descriptor {
    SEL sel = sel_registerName("renderCommandEncoderWithDescriptor:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_cb_rend_enc_imps, &s_mtl_cache_cb_rend_enc, self, &pushed);
    id enc = nil;
    if (origIMP != NULL) {
        @try {
            enc = ((id (*)(id, SEL, id))origIMP)(self, sel, descriptor);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    if (enc != nil) {
        ps_swizzle_mtl_render_encoder_class(object_getClass(enc));
    }
    return enc;
}

- (void) pm_ps_mtl_cenc_setComputePipelineState:(id)pipeline {
    const void *caller = __builtin_return_address(0);
    id effPipeline = pipeline;
    if (pipeline != nil && ps_mtl_needs_32f_emulation() &&
        !ps_is_effective_system_or_playtools_caller(caller)) {
        PSMTLPipeline32FInfo *pinfo = objc_getAssociatedObject(pipeline, &kPSMTLPipeline32FInfoKey);
        PSMTLEncoderBindingState *state = ps_mtl_encoder_state(self, (pinfo != nil));
        if (state != nil) {
            BOOL has32F = NO;
            os_unfair_lock_lock(&state->_lock);
            state->_currentPipeline = pipeline;
            has32F = (state->_tex32FCount > 0U);
            os_unfair_lock_unlock(&state->_lock);
            if (has32F && pinfo != nil) {
                effPipeline = [pinfo nearestPipeline] ?: pipeline;
            }
        }
    }
    SEL sel = sel_registerName("setComputePipelineState:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_cenc_set_pipe_imps, &s_mtl_cache_cenc_set_pipe, self, &pushed);
    if (origIMP != NULL) {
        @try {
            ((void (*)(id, SEL, id))origIMP)(self, sel, effPipeline);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
}

- (void) pm_ps_mtl_cenc_setTexture:(id)texture atIndex:(NSUInteger)index {
    const void *caller = __builtin_return_address(0);
    SEL sel = sel_registerName("setTexture:atIndex:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_cenc_set_tex_imps, &s_mtl_cache_cenc_set_tex, self, &pushed);
    if (origIMP != NULL) {
        @try {
            ((void (*)(id, SEL, id, NSUInteger))origIMP)(self, sel, texture, index);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    if (!ps_is_effective_system_or_playtools_caller(caller)) {
        id __unsafe_unretained singleTex = texture;
        ps_mtl_encoder_record_textures(self, PSMTLEncoderStageCompute, &singleTex, NSMakeRange(index, 1));
    }
}

- (void) pm_ps_mtl_cenc_setTextures:(const id __unsafe_unretained *)textures withRange:(NSRange)range {
    const void *caller = __builtin_return_address(0);
    SEL sel = sel_registerName("setTextures:withRange:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_cenc_set_texs_imps, &s_mtl_cache_cenc_set_texs, self, &pushed);
    if (origIMP != NULL) {
        @try {
            ((void (*)(id, SEL, const id __unsafe_unretained *, NSRange))origIMP)(self, sel, textures, range);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    if (!ps_is_effective_system_or_playtools_caller(caller) && range.length > 0) {
        ps_mtl_encoder_record_textures(self, PSMTLEncoderStageCompute, textures, range);
    }
}

- (void) pm_ps_mtl_cenc_setSamplerState:(id)sampler atIndex:(NSUInteger)index {
    const void *caller = __builtin_return_address(0);
    id effSampler = ps_is_effective_system_or_playtools_caller(caller)
        ? sampler
        : ps_mtl_encoder_record_sampler(self, PSMTLEncoderStageCompute, sampler, NO, 0.0f, 0.0f, index);
    SEL sel = sel_registerName("setSamplerState:atIndex:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_cenc_set_samp_imps, &s_mtl_cache_cenc_set_samp, self, &pushed);
    if (origIMP != NULL) {
        @try {
            ((void (*)(id, SEL, id, NSUInteger))origIMP)(self, sel, effSampler, index);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
}

- (void) pm_ps_mtl_cenc_setSamplerState:(id)sampler
                            lodMinClamp:(float)lodMinClamp
                            lodMaxClamp:(float)lodMaxClamp
                                atIndex:(NSUInteger)index {
    const void *caller = __builtin_return_address(0);
    id effSampler = ps_is_effective_system_or_playtools_caller(caller)
        ? sampler
        : ps_mtl_encoder_record_sampler(self, PSMTLEncoderStageCompute, sampler, YES, lodMinClamp, lodMaxClamp, index);
    SEL sel = sel_registerName("setSamplerState:lodMinClamp:lodMaxClamp:atIndex:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_cenc_set_samp_lod_imps, &s_mtl_cache_cenc_set_samp_lod, self, &pushed);
    if (origIMP != NULL) {
        @try {
            ((void (*)(id, SEL, id, float, float, NSUInteger))origIMP)(
                self, sel, effSampler, lodMinClamp, lodMaxClamp, index);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
}

- (void) pm_ps_mtl_cenc_setSamplerStates:(const id __unsafe_unretained *)samplers withRange:(NSRange)range {
    const void *caller = __builtin_return_address(0);
    SEL sel = sel_registerName("setSamplerStates:withRange:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_cenc_set_samps_imps, &s_mtl_cache_cenc_set_samps, self, &pushed);
    if (origIMP == NULL) {
        return;
    }
    const id __unsafe_unretained *effSamplers = samplers;
    if (!ps_is_effective_system_or_playtools_caller(caller) && samplers != NULL && range.length > 0 && range.length <= 256) {
        id __unsafe_unretained stackBuf[256];
        BOOL changed = NO;
        for (NSUInteger i = 0; i < range.length; i++) {
            id origS = samplers[i];
            id effS = ps_mtl_encoder_record_sampler(self, PSMTLEncoderStageCompute, origS, NO, 0.0f, 0.0f, range.location + i);
            stackBuf[i] = effS;
            if (effS != origS) {
                changed = YES;
            }
        }
        effSamplers = changed ? stackBuf : samplers;
        @try {
            ((void (*)(id, SEL, const id __unsafe_unretained *, NSRange))origIMP)(self, sel, effSamplers, range);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
        return;
    }
    @try {
        ((void (*)(id, SEL, const id __unsafe_unretained *, NSRange))origIMP)(self, sel, samplers, range);
    } @finally {
        ps_pop_orig_imp_frame(pushed);
    }
}

- (void) pm_ps_mtl_cenc_setSamplerStates:(const id __unsafe_unretained *)samplers
                            lodMinClamps:(const float *)lodMinClamps
                            lodMaxClamps:(const float *)lodMaxClamps
                               withRange:(NSRange)range {
    const void *caller = __builtin_return_address(0);
    SEL sel = sel_registerName("setSamplerStates:lodMinClamps:lodMaxClamps:withRange:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_cenc_set_samps_lod_imps, &s_mtl_cache_cenc_set_samps_lod, self, &pushed);
    if (origIMP == NULL) {
        return;
    }
    if (!ps_is_effective_system_or_playtools_caller(caller) && samplers != NULL && range.length > 0 && range.length <= 256) {
        id __unsafe_unretained stackBuf[256];
        BOOL changed = NO;
        for (NSUInteger i = 0; i < range.length; i++) {
            id origS = samplers[i];
            float minL = (lodMinClamps != NULL) ? lodMinClamps[i] : 0.0f;
            float maxL = (lodMaxClamps != NULL) ? lodMaxClamps[i] : 0.0f;
            id effS = ps_mtl_encoder_record_sampler(self, PSMTLEncoderStageCompute, origS, YES, minL, maxL, range.location + i);
            stackBuf[i] = effS;
            if (effS != origS) {
                changed = YES;
            }
        }
        const id __unsafe_unretained *effSamplers = changed ? stackBuf : samplers;
        @try {
            ((void (*)(id, SEL, const id __unsafe_unretained *, const float *, const float *, NSRange))origIMP)(
                self, sel, effSamplers, lodMinClamps, lodMaxClamps, range);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
        return;
    }
    @try {
        ((void (*)(id, SEL, const id __unsafe_unretained *, const float *, const float *, NSRange))origIMP)(
            self, sel, samplers, lodMinClamps, lodMaxClamps, range);
    } @finally {
        ps_pop_orig_imp_frame(pushed);
    }
}

- (void) pm_ps_mtl_cenc_setBuffer:(id)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index {
    const void *caller = __builtin_return_address(0);
    id effBuffer = ps_is_effective_system_or_playtools_caller(caller)
        ? buffer
        : ps_mtl_encoder_record_buffer(self, PSMTLEncoderStageCompute, buffer, offset, index);
    SEL sel = sel_registerName("setBuffer:offset:atIndex:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_cenc_set_buf_imps, &s_mtl_cache_cenc_set_buf, self, &pushed);
    if (origIMP != NULL) {
        @try {
            ((void (*)(id, SEL, id, NSUInteger, NSUInteger))origIMP)(self, sel, effBuffer, offset, index);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
}

- (void) pm_ps_mtl_cenc_setBuffers:(const id __unsafe_unretained *)buffers
                           offsets:(const NSUInteger *)offsets
                         withRange:(NSRange)range {
    const void *caller = __builtin_return_address(0);
    SEL sel = sel_registerName("setBuffers:offsets:withRange:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_cenc_set_bufs_imps, &s_mtl_cache_cenc_set_bufs, self, &pushed);
    if (origIMP == NULL) {
        return;
    }
    if (!ps_is_effective_system_or_playtools_caller(caller) && buffers != NULL && range.length > 0 && range.length <= 256) {
        id __unsafe_unretained stackBuf[256];
        BOOL changed = NO;
        for (NSUInteger i = 0; i < range.length; i++) {
            id origB = buffers[i];
            NSUInteger off = (offsets != NULL) ? offsets[i] : 0U;
            id effB = ps_mtl_encoder_record_buffer(self, PSMTLEncoderStageCompute, origB, off, range.location + i);
            stackBuf[i] = effB;
            if (effB != origB) {
                changed = YES;
            }
        }
        const id __unsafe_unretained *effBuffers = changed ? stackBuf : buffers;
        @try {
            ((void (*)(id, SEL, const id __unsafe_unretained *, const NSUInteger *, NSRange))origIMP)(
                self, sel, effBuffers, offsets, range);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
        return;
    }
    @try {
        ((void (*)(id, SEL, const id __unsafe_unretained *, const NSUInteger *, NSRange))origIMP)(
            self, sel, buffers, offsets, range);
    } @finally {
        ps_pop_orig_imp_frame(pushed);
    }
}

- (void) pm_ps_mtl_cenc_setBufferOffset:(NSUInteger)offset atIndex:(NSUInteger)index {
    if (!ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        ps_mtl_encoder_record_buffer_offset(self, PSMTLEncoderStageCompute, offset, index);
    }
    SEL sel = sel_registerName("setBufferOffset:atIndex:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_cenc_set_buf_off_imps, &s_mtl_cache_cenc_set_buf_off, self, &pushed);
    if (origIMP != NULL) {
        @try {
            ((void (*)(id, SEL, NSUInteger, NSUInteger))origIMP)(self, sel, offset, index);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
}

- (void) pm_ps_mtl_cenc_setBytes:(const void *)bytes length:(NSUInteger)length atIndex:(NSUInteger)index {
    if (!ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        ps_mtl_encoder_record_buffer(self, PSMTLEncoderStageCompute, nil, 0U, index);
    }
    SEL sel = sel_registerName("setBytes:length:atIndex:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_cenc_set_bytes_imps, &s_mtl_cache_cenc_set_bytes, self, &pushed);
    if (origIMP != NULL) {
        @try {
            ((void (*)(id, SEL, const void *, NSUInteger, NSUInteger))origIMP)(self, sel, bytes, length, index);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
}

- (void) pm_ps_mtl_renc_setRenderPipelineState:(id)pipeline {
    const void *caller = __builtin_return_address(0);
    id effPipeline = pipeline;
    if (pipeline != nil && ps_mtl_needs_32f_emulation() &&
        !ps_is_effective_system_or_playtools_caller(caller)) {
        PSMTLPipeline32FInfo *pinfo = objc_getAssociatedObject(pipeline, &kPSMTLPipeline32FInfoKey);
        PSMTLEncoderBindingState *state = ps_mtl_encoder_state(self, (pinfo != nil));
        if (state != nil) {
            BOOL has32F = NO;
            os_unfair_lock_lock(&state->_lock);
            state->_currentPipeline = pipeline;
            has32F = (state->_tex32FCount > 0U);
            os_unfair_lock_unlock(&state->_lock);
            if (has32F && pinfo != nil) {
                effPipeline = [pinfo nearestPipeline] ?: pipeline;
            }
        }
    }
    SEL sel = sel_registerName("setRenderPipelineState:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_renc_set_pipe_imps, &s_mtl_cache_renc_set_pipe, self, &pushed);
    if (origIMP != NULL) {
        @try {
            ((void (*)(id, SEL, id))origIMP)(self, sel, effPipeline);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
}

- (void) pm_ps_mtl_renc_setFragmentTexture:(id)texture atIndex:(NSUInteger)index {
    const void *caller = __builtin_return_address(0);
    SEL sel = sel_registerName("setFragmentTexture:atIndex:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_renc_set_ftex_imps, &s_mtl_cache_renc_set_ftex, self, &pushed);
    if (origIMP != NULL) {
        @try {
            ((void (*)(id, SEL, id, NSUInteger))origIMP)(self, sel, texture, index);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    if (!ps_is_effective_system_or_playtools_caller(caller)) {
        id __unsafe_unretained singleTex = texture;
        ps_mtl_encoder_record_textures(self, PSMTLEncoderStageFragment, &singleTex, NSMakeRange(index, 1));
    }
}

- (void) pm_ps_mtl_renc_setFragmentTextures:(const id __unsafe_unretained *)textures withRange:(NSRange)range {
    const void *caller = __builtin_return_address(0);
    SEL sel = sel_registerName("setFragmentTextures:withRange:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_renc_set_ftexs_imps, &s_mtl_cache_renc_set_ftexs, self, &pushed);
    if (origIMP != NULL) {
        @try {
            ((void (*)(id, SEL, const id __unsafe_unretained *, NSRange))origIMP)(self, sel, textures, range);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    if (!ps_is_effective_system_or_playtools_caller(caller) && range.length > 0) {
        ps_mtl_encoder_record_textures(self, PSMTLEncoderStageFragment, textures, range);
    }
}

- (void) pm_ps_mtl_renc_setFragmentSamplerState:(id)sampler atIndex:(NSUInteger)index {
    const void *caller = __builtin_return_address(0);
    id effSampler = ps_is_effective_system_or_playtools_caller(caller)
        ? sampler
        : ps_mtl_encoder_record_sampler(self, PSMTLEncoderStageFragment, sampler, NO, 0.0f, 0.0f, index);
    SEL sel = sel_registerName("setFragmentSamplerState:atIndex:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_renc_set_fsamp_imps, &s_mtl_cache_renc_set_fsamp, self, &pushed);
    if (origIMP != NULL) {
        @try {
            ((void (*)(id, SEL, id, NSUInteger))origIMP)(self, sel, effSampler, index);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
}

- (void) pm_ps_mtl_renc_setFragmentSamplerState:(id)sampler
                                    lodMinClamp:(float)lodMinClamp
                                    lodMaxClamp:(float)lodMaxClamp
                                        atIndex:(NSUInteger)index {
    const void *caller = __builtin_return_address(0);
    id effSampler = ps_is_effective_system_or_playtools_caller(caller)
        ? sampler
        : ps_mtl_encoder_record_sampler(self, PSMTLEncoderStageFragment, sampler, YES, lodMinClamp, lodMaxClamp, index);
    SEL sel = sel_registerName("setFragmentSamplerState:lodMinClamp:lodMaxClamp:atIndex:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_renc_set_fsamp_lod_imps, &s_mtl_cache_renc_set_fsamp_lod, self, &pushed);
    if (origIMP != NULL) {
        @try {
            ((void (*)(id, SEL, id, float, float, NSUInteger))origIMP)(
                self, sel, effSampler, lodMinClamp, lodMaxClamp, index);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
}

- (void) pm_ps_mtl_renc_setFragmentSamplerStates:(const id __unsafe_unretained *)samplers withRange:(NSRange)range {
    const void *caller = __builtin_return_address(0);
    SEL sel = sel_registerName("setFragmentSamplerStates:withRange:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_renc_set_fsamps_imps, &s_mtl_cache_renc_set_fsamps, self, &pushed);
    if (origIMP == NULL) {
        return;
    }
    if (!ps_is_effective_system_or_playtools_caller(caller) && samplers != NULL && range.length > 0 && range.length <= 256) {
        id __unsafe_unretained stackBuf[256];
        BOOL changed = NO;
        for (NSUInteger i = 0; i < range.length; i++) {
            id origS = samplers[i];
            id effS = ps_mtl_encoder_record_sampler(self, PSMTLEncoderStageFragment, origS, NO, 0.0f, 0.0f, range.location + i);
            stackBuf[i] = effS;
            if (effS != origS) {
                changed = YES;
            }
        }
        const id __unsafe_unretained *effSamplers = changed ? stackBuf : samplers;
        @try {
            ((void (*)(id, SEL, const id __unsafe_unretained *, NSRange))origIMP)(self, sel, effSamplers, range);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
        return;
    }
    @try {
        ((void (*)(id, SEL, const id __unsafe_unretained *, NSRange))origIMP)(self, sel, samplers, range);
    } @finally {
        ps_pop_orig_imp_frame(pushed);
    }
}

- (void) pm_ps_mtl_renc_setFragmentSamplerStates:(const id __unsafe_unretained *)samplers
                                    lodMinClamps:(const float *)lodMinClamps
                                    lodMaxClamps:(const float *)lodMaxClamps
                                       withRange:(NSRange)range {
    const void *caller = __builtin_return_address(0);
    SEL sel = sel_registerName("setFragmentSamplerStates:lodMinClamps:lodMaxClamps:withRange:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_renc_set_fsamps_lod_imps, &s_mtl_cache_renc_set_fsamps_lod, self, &pushed);
    if (origIMP == NULL) {
        return;
    }
    if (!ps_is_effective_system_or_playtools_caller(caller) && samplers != NULL && range.length > 0 && range.length <= 256) {
        id __unsafe_unretained stackBuf[256];
        BOOL changed = NO;
        for (NSUInteger i = 0; i < range.length; i++) {
            id origS = samplers[i];
            float minL = (lodMinClamps != NULL) ? lodMinClamps[i] : 0.0f;
            float maxL = (lodMaxClamps != NULL) ? lodMaxClamps[i] : 0.0f;
            id effS = ps_mtl_encoder_record_sampler(self, PSMTLEncoderStageFragment, origS, YES, minL, maxL, range.location + i);
            stackBuf[i] = effS;
            if (effS != origS) {
                changed = YES;
            }
        }
        const id __unsafe_unretained *effSamplers = changed ? stackBuf : samplers;
        @try {
            ((void (*)(id, SEL, const id __unsafe_unretained *, const float *, const float *, NSRange))origIMP)(
                self, sel, effSamplers, lodMinClamps, lodMaxClamps, range);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
        return;
    }
    @try {
        ((void (*)(id, SEL, const id __unsafe_unretained *, const float *, const float *, NSRange))origIMP)(
            self, sel, samplers, lodMinClamps, lodMaxClamps, range);
    } @finally {
        ps_pop_orig_imp_frame(pushed);
    }
}

- (void) pm_ps_mtl_renc_setFragmentBuffer:(id)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index {
    const void *caller = __builtin_return_address(0);
    id effBuffer = ps_is_effective_system_or_playtools_caller(caller)
        ? buffer
        : ps_mtl_encoder_record_buffer(self, PSMTLEncoderStageFragment, buffer, offset, index);
    SEL sel = sel_registerName("setFragmentBuffer:offset:atIndex:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_renc_set_fbuf_imps, &s_mtl_cache_renc_set_fbuf, self, &pushed);
    if (origIMP != NULL) {
        @try {
            ((void (*)(id, SEL, id, NSUInteger, NSUInteger))origIMP)(self, sel, effBuffer, offset, index);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
}

- (void) pm_ps_mtl_renc_setFragmentBuffers:(const id __unsafe_unretained *)buffers
                                   offsets:(const NSUInteger *)offsets
                                 withRange:(NSRange)range {
    const void *caller = __builtin_return_address(0);
    SEL sel = sel_registerName("setFragmentBuffers:offsets:withRange:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_renc_set_fbufs_imps, &s_mtl_cache_renc_set_fbufs, self, &pushed);
    if (origIMP == NULL) {
        return;
    }
    if (!ps_is_effective_system_or_playtools_caller(caller) && buffers != NULL && range.length > 0 && range.length <= 256) {
        id __unsafe_unretained stackBuf[256];
        BOOL changed = NO;
        for (NSUInteger i = 0; i < range.length; i++) {
            id origB = buffers[i];
            NSUInteger off = (offsets != NULL) ? offsets[i] : 0U;
            id effB = ps_mtl_encoder_record_buffer(self, PSMTLEncoderStageFragment, origB, off, range.location + i);
            stackBuf[i] = effB;
            if (effB != origB) {
                changed = YES;
            }
        }
        const id __unsafe_unretained *effBuffers = changed ? stackBuf : buffers;
        @try {
            ((void (*)(id, SEL, const id __unsafe_unretained *, const NSUInteger *, NSRange))origIMP)(
                self, sel, effBuffers, offsets, range);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
        return;
    }
    @try {
        ((void (*)(id, SEL, const id __unsafe_unretained *, const NSUInteger *, NSRange))origIMP)(
            self, sel, buffers, offsets, range);
    } @finally {
        ps_pop_orig_imp_frame(pushed);
    }
}

- (void) pm_ps_mtl_renc_setFragmentBufferOffset:(NSUInteger)offset atIndex:(NSUInteger)index {
    if (!ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        ps_mtl_encoder_record_buffer_offset(self, PSMTLEncoderStageFragment, offset, index);
    }
    SEL sel = sel_registerName("setFragmentBufferOffset:atIndex:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_renc_set_fbuf_off_imps, &s_mtl_cache_renc_set_fbuf_off, self, &pushed);
    if (origIMP != NULL) {
        @try {
            ((void (*)(id, SEL, NSUInteger, NSUInteger))origIMP)(self, sel, offset, index);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
}

- (void) pm_ps_mtl_renc_setFragmentBytes:(const void *)bytes length:(NSUInteger)length atIndex:(NSUInteger)index {
    if (!ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        ps_mtl_encoder_record_buffer(self, PSMTLEncoderStageFragment, nil, 0U, index);
    }
    SEL sel = sel_registerName("setFragmentBytes:length:atIndex:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_renc_set_fbytes_imps, &s_mtl_cache_renc_set_fbytes, self, &pushed);
    if (origIMP != NULL) {
        @try {
            ((void (*)(id, SEL, const void *, NSUInteger, NSUInteger))origIMP)(self, sel, bytes, length, index);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
}

- (void) pm_ps_mtl_renc_setVertexTexture:(id)texture atIndex:(NSUInteger)index {
    const void *caller = __builtin_return_address(0);
    SEL sel = sel_registerName("setVertexTexture:atIndex:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_renc_set_vtex_imps, &s_mtl_cache_renc_set_vtex, self, &pushed);
    if (origIMP != NULL) {
        @try {
            ((void (*)(id, SEL, id, NSUInteger))origIMP)(self, sel, texture, index);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    if (!ps_is_effective_system_or_playtools_caller(caller)) {
        id __unsafe_unretained singleTex = texture;
        ps_mtl_encoder_record_textures(self, PSMTLEncoderStageVertex, &singleTex, NSMakeRange(index, 1));
    }
}

- (void) pm_ps_mtl_renc_setVertexTextures:(const id __unsafe_unretained *)textures withRange:(NSRange)range {
    const void *caller = __builtin_return_address(0);
    SEL sel = sel_registerName("setVertexTextures:withRange:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_renc_set_vtexs_imps, &s_mtl_cache_renc_set_vtexs, self, &pushed);
    if (origIMP != NULL) {
        @try {
            ((void (*)(id, SEL, const id __unsafe_unretained *, NSRange))origIMP)(self, sel, textures, range);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    if (!ps_is_effective_system_or_playtools_caller(caller) && range.length > 0) {
        ps_mtl_encoder_record_textures(self, PSMTLEncoderStageVertex, textures, range);
    }
}

- (void) pm_ps_mtl_renc_setVertexSamplerState:(id)sampler atIndex:(NSUInteger)index {
    const void *caller = __builtin_return_address(0);
    id effSampler = ps_is_effective_system_or_playtools_caller(caller)
        ? sampler
        : ps_mtl_encoder_record_sampler(self, PSMTLEncoderStageVertex, sampler, NO, 0.0f, 0.0f, index);
    SEL sel = sel_registerName("setVertexSamplerState:atIndex:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_renc_set_vsamp_imps, &s_mtl_cache_renc_set_vsamp, self, &pushed);
    if (origIMP != NULL) {
        @try {
            ((void (*)(id, SEL, id, NSUInteger))origIMP)(self, sel, effSampler, index);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
}

- (void) pm_ps_mtl_renc_setVertexSamplerState:(id)sampler
                                  lodMinClamp:(float)lodMinClamp
                                  lodMaxClamp:(float)lodMaxClamp
                                      atIndex:(NSUInteger)index {
    const void *caller = __builtin_return_address(0);
    id effSampler = ps_is_effective_system_or_playtools_caller(caller)
        ? sampler
        : ps_mtl_encoder_record_sampler(self, PSMTLEncoderStageVertex, sampler, YES, lodMinClamp, lodMaxClamp, index);
    SEL sel = sel_registerName("setVertexSamplerState:lodMinClamp:lodMaxClamp:atIndex:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_renc_set_vsamp_lod_imps, &s_mtl_cache_renc_set_vsamp_lod, self, &pushed);
    if (origIMP != NULL) {
        @try {
            ((void (*)(id, SEL, id, float, float, NSUInteger))origIMP)(
                self, sel, effSampler, lodMinClamp, lodMaxClamp, index);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
}

- (void) pm_ps_mtl_renc_setVertexSamplerStates:(const id __unsafe_unretained *)samplers withRange:(NSRange)range {
    const void *caller = __builtin_return_address(0);
    SEL sel = sel_registerName("setVertexSamplerStates:withRange:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_renc_set_vsamps_imps, &s_mtl_cache_renc_set_vsamps, self, &pushed);
    if (origIMP == NULL) {
        return;
    }
    if (!ps_is_effective_system_or_playtools_caller(caller) && samplers != NULL && range.length > 0 && range.length <= 256) {
        id __unsafe_unretained stackBuf[256];
        BOOL changed = NO;
        for (NSUInteger i = 0; i < range.length; i++) {
            id origS = samplers[i];
            id effS = ps_mtl_encoder_record_sampler(self, PSMTLEncoderStageVertex, origS, NO, 0.0f, 0.0f, range.location + i);
            stackBuf[i] = effS;
            if (effS != origS) {
                changed = YES;
            }
        }
        const id __unsafe_unretained *effSamplers = changed ? stackBuf : samplers;
        @try {
            ((void (*)(id, SEL, const id __unsafe_unretained *, NSRange))origIMP)(self, sel, effSamplers, range);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
        return;
    }
    @try {
        ((void (*)(id, SEL, const id __unsafe_unretained *, NSRange))origIMP)(self, sel, samplers, range);
    } @finally {
        ps_pop_orig_imp_frame(pushed);
    }
}

- (void) pm_ps_mtl_renc_setVertexSamplerStates:(const id __unsafe_unretained *)samplers
                                  lodMinClamps:(const float *)lodMinClamps
                                  lodMaxClamps:(const float *)lodMaxClamps
                                     withRange:(NSRange)range {
    const void *caller = __builtin_return_address(0);
    SEL sel = sel_registerName("setVertexSamplerStates:lodMinClamps:lodMaxClamps:withRange:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_renc_set_vsamps_lod_imps, &s_mtl_cache_renc_set_vsamps_lod, self, &pushed);
    if (origIMP == NULL) {
        return;
    }
    if (!ps_is_effective_system_or_playtools_caller(caller) && samplers != NULL && range.length > 0 && range.length <= 256) {
        id __unsafe_unretained stackBuf[256];
        BOOL changed = NO;
        for (NSUInteger i = 0; i < range.length; i++) {
            id origS = samplers[i];
            float minL = (lodMinClamps != NULL) ? lodMinClamps[i] : 0.0f;
            float maxL = (lodMaxClamps != NULL) ? lodMaxClamps[i] : 0.0f;
            id effS = ps_mtl_encoder_record_sampler(self, PSMTLEncoderStageVertex, origS, YES, minL, maxL, range.location + i);
            stackBuf[i] = effS;
            if (effS != origS) {
                changed = YES;
            }
        }
        const id __unsafe_unretained *effSamplers = changed ? stackBuf : samplers;
        @try {
            ((void (*)(id, SEL, const id __unsafe_unretained *, const float *, const float *, NSRange))origIMP)(
                self, sel, effSamplers, lodMinClamps, lodMaxClamps, range);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
        return;
    }
    @try {
        ((void (*)(id, SEL, const id __unsafe_unretained *, const float *, const float *, NSRange))origIMP)(
            self, sel, samplers, lodMinClamps, lodMaxClamps, range);
    } @finally {
        ps_pop_orig_imp_frame(pushed);
    }
}

- (void) pm_ps_mtl_renc_setVertexBuffer:(id)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index {
    const void *caller = __builtin_return_address(0);
    id effBuffer = ps_is_effective_system_or_playtools_caller(caller)
        ? buffer
        : ps_mtl_encoder_record_buffer(self, PSMTLEncoderStageVertex, buffer, offset, index);
    SEL sel = sel_registerName("setVertexBuffer:offset:atIndex:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_renc_set_vbuf_imps, &s_mtl_cache_renc_set_vbuf, self, &pushed);
    if (origIMP != NULL) {
        @try {
            ((void (*)(id, SEL, id, NSUInteger, NSUInteger))origIMP)(self, sel, effBuffer, offset, index);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
}

- (void) pm_ps_mtl_renc_setVertexBuffers:(const id __unsafe_unretained *)buffers
                                 offsets:(const NSUInteger *)offsets
                               withRange:(NSRange)range {
    const void *caller = __builtin_return_address(0);
    SEL sel = sel_registerName("setVertexBuffers:offsets:withRange:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_renc_set_vbufs_imps, &s_mtl_cache_renc_set_vbufs, self, &pushed);
    if (origIMP == NULL) {
        return;
    }
    if (!ps_is_effective_system_or_playtools_caller(caller) && buffers != NULL && range.length > 0 && range.length <= 256) {
        id __unsafe_unretained stackBuf[256];
        BOOL changed = NO;
        for (NSUInteger i = 0; i < range.length; i++) {
            id origB = buffers[i];
            NSUInteger off = (offsets != NULL) ? offsets[i] : 0U;
            id effB = ps_mtl_encoder_record_buffer(self, PSMTLEncoderStageVertex, origB, off, range.location + i);
            stackBuf[i] = effB;
            if (effB != origB) {
                changed = YES;
            }
        }
        const id __unsafe_unretained *effBuffers = changed ? stackBuf : buffers;
        @try {
            ((void (*)(id, SEL, const id __unsafe_unretained *, const NSUInteger *, NSRange))origIMP)(
                self, sel, effBuffers, offsets, range);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
        return;
    }
    @try {
        ((void (*)(id, SEL, const id __unsafe_unretained *, const NSUInteger *, NSRange))origIMP)(
            self, sel, buffers, offsets, range);
    } @finally {
        ps_pop_orig_imp_frame(pushed);
    }
}

- (void) pm_ps_mtl_renc_setVertexBufferOffset:(NSUInteger)offset atIndex:(NSUInteger)index {
    if (!ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        ps_mtl_encoder_record_buffer_offset(self, PSMTLEncoderStageVertex, offset, index);
    }
    SEL sel = sel_registerName("setVertexBufferOffset:atIndex:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_renc_set_vbuf_off_imps, &s_mtl_cache_renc_set_vbuf_off, self, &pushed);
    if (origIMP != NULL) {
        @try {
            ((void (*)(id, SEL, NSUInteger, NSUInteger))origIMP)(self, sel, offset, index);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
}

- (void) pm_ps_mtl_renc_setVertexBytes:(const void *)bytes length:(NSUInteger)length atIndex:(NSUInteger)index {
    if (!ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        ps_mtl_encoder_record_buffer(self, PSMTLEncoderStageVertex, nil, 0U, index);
    }
    SEL sel = sel_registerName("setVertexBytes:length:atIndex:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_cached_and_push(&s_mtl_swizzle_lock, s_mtl_orig_renc_set_vbytes_imps, &s_mtl_cache_renc_set_vbytes, self, &pushed);
    if (origIMP != NULL) {
        @try {
            ((void (*)(id, SEL, const void *, NSUInteger, NSUInteger))origIMP)(self, sel, bytes, length, index);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
}

- (void) pm_ps_mtl_opts_setLanguageVersion:(NSUInteger)ver {
    if (!ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        objc_setAssociatedObject(self, &kPSMTLCompileOptionsExplicitLangVerKey, @(ver),
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    SEL sel = sel_registerName("setLanguageVersion:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_opts_set_langver_imps, self, &pushed);
    if (origIMP != NULL) {
        @try {
            ((void (*)(id, SEL, NSUInteger))origIMP)(self, sel, ver);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
}

- (NSUInteger) pm_ps_mtl_opts_languageVersion {
    if (pt_is_bypass_enabled() &&
        pt_is_compat13_7_active() &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)) &&
        objc_getAssociatedObject(self, &kPSMTLCompileOptionsExplicitLangVerKey) == nil) {
        return ((2U << 16) | 2U);
    }
    SEL sel = sel_registerName("languageVersion");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_opts_langver_imps, self, &pushed);
    if (origIMP != NULL) {
        @try {
            return ((NSUInteger (*)(id, SEL))origIMP)(self, sel);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
    return ((2U << 16) | 2U);
}

- (id) pm_ps_mtl_opts_copyWithZone:(NSZone *)zone NS_RETURNS_RETAINED {
    SEL sel = sel_registerName("copyWithZone:");
    BOOL pushed = NO;
    IMP origIMP = ps_lookup_orig_imp_and_push(&s_mtl_swizzle_lock, s_mtl_orig_opts_copy_zone_imps, self, &pushed);
    id copied = nil;
    if (origIMP != NULL) {
        typedef id (*PTMTLOptsCopyZoneFn)(id, SEL, NSZone *) NS_RETURNS_RETAINED;
        @try {
            copied = ((PTMTLOptsCopyZoneFn)origIMP)(self, sel, zone);
        } @finally {
            ps_pop_orig_imp_frame(pushed);
        }
    }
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
        if (targetCls != Nil) {
            ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_opts_langver_imps, targetCls,
                                             sel_registerName("languageVersion"),
                                             @selector(pm_ps_mtl_opts_languageVersion));
            ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_opts_set_langver_imps, targetCls,
                                             sel_registerName("setLanguageVersion:"),
                                             @selector(pm_ps_mtl_opts_setLanguageVersion:));
            ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_opts_copy_zone_imps, targetCls,
                                             sel_registerName("copyWithZone:"),
                                             @selector(pm_ps_mtl_opts_copyWithZone:));
        }
        atomic_store_explicit(&s_mtl_compile_options_done, true, memory_order_release);
    });
}

static void ps_swizzle_mtl_arch_class(Class archCls) {
    if (archCls == Nil) {
        return;
    }
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_arch_name_imps, archCls,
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
    if (cls == Nil) {
        return;
    }
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_name_imps, cls,
                                     @selector(name), @selector(pm_mtl_device_name));
    ps_swizzle_mtl_device_sel_avoiding_nsobject(&s_mtl_orig_description_imps, cls,
                                                @selector(description), @selector(pm_ps_mtl_description));
    ps_swizzle_mtl_device_sel_avoiding_nsobject(&s_mtl_orig_debug_description_imps, cls,
                                                @selector(debugDescription), @selector(pm_ps_mtl_debugDescription));
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_formatted_description_imps, cls,
                                     sel_registerName("formattedDescription:"),
                                     @selector(pm_ps_mtl_formattedDescription:));
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_working_set_imps, cls,
                                     sel_registerName("recommendedMaxWorkingSetSize"),
                                     @selector(pm_ps_mtl_recommendedMaxWorkingSetSize));
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_max_buf_imps, cls,
                                     sel_registerName("maxBufferLength"),
                                     @selector(pm_ps_mtl_maxBufferLength));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_supports_family_imps, &s_mtl_cache_supports_family, cls,
                                            sel_registerName("supportsFamily:"),
                                            @selector(pm_ps_mtl_supportsFamily:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_supports_fset_imps, &s_mtl_cache_supports_fset, cls,
                                            sel_registerName("supportsFeatureSet:"),
                                            @selector(pm_ps_mtl_supportsFeatureSet:));
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_supports_bc_imps, cls,
                                     sel_registerName("supportsBCTextureCompression"),
                                     @selector(pm_ps_mtl_supportsBCTextureCompression));
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_supports_32f_imps, cls,
                                     sel_registerName("supports32BitFloatFiltering"),
                                     @selector(pm_ps_mtl_supports32BitFloatFiltering));
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_supports_32bit_msaa_imps, cls,
                                     sel_registerName("supports32BitMSAA"),
                                     @selector(pm_ps_mtl_supports32BitMSAA));
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_arg_buffers_imps, cls,
                                     sel_registerName("argumentBuffersSupport"),
                                     @selector(pm_ps_mtl_argumentBuffersSupport));
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_rw_tex_imps, cls,
                                     sel_registerName("readWriteTextureSupport"),
                                     @selector(pm_ps_mtl_readWriteTextureSupport));
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_is_low_power_imps, cls,
                                     sel_registerName("isLowPower"),
                                     @selector(pm_ps_mtl_isLowPower));
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_is_headless_imps, cls,
                                     sel_registerName("isHeadless"),
                                     @selector(pm_ps_mtl_isHeadless));
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_is_removable_imps, cls,
                                     sel_registerName("isRemovable"),
                                     @selector(pm_ps_mtl_isRemovable));
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_location_imps, cls,
                                     sel_registerName("location"),
                                     @selector(pm_ps_mtl_location));
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_location_number_imps, cls,
                                     sel_registerName("locationNumber"),
                                     @selector(pm_ps_mtl_locationNumber));
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_peer_group_id_imps, cls,
                                     sel_registerName("peerGroupID"),
                                     @selector(pm_ps_mtl_peerGroupID));
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_peer_index_imps, cls,
                                     sel_registerName("peerIndex"),
                                     @selector(pm_ps_mtl_peerIndex));
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_peer_count_imps, cls,
                                     sel_registerName("peerCount"),
                                     @selector(pm_ps_mtl_peerCount));
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_supports_rt_imps, cls,
                                     sel_registerName("supportsRaytracing"),
                                     @selector(pm_ps_mtl_supportsRaytracing));
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_supports_rt_render_imps, cls,
                                     sel_registerName("supportsRaytracingFromRender"),
                                     @selector(pm_ps_mtl_supportsRaytracingFromRender));
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_supports_motion_blur_imps, cls,
                                     sel_registerName("supportsPrimitiveMotionBlur"),
                                     @selector(pm_ps_mtl_supportsPrimitiveMotionBlur));
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_supports_fn_ptr_imps, cls,
                                     sel_registerName("supportsFunctionPointers"),
                                     @selector(pm_ps_mtl_supportsFunctionPointers));
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_supports_fn_ptr_render_imps, cls,
                                     sel_registerName("supportsFunctionPointersFromRender"),
                                     @selector(pm_ps_mtl_supportsFunctionPointersFromRender));
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_supports_dyn_lib_imps, cls,
                                     sel_registerName("supportsDynamicLibraries"),
                                     @selector(pm_ps_mtl_supportsDynamicLibraries));
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_supports_render_dyn_lib_imps, cls,
                                     sel_registerName("supportsRenderDynamicLibraries"),
                                     @selector(pm_ps_mtl_supportsRenderDynamicLibraries));
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_supports_pull_interp_imps, cls,
                                     sel_registerName("supportsPullModelInterpolation"),
                                     @selector(pm_ps_mtl_supportsPullModelInterpolation));
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_supports_barycentric_imps, cls,
                                     sel_registerName("supportsShaderBarycentricCoordinates"),
                                     @selector(pm_ps_mtl_supportsShaderBarycentricCoordinates));
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_are_barycentric_imps, cls,
                                     sel_registerName("areBarycentricCoordsSupported"),
                                     @selector(pm_ps_mtl_areBarycentricCoordsSupported));
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_supports_query_lod_imps, cls,
                                     sel_registerName("supportsQueryTextureLOD"),
                                     @selector(pm_ps_mtl_supportsQueryTextureLOD));
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_supports_counter_sampling_imps, cls,
                                     sel_registerName("supportsCounterSampling:"),
                                     @selector(pm_ps_mtl_supportsCounterSampling:));
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_counter_sets_imps, cls,
                                     sel_registerName("counterSets"),
                                     @selector(pm_ps_mtl_counterSets));
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_sparse_tile_size_imps, cls,
                                     sel_registerName("sparseTileSizeInBytes"),
                                     @selector(pm_ps_mtl_sparseTileSizeInBytes));
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_raster_order_groups_imps, cls,
                                     sel_registerName("areRasterOrderGroupsSupported"),
                                     @selector(pm_ps_mtl_rasterOrderGroupsSupported));
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_max_threads_tg_imps, cls,
                                     sel_registerName("maxThreadsPerThreadgroup"),
                                     @selector(pm_ps_mtl_maxThreadsPerThreadgroup));
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_max_tg_mem_imps, cls,
                                     sel_registerName("maxThreadgroupMemoryLength"),
                                     @selector(pm_ps_mtl_maxThreadgroupMemoryLength));
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_architecture_imps, cls,
                                     sel_registerName("architecture"),
                                     @selector(pm_ps_mtl_architecture));
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_new_lib_sync_imps, cls,
                                     sel_registerName("newLibraryWithSource:options:error:"),
                                     @selector(pm_ps_mtl_newLibraryWithSource:options:error:));
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_new_lib_async_imps, cls,
                                     sel_registerName("newLibraryWithSource:options:completionHandler:"),
                                     @selector(pm_ps_mtl_newLibraryWithSource:options:completionHandler:));
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_new_lib_data_imps, cls,
                                     sel_registerName("newLibraryWithData:error:"),
                                     @selector(pm_ps_mtl_newLibraryWithData:error:));
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_new_lib_url_imps, cls,
                                     sel_registerName("newLibraryWithURL:error:"),
                                     @selector(pm_ps_mtl_newLibraryWithURL:error:));
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_new_lib_file_imps, cls,
                                     sel_registerName("newLibraryWithFile:error:"),
                                     @selector(pm_ps_mtl_newLibraryWithFile:error:));
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_new_default_lib_imps, cls,
                                     sel_registerName("newDefaultLibrary"),
                                     @selector(pm_ps_mtl_newDefaultLibrary));
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_new_default_lib_bundle_imps, cls,
                                     sel_registerName("newDefaultLibraryWithBundle:error:"),
                                     @selector(pm_ps_mtl_newDefaultLibraryWithBundle:error:));
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_dev_new_arg_enc_args_imps, cls,
                                     sel_registerName("newArgumentEncoderWithArguments:"),
                                     @selector(pm_ps_mtl_newArgumentEncoderWithArguments:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_new_comp_pipe_fn_imps, &s_mtl_cache_new_comp_pipe_fn, cls,
                                            sel_registerName("newComputePipelineStateWithFunction:error:"),
                                            @selector(pm_ps_mtl_newComputePipelineStateWithFunction:error:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_new_comp_pipe_fn_async_imps, &s_mtl_cache_new_comp_pipe_fn_async, cls,
                                            sel_registerName("newComputePipelineStateWithFunction:completionHandler:"),
                                            @selector(pm_ps_mtl_newComputePipelineStateWithFunction:completionHandler:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_new_comp_pipe_fn_opts_imps, &s_mtl_cache_new_comp_pipe_fn_opts, cls,
                                            sel_registerName("newComputePipelineStateWithFunction:options:reflection:error:"),
                                            @selector(pm_ps_mtl_newComputePipelineStateWithFunction:options:reflection:error:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_new_comp_pipe_fn_opts_async_imps, &s_mtl_cache_new_comp_pipe_fn_opts_async, cls,
                                            sel_registerName("newComputePipelineStateWithFunction:options:completionHandler:"),
                                            @selector(pm_ps_mtl_newComputePipelineStateWithFunction:options:completionHandler:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_new_comp_pipe_desc_imps, &s_mtl_cache_new_comp_pipe_desc, cls,
                                            sel_registerName("newComputePipelineStateWithDescriptor:error:"),
                                            @selector(pm_ps_mtl_newComputePipelineStateWithDescriptor:error:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_new_comp_pipe_desc_async_imps, &s_mtl_cache_new_comp_pipe_desc_async, cls,
                                            sel_registerName("newComputePipelineStateWithDescriptor:completionHandler:"),
                                            @selector(pm_ps_mtl_newComputePipelineStateWithDescriptor:completionHandler:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_new_comp_pipe_desc_opts_imps, &s_mtl_cache_new_comp_pipe_desc_opts, cls,
                                            sel_registerName("newComputePipelineStateWithDescriptor:options:reflection:error:"),
                                            @selector(pm_ps_mtl_newComputePipelineStateWithDescriptor:options:reflection:error:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_new_comp_pipe_desc_opts_async_imps, &s_mtl_cache_new_comp_pipe_desc_opts_async, cls,
                                            sel_registerName("newComputePipelineStateWithDescriptor:options:completionHandler:"),
                                            @selector(pm_ps_mtl_newComputePipelineStateWithDescriptor:options:completionHandler:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_new_rend_pipe_desc_imps, &s_mtl_cache_new_rend_pipe_desc, cls,
                                            sel_registerName("newRenderPipelineStateWithDescriptor:error:"),
                                            @selector(pm_ps_mtl_newRenderPipelineStateWithDescriptor:error:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_new_rend_pipe_desc_async_imps, &s_mtl_cache_new_rend_pipe_desc_async, cls,
                                            sel_registerName("newRenderPipelineStateWithDescriptor:completionHandler:"),
                                            @selector(pm_ps_mtl_newRenderPipelineStateWithDescriptor:completionHandler:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_new_rend_pipe_desc_opts_imps, &s_mtl_cache_new_rend_pipe_desc_opts, cls,
                                            sel_registerName("newRenderPipelineStateWithDescriptor:options:reflection:error:"),
                                            @selector(pm_ps_mtl_newRenderPipelineStateWithDescriptor:options:reflection:error:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_new_rend_pipe_desc_opts_async_imps, &s_mtl_cache_new_rend_pipe_desc_opts_async, cls,
                                            sel_registerName("newRenderPipelineStateWithDescriptor:options:completionHandler:"),
                                            @selector(pm_ps_mtl_newRenderPipelineStateWithDescriptor:options:completionHandler:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_new_texture_imps, &s_mtl_cache_new_texture, cls,
                                            sel_registerName("newTextureWithDescriptor:"),
                                            @selector(pm_ps_mtl_newTextureWithDescriptor:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_new_sampler_imps, &s_mtl_cache_new_sampler, cls,
                                            sel_registerName("newSamplerStateWithDescriptor:"),
                                            @selector(pm_ps_mtl_newSamplerStateWithDescriptor:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_new_cmdqueue_imps, &s_mtl_cache_new_cmdqueue, cls,
                                            sel_registerName("newCommandQueue"),
                                            @selector(pm_ps_mtl_newCommandQueue));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_new_cmdqueue_cnt_imps, &s_mtl_cache_new_cmdqueue_cnt, cls,
                                            sel_registerName("newCommandQueueWithMaxCommandBufferCount:"),
                                            @selector(pm_ps_mtl_newCommandQueueWithMaxCommandBufferCount:));
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_new_dynlib_imps, cls,
                                     sel_registerName("newDynamicLibrary:error:"),
                                     @selector(pm_ps_mtl_newDynamicLibrary:error:));
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_new_dynlib_url_imps, cls,
                                     sel_registerName("newDynamicLibraryWithURL:error:"),
                                     @selector(pm_ps_mtl_newDynamicLibraryWithURL:error:));
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_new_vis_fn_tbl_imps, cls,
                                     sel_registerName("newVisibleFunctionTableWithDescriptor:"),
                                     @selector(pm_ps_mtl_newVisibleFunctionTableWithDescriptor:));
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_new_stitched_lib_imps, cls,
                                     sel_registerName("newLibraryWithStitchedDescriptor:error:"),
                                     @selector(pm_ps_mtl_newLibraryWithStitchedDescriptor:error:));
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_new_stitched_lib_async_imps, cls,
                                     sel_registerName("newLibraryWithStitchedDescriptor:completionHandler:"),
                                     @selector(pm_ps_mtl_newLibraryWithStitchedDescriptor:completionHandler:));
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_new_accel_struct_sz_imps, cls,
                                     sel_registerName("newAccelerationStructureWithSize:"),
                                     @selector(pm_ps_mtl_newAccelerationStructureWithSize:));
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_new_binarch_imps, cls,
                                     sel_registerName("newBinaryArchiveWithDescriptor:error:"),
                                     @selector(pm_ps_mtl_newBinaryArchiveWithDescriptor:error:));
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_new_accel_struct_imps, cls,
                                     sel_registerName("newAccelerationStructureWithDescriptor:"),
                                     @selector(pm_ps_mtl_newAccelerationStructureWithDescriptor:));
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_new_counter_buf_imps, cls,
                                     sel_registerName("newCounterSampleBufferWithDescriptor:error:"),
                                     @selector(pm_ps_mtl_newCounterSampleBufferWithDescriptor:error:));
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_new_intersect_tbl_imps, cls,
                                     sel_registerName("newIntersectionFunctionTableWithDescriptor:"),
                                     @selector(pm_ps_mtl_newIntersectionFunctionTableWithDescriptor:));
}

static void ps_swizzle_mtl_library_class(Class cls) {
    if (!ps_mtl_needs_32f_emulation() || pt_mtl_class_already_swizzled(cls)) {
        return;
    }
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_lib_new_fn_imps, cls,
                                     sel_registerName("newFunctionWithName:"),
                                     @selector(pm_ps_mtl_lib_newFunctionWithName:));
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_lib_new_fn_const_imps, cls,
                                     sel_registerName("newFunctionWithName:constantValues:error:"),
                                     @selector(pm_ps_mtl_lib_newFunctionWithName:constantValues:error:));
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_lib_new_fn_const_async_imps, cls,
                                     sel_registerName("newFunctionWithName:constantValues:completionHandler:"),
                                     @selector(pm_ps_mtl_lib_newFunctionWithName:constantValues:completionHandler:));
}

static void ps_swizzle_mtl_function_class(Class cls) {
    if (!ps_mtl_needs_32f_emulation() || pt_mtl_class_already_swizzled(cls)) {
        return;
    }
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_fn_new_arg_enc_imps, cls,
                                     sel_registerName("newArgumentEncoderWithBufferIndex:"),
                                     @selector(pm_ps_mtl_fn_newArgumentEncoderWithBufferIndex:));
    ps_swizzle_class_sel_storing_imp(&s_mtl_swizzle_lock, &s_mtl_orig_fn_new_arg_enc_refl_imps, cls,
                                     sel_registerName("newArgumentEncoderWithBufferIndex:reflection:"),
                                     @selector(pm_ps_mtl_fn_newArgumentEncoderWithBufferIndex:reflection:));
}

static void ps_swizzle_mtl_argument_encoder_class(Class cls) {
    if (!ps_mtl_needs_32f_emulation() || pt_mtl_class_already_swizzled(cls)) {
        return;
    }
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_argenc_set_buf_imps, &s_mtl_cache_argenc_set_buf, cls,
                                            sel_registerName("setArgumentBuffer:offset:"),
                                            @selector(pm_ps_mtl_argenc_setArgumentBuffer:offset:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_argenc_set_buf_arr_imps, &s_mtl_cache_argenc_set_buf_arr, cls,
                                            sel_registerName("setArgumentBuffer:startOffset:arrayElement:"),
                                            @selector(pm_ps_mtl_argenc_setArgumentBuffer:startOffset:arrayElement:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_argenc_set_samp_imps, &s_mtl_cache_argenc_set_samp, cls,
                                            sel_registerName("setSamplerState:atIndex:"),
                                            @selector(pm_ps_mtl_argenc_setSamplerState:atIndex:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_argenc_set_samps_imps, &s_mtl_cache_argenc_set_samps, cls,
                                            sel_registerName("setSamplerStates:withRange:"),
                                            @selector(pm_ps_mtl_argenc_setSamplerStates:withRange:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_argenc_set_tex_imps, &s_mtl_cache_argenc_set_tex, cls,
                                            sel_registerName("setTexture:atIndex:"),
                                            @selector(pm_ps_mtl_argenc_setTexture:atIndex:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_argenc_set_texs_imps, &s_mtl_cache_argenc_set_texs, cls,
                                            sel_registerName("setTextures:withRange:"),
                                            @selector(pm_ps_mtl_argenc_setTextures:withRange:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_argenc_set_dbuf_imps, &s_mtl_cache_argenc_set_dbuf, cls,
                                            sel_registerName("setBuffer:offset:atIndex:"),
                                            @selector(pm_ps_mtl_argenc_setBuffer:offset:atIndex:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_argenc_set_dbufs_imps, &s_mtl_cache_argenc_set_dbufs, cls,
                                            sel_registerName("setBuffers:offsets:withRange:"),
                                            @selector(pm_ps_mtl_argenc_setBuffers:offsets:withRange:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_argenc_set_rpipe_imps, &s_mtl_cache_argenc_set_rpipe, cls,
                                            sel_registerName("setRenderPipelineState:atIndex:"),
                                            @selector(pm_ps_mtl_argenc_setRenderPipelineState:atIndex:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_argenc_set_rpipes_imps, &s_mtl_cache_argenc_set_rpipes, cls,
                                            sel_registerName("setRenderPipelineStates:withRange:"),
                                            @selector(pm_ps_mtl_argenc_setRenderPipelineStates:withRange:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_argenc_set_cpipe_imps, &s_mtl_cache_argenc_set_cpipe, cls,
                                            sel_registerName("setComputePipelineState:atIndex:"),
                                            @selector(pm_ps_mtl_argenc_setComputePipelineState:atIndex:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_argenc_set_cpipes_imps, &s_mtl_cache_argenc_set_cpipes, cls,
                                            sel_registerName("setComputePipelineStates:withRange:"),
                                            @selector(pm_ps_mtl_argenc_setComputePipelineStates:withRange:));
}

static void ps_swizzle_mtl_command_queue_class(Class cls) {
    if (pt_mtl_class_already_swizzled(cls)) {
        return;
    }
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_cq_cmdbuf_imps, &s_mtl_cache_cq_cmdbuf, cls,
                                            sel_registerName("commandBuffer"),
                                            @selector(pm_ps_mtl_cq_commandBuffer));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_cq_cmdbuf_unret_imps, &s_mtl_cache_cq_cmdbuf_unret, cls,
                                            sel_registerName("commandBufferWithUnretainedReferences"),
                                            @selector(pm_ps_mtl_cq_commandBufferWithUnretainedReferences));
}

static void ps_swizzle_mtl_command_buffer_class(Class cls) {
    if (cls == Nil) {
        return;
    }
    if (!pt_mtl_class_already_swizzled(cls)) {
        ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_cb_present_imps, &s_mtl_cache_cb_present, cls,
                                                sel_registerName("presentDrawable:"),
                                                @selector(pm_ps_mtl_cb_presentDrawable:));
        ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_cb_present_at_imps, &s_mtl_cache_cb_present_at, cls,
                                                sel_registerName("presentDrawable:atTime:"),
                                                @selector(pm_ps_mtl_cb_presentDrawable:atTime:));
        ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_cb_present_after_imps, &s_mtl_cache_cb_present_after, cls,
                                                sel_registerName("presentDrawable:afterMinimumDuration:"),
                                                @selector(pm_ps_mtl_cb_presentDrawable:afterMinimumDuration:));
    }
    if (ps_mtl_needs_32f_emulation() && pt_mtl_cb_encoder_swizzle_needed_once(cls)) {
        ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_cb_comp_enc_imps, &s_mtl_cache_cb_comp_enc, cls,
                                                sel_registerName("computeCommandEncoder"),
                                                @selector(pm_ps_mtl_cb_computeCommandEncoder));
        ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_cb_comp_enc_desc_imps, &s_mtl_cache_cb_comp_enc_desc, cls,
                                                sel_registerName("computeCommandEncoderWithDescriptor:"),
                                                @selector(pm_ps_mtl_cb_computeCommandEncoderWithDescriptor:));
        ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_cb_comp_enc_disp_imps, &s_mtl_cache_cb_comp_enc_disp, cls,
                                                sel_registerName("computeCommandEncoderWithDispatchType:"),
                                                @selector(pm_ps_mtl_cb_computeCommandEncoderWithDispatchType:));
        ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_cb_rend_enc_imps, &s_mtl_cache_cb_rend_enc, cls,
                                                sel_registerName("renderCommandEncoderWithDescriptor:"),
                                                @selector(pm_ps_mtl_cb_renderCommandEncoderWithDescriptor:));
    }
}

static void ps_swizzle_mtl_compute_encoder_class(Class cls) {
    if (!ps_mtl_needs_32f_emulation() || pt_mtl_class_already_swizzled(cls)) {
        return;
    }
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_cenc_set_pipe_imps, &s_mtl_cache_cenc_set_pipe, cls,
                                            sel_registerName("setComputePipelineState:"),
                                            @selector(pm_ps_mtl_cenc_setComputePipelineState:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_cenc_set_tex_imps, &s_mtl_cache_cenc_set_tex, cls,
                                            sel_registerName("setTexture:atIndex:"),
                                            @selector(pm_ps_mtl_cenc_setTexture:atIndex:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_cenc_set_texs_imps, &s_mtl_cache_cenc_set_texs, cls,
                                            sel_registerName("setTextures:withRange:"),
                                            @selector(pm_ps_mtl_cenc_setTextures:withRange:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_cenc_set_samp_imps, &s_mtl_cache_cenc_set_samp, cls,
                                            sel_registerName("setSamplerState:atIndex:"),
                                            @selector(pm_ps_mtl_cenc_setSamplerState:atIndex:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_cenc_set_samp_lod_imps, &s_mtl_cache_cenc_set_samp_lod, cls,
                                            sel_registerName("setSamplerState:lodMinClamp:lodMaxClamp:atIndex:"),
                                            @selector(pm_ps_mtl_cenc_setSamplerState:lodMinClamp:lodMaxClamp:atIndex:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_cenc_set_samps_imps, &s_mtl_cache_cenc_set_samps, cls,
                                            sel_registerName("setSamplerStates:withRange:"),
                                            @selector(pm_ps_mtl_cenc_setSamplerStates:withRange:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_cenc_set_samps_lod_imps, &s_mtl_cache_cenc_set_samps_lod, cls,
                                            sel_registerName("setSamplerStates:lodMinClamps:lodMaxClamps:withRange:"),
                                            @selector(pm_ps_mtl_cenc_setSamplerStates:lodMinClamps:lodMaxClamps:withRange:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_cenc_set_buf_imps, &s_mtl_cache_cenc_set_buf, cls,
                                            sel_registerName("setBuffer:offset:atIndex:"),
                                            @selector(pm_ps_mtl_cenc_setBuffer:offset:atIndex:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_cenc_set_buf_off_imps, &s_mtl_cache_cenc_set_buf_off, cls,
                                            sel_registerName("setBufferOffset:atIndex:"),
                                            @selector(pm_ps_mtl_cenc_setBufferOffset:atIndex:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_cenc_set_bufs_imps, &s_mtl_cache_cenc_set_bufs, cls,
                                            sel_registerName("setBuffers:offsets:withRange:"),
                                            @selector(pm_ps_mtl_cenc_setBuffers:offsets:withRange:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_cenc_set_bytes_imps, &s_mtl_cache_cenc_set_bytes, cls,
                                            sel_registerName("setBytes:length:atIndex:"),
                                            @selector(pm_ps_mtl_cenc_setBytes:length:atIndex:));
}

static void ps_swizzle_mtl_render_encoder_class(Class cls) {
    if (!ps_mtl_needs_32f_emulation() || pt_mtl_class_already_swizzled(cls)) {
        return;
    }
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_renc_set_pipe_imps, &s_mtl_cache_renc_set_pipe, cls,
                                            sel_registerName("setRenderPipelineState:"),
                                            @selector(pm_ps_mtl_renc_setRenderPipelineState:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_renc_set_ftex_imps, &s_mtl_cache_renc_set_ftex, cls,
                                            sel_registerName("setFragmentTexture:atIndex:"),
                                            @selector(pm_ps_mtl_renc_setFragmentTexture:atIndex:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_renc_set_ftexs_imps, &s_mtl_cache_renc_set_ftexs, cls,
                                            sel_registerName("setFragmentTextures:withRange:"),
                                            @selector(pm_ps_mtl_renc_setFragmentTextures:withRange:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_renc_set_fsamp_imps, &s_mtl_cache_renc_set_fsamp, cls,
                                            sel_registerName("setFragmentSamplerState:atIndex:"),
                                            @selector(pm_ps_mtl_renc_setFragmentSamplerState:atIndex:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_renc_set_fsamp_lod_imps, &s_mtl_cache_renc_set_fsamp_lod, cls,
                                            sel_registerName("setFragmentSamplerState:lodMinClamp:lodMaxClamp:atIndex:"),
                                            @selector(pm_ps_mtl_renc_setFragmentSamplerState:lodMinClamp:lodMaxClamp:atIndex:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_renc_set_fsamps_imps, &s_mtl_cache_renc_set_fsamps, cls,
                                            sel_registerName("setFragmentSamplerStates:withRange:"),
                                            @selector(pm_ps_mtl_renc_setFragmentSamplerStates:withRange:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_renc_set_fsamps_lod_imps, &s_mtl_cache_renc_set_fsamps_lod, cls,
                                            sel_registerName("setFragmentSamplerStates:lodMinClamps:lodMaxClamps:withRange:"),
                                            @selector(pm_ps_mtl_renc_setFragmentSamplerStates:lodMinClamps:lodMaxClamps:withRange:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_renc_set_fbuf_imps, &s_mtl_cache_renc_set_fbuf, cls,
                                            sel_registerName("setFragmentBuffer:offset:atIndex:"),
                                            @selector(pm_ps_mtl_renc_setFragmentBuffer:offset:atIndex:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_renc_set_fbuf_off_imps, &s_mtl_cache_renc_set_fbuf_off, cls,
                                            sel_registerName("setFragmentBufferOffset:atIndex:"),
                                            @selector(pm_ps_mtl_renc_setFragmentBufferOffset:atIndex:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_renc_set_fbufs_imps, &s_mtl_cache_renc_set_fbufs, cls,
                                            sel_registerName("setFragmentBuffers:offsets:withRange:"),
                                            @selector(pm_ps_mtl_renc_setFragmentBuffers:offsets:withRange:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_renc_set_fbytes_imps, &s_mtl_cache_renc_set_fbytes, cls,
                                            sel_registerName("setFragmentBytes:length:atIndex:"),
                                            @selector(pm_ps_mtl_renc_setFragmentBytes:length:atIndex:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_renc_set_vtex_imps, &s_mtl_cache_renc_set_vtex, cls,
                                            sel_registerName("setVertexTexture:atIndex:"),
                                            @selector(pm_ps_mtl_renc_setVertexTexture:atIndex:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_renc_set_vtexs_imps, &s_mtl_cache_renc_set_vtexs, cls,
                                            sel_registerName("setVertexTextures:withRange:"),
                                            @selector(pm_ps_mtl_renc_setVertexTextures:withRange:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_renc_set_vsamp_imps, &s_mtl_cache_renc_set_vsamp, cls,
                                            sel_registerName("setVertexSamplerState:atIndex:"),
                                            @selector(pm_ps_mtl_renc_setVertexSamplerState:atIndex:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_renc_set_vsamp_lod_imps, &s_mtl_cache_renc_set_vsamp_lod, cls,
                                            sel_registerName("setVertexSamplerState:lodMinClamp:lodMaxClamp:atIndex:"),
                                            @selector(pm_ps_mtl_renc_setVertexSamplerState:lodMinClamp:lodMaxClamp:atIndex:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_renc_set_vsamps_imps, &s_mtl_cache_renc_set_vsamps, cls,
                                            sel_registerName("setVertexSamplerStates:withRange:"),
                                            @selector(pm_ps_mtl_renc_setVertexSamplerStates:withRange:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_renc_set_vsamps_lod_imps, &s_mtl_cache_renc_set_vsamps_lod, cls,
                                            sel_registerName("setVertexSamplerStates:lodMinClamps:lodMaxClamps:withRange:"),
                                            @selector(pm_ps_mtl_renc_setVertexSamplerStates:lodMinClamps:lodMaxClamps:withRange:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_renc_set_vbuf_imps, &s_mtl_cache_renc_set_vbuf, cls,
                                            sel_registerName("setVertexBuffer:offset:atIndex:"),
                                            @selector(pm_ps_mtl_renc_setVertexBuffer:offset:atIndex:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_renc_set_vbuf_off_imps, &s_mtl_cache_renc_set_vbuf_off, cls,
                                            sel_registerName("setVertexBufferOffset:atIndex:"),
                                            @selector(pm_ps_mtl_renc_setVertexBufferOffset:atIndex:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_renc_set_vbufs_imps, &s_mtl_cache_renc_set_vbufs, cls,
                                            sel_registerName("setVertexBuffers:offsets:withRange:"),
                                            @selector(pm_ps_mtl_renc_setVertexBuffers:offsets:withRange:));
    ps_swizzle_class_sel_storing_imp_cached(&s_mtl_swizzle_lock, &s_mtl_orig_renc_set_vbytes_imps, &s_mtl_cache_renc_set_vbytes, cls,
                                            sel_registerName("setVertexBytes:length:atIndex:"),
                                            @selector(pm_ps_mtl_renc_setVertexBytes:length:atIndex:));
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

__attribute__((visibility("hidden"))) void ps_install_metal_hooks_if_loaded(void) {
    ps_register_hidden_mtl_helper_classes();
    ps_swizzle_mtl_compile_options_if_loaded();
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
            if (mtlCreateDefault != NULL) {
                CFTypeRef devRef = mtlCreateDefault();
                if (devRef != NULL) {
                    id dev = CFBridgingRelease(devRef);
                    if (dev != nil) {
                        ps_swizzle_mtl_device_class(object_getClass(dev));
                        (void)pt_mtl_host_max_apple_family(dev);
                    }
                }
            }
#if TARGET_OS_MACCATALYST
            if (mtlCopyAll != NULL) {
                CFArrayRef devsRef = mtlCopyAll();
                if (devsRef != NULL) {
                    NSArray *devices = CFBridgingRelease(devsRef);
                    for (id dev in devices) {
                        if (dev != nil) {
                            ps_swizzle_mtl_device_class(object_getClass(dev));
                            (void)pt_mtl_host_max_apple_family(dev);
                        }
                    }
                }
            }
#endif
            atomic_store_explicit(&s_mtl_device_hooks_done, true, memory_order_release);
        });
    }
}


static void (*s_orig_dl_setPreferredFrameRateRange)(id, SEL, CAFrameRateRange) = NULL;
static CAFrameRateRange (*s_orig_dl_preferredFrameRateRange)(id, SEL) = NULL;
static void (*s_orig_dl_setPreferredFramesPerSecond)(id, SEL, NSInteger) = NULL;
static NSInteger (*s_orig_dl_preferredFramesPerSecond)(id, SEL) = NULL;
static void (*s_orig_dl_addToRunLoopForMode)(id, SEL, NSRunLoop *, NSRunLoopMode) = NULL;

static void (*s_orig_mtkview_setPreferredFramesPerSecond)(id, SEL, NSInteger) = NULL;
static NSInteger (*s_orig_mtkview_preferredFramesPerSecond)(id, SEL) = NULL;
static void (*s_orig_mtkview_didMoveToWindow)(id, SEL) = NULL;

static const char kPSDLAutoClampedKey = 0;
static const char kPSDLExplicitlySetKey = 0;
static const char kPSMTKAutoClampedKey = 0;
static const char kPSMTKExplicitlySetKey = 0;

static NSInteger ps_effective_target_frame_rate_hz(void) {
    NSInteger explicitHz = [[PlaySettings shared] targetFrameRateHz];
    if (explicitHz > 0) {
        return explicitHz;
    }
    if (![PTSafeMode isActive] && pt_is_bypass_enabled()) {
        uint32_t devMax = pt_get_device_max_fps();
        if (devMax > 0U) {
            return (NSInteger)devMax;
        }
    }
    return 0;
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

static IMP ps_replace_method_with_c_hook(Class cls, SEL sel, IMP hookIMP) {
    if (cls == Nil || sel == NULL || hookIMP == NULL) {
        return NULL;
    }
    Method m = class_getInstanceMethod(cls, sel);
    if (m == NULL) {
        return NULL;
    }
    IMP origBefore = method_getImplementation(m);
    IMP prev = class_replaceMethod(cls, sel, hookIMP, method_getTypeEncoding(m));
    IMP orig = prev ?: origBefore;
    if (orig != NULL) {
        pt_register_swizzled_imp((const void *)hookIMP, (const void *)orig);
    }
    return orig;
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
    if (s_orig_dl_setPreferredFrameRateRange != NULL) {
        s_orig_dl_setPreferredFrameRateRange(self, _cmd, range);
    }
}

static CAFrameRateRange ps_hook_dl_preferredFrameRateRange(id self, SEL _cmd) {
    if (ps_effective_target_frame_rate_hz() > 0 &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)) &&
        objc_getAssociatedObject(self, &kPSDLAutoClampedKey) != nil &&
        objc_getAssociatedObject(self, &kPSDLExplicitlySetKey) == nil) {
        return (CAFrameRateRange){ 0.0f, 0.0f, 0.0f };
    }
    if (s_orig_dl_preferredFrameRateRange != NULL) {
        return s_orig_dl_preferredFrameRateRange(self, _cmd);
    }
    return (CAFrameRateRange){ 0.0f, 0.0f, 0.0f };
}

static void ps_hook_dl_setPreferredFramesPerSecond(id self, SEL _cmd, NSInteger fps) {
    NSInteger capHz = ps_effective_target_frame_rate_hz();
    if (!ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        objc_setAssociatedObject(self, &kPSDLExplicitlySetKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(self, &kPSDLAutoClampedKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (capHz > 0) {
            NSInteger clamped = ps_clamped_legacy_fps(fps, capHz);
            PT_DEBUG_TRACE("graphics",
                           "CADisplayLink setPreferredFramesPerSecond cap=%ld %ld->%ld",
                           (long)capHz, (long)fps, (long)clamped);
            fps = clamped;
        }
    }
    if (s_orig_dl_setPreferredFramesPerSecond != NULL) {
        s_orig_dl_setPreferredFramesPerSecond(self, _cmd, fps);
    }
}

static NSInteger ps_hook_dl_preferredFramesPerSecond(id self, SEL _cmd) {
    if (ps_effective_target_frame_rate_hz() > 0 &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)) &&
        objc_getAssociatedObject(self, &kPSDLAutoClampedKey) != nil &&
        objc_getAssociatedObject(self, &kPSDLExplicitlySetKey) == nil) {
        return 0;
    }
    if (s_orig_dl_preferredFramesPerSecond != NULL) {
        return s_orig_dl_preferredFramesPerSecond(self, _cmd);
    }
    return 0;
}

static void ps_hook_dl_addToRunLoopForMode(id self, SEL _cmd, NSRunLoop *runloop, NSRunLoopMode mode) {
    NSInteger capHz = ps_effective_target_frame_rate_hz();
    if (capHz > 0 && !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        BOOL compat13 = pt_is_bypass_enabled() && pt_is_compat13_7_active();
        NSInteger curLegacyFPS = 0;
        if (s_orig_dl_preferredFramesPerSecond != NULL) {
            curLegacyFPS = s_orig_dl_preferredFramesPerSecond(self, sel_registerName("preferredFramesPerSecond"));
        }
        if (compat13) {
            // Never invoke iOS 15+ setPreferredFrameRateRange: under compat13_7
            NSInteger clampedFPS = ps_clamped_legacy_fps(curLegacyFPS, capHz);
            if (clampedFPS != curLegacyFPS && s_orig_dl_setPreferredFramesPerSecond != NULL) {
                if (objc_getAssociatedObject(self, &kPSDLExplicitlySetKey) == nil) {
                    objc_setAssociatedObject(self, &kPSDLAutoClampedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                }
                s_orig_dl_setPreferredFramesPerSecond(self, sel_registerName("setPreferredFramesPerSecond:"), clampedFPS);
            }
        } else {
            CAFrameRateRange curRange = { 0.0f, 0.0f, 0.0f };
            if (s_orig_dl_preferredFrameRateRange != NULL) {
                curRange = s_orig_dl_preferredFrameRateRange(self, sel_registerName("preferredFrameRateRange"));
            }
            BOOL keepLowerLegacyFPS = (curRange.maximum <= 0.0f && curLegacyFPS > 0 && curLegacyFPS < capHz);
            if (!keepLowerLegacyFPS && s_orig_dl_setPreferredFrameRateRange != NULL) {
                if (objc_getAssociatedObject(self, &kPSDLExplicitlySetKey) == nil &&
                    curRange.maximum <= 0.0f) {
                    objc_setAssociatedObject(self, &kPSDLAutoClampedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                }
                CAFrameRateRange clamped = ps_clamped_frame_rate_range(curRange, capHz);
                PT_DEBUG_TRACE("graphics",
                               "CADisplayLink addToRunLoop cap=%ld -> (%.1f,%.1f,%.1f)",
                               (long)capHz, clamped.minimum, clamped.maximum, clamped.preferred);
                s_orig_dl_setPreferredFrameRateRange(self, sel_registerName("setPreferredFrameRateRange:"), clamped);
            }
        }
    }
    if (s_orig_dl_addToRunLoopForMode != NULL) {
        s_orig_dl_addToRunLoopForMode(self, _cmd, runloop, mode);
    }
}

static void ps_hook_mtkview_setPreferredFramesPerSecond(id self, SEL _cmd, NSInteger fps) {
    NSInteger capHz = ps_effective_target_frame_rate_hz();
    if (!ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        objc_setAssociatedObject(self, &kPSMTKExplicitlySetKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(self, &kPSMTKAutoClampedKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (capHz > 0) {
            NSInteger clamped = ps_clamped_legacy_fps(fps, capHz);
            PT_DEBUG_TRACE("graphics",
                           "MTKView setPreferredFramesPerSecond cap=%ld %ld->%ld",
                           (long)capHz, (long)fps, (long)clamped);
            fps = clamped;
        }
    }
    if (s_orig_mtkview_setPreferredFramesPerSecond != NULL) {
        s_orig_mtkview_setPreferredFramesPerSecond(self, _cmd, fps);
    }
}

static NSInteger ps_hook_mtkview_preferredFramesPerSecond(id self, SEL _cmd) {
    if (ps_effective_target_frame_rate_hz() > 0 &&
        !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0)) &&
        objc_getAssociatedObject(self, &kPSMTKAutoClampedKey) != nil &&
        objc_getAssociatedObject(self, &kPSMTKExplicitlySetKey) == nil) {
        return 60;
    }
    if (s_orig_mtkview_preferredFramesPerSecond != NULL) {
        return s_orig_mtkview_preferredFramesPerSecond(self, _cmd);
    }
    return 60;
}

static void ps_hook_mtkview_didMoveToWindow(id self, SEL _cmd) {
    if (s_orig_mtkview_didMoveToWindow != NULL) {
        s_orig_mtkview_didMoveToWindow(self, _cmd);
    }
    NSInteger capHz = ps_effective_target_frame_rate_hz();
    if (capHz > 0 && !ps_is_effective_system_or_playtools_caller(__builtin_return_address(0))) {
        NSInteger curFPS = 0;
        if (s_orig_mtkview_preferredFramesPerSecond != NULL) {
            curFPS = s_orig_mtkview_preferredFramesPerSecond(self, sel_registerName("preferredFramesPerSecond"));
        }
        NSInteger clamped = ps_clamped_legacy_fps(curFPS, capHz);
        if (clamped != curFPS && s_orig_mtkview_setPreferredFramesPerSecond != NULL) {
            if (objc_getAssociatedObject(self, &kPSMTKExplicitlySetKey) == nil) {
                objc_setAssociatedObject(self, &kPSMTKAutoClampedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            PT_DEBUG_TRACE("graphics",
                           "MTKView didMoveToWindow cap=%ld %ld->%ld",
                           (long)capHz, (long)curFPS, (long)clamped);
            s_orig_mtkview_setPreferredFramesPerSecond(self, sel_registerName("setPreferredFramesPerSecond:"), clamped);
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
        s_orig_dl_preferredFrameRateRange = (CAFrameRateRange (*)(id, SEL))ps_replace_method_with_c_hook(
            dlCls, sel_registerName("preferredFrameRateRange"), (IMP)ps_hook_dl_preferredFrameRateRange);
        s_orig_dl_preferredFramesPerSecond = (NSInteger (*)(id, SEL))ps_replace_method_with_c_hook(
            dlCls, sel_registerName("preferredFramesPerSecond"), (IMP)ps_hook_dl_preferredFramesPerSecond);
        s_orig_dl_setPreferredFrameRateRange = (void (*)(id, SEL, CAFrameRateRange))ps_replace_method_with_c_hook(
            dlCls, sel_registerName("setPreferredFrameRateRange:"), (IMP)ps_hook_dl_setPreferredFrameRateRange);
        s_orig_dl_setPreferredFramesPerSecond = (void (*)(id, SEL, NSInteger))ps_replace_method_with_c_hook(
            dlCls, sel_registerName("setPreferredFramesPerSecond:"), (IMP)ps_hook_dl_setPreferredFramesPerSecond);
        s_orig_dl_addToRunLoopForMode = (void (*)(id, SEL, NSRunLoop *, NSRunLoopMode))ps_replace_method_with_c_hook(
            dlCls, sel_registerName("addToRunLoop:forMode:"), (IMP)ps_hook_dl_addToRunLoopForMode);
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
        s_orig_mtkview_preferredFramesPerSecond = (NSInteger (*)(id, SEL))ps_replace_method_with_c_hook(
            mtkCls, sel_registerName("preferredFramesPerSecond"), (IMP)ps_hook_mtkview_preferredFramesPerSecond);
        s_orig_mtkview_setPreferredFramesPerSecond = (void (*)(id, SEL, NSInteger))ps_replace_method_with_c_hook(
            mtkCls, sel_registerName("setPreferredFramesPerSecond:"), (IMP)ps_hook_mtkview_setPreferredFramesPerSecond);
        s_orig_mtkview_didMoveToWindow = (void (*)(id, SEL))ps_replace_method_with_c_hook(
            mtkCls, sel_registerName("didMoveToWindow"), (IMP)ps_hook_mtkview_didMoveToWindow);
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
