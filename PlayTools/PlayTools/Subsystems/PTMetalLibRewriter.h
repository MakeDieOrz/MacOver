//
//  PTMetalLibRewriter.h
//  PlayTools
//
//  Pure-C MTLB + LLVM AIR bitcode constexpr sampler filter rewriter.
//

#ifndef PTMetalLibRewriter_h
#define PTMetalLibRewriter_h

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Rewrites linear/anisotropic `constexpr sampler` constants (`@__air_sampler_state*`)
/// inside a Metal library (`MTLB`) container to `nearest` filtering so RGBA32Float
/// sampling on Apple5 (iOS 13.7 compat) matches non-32F-filtering hardware.
/// Returns `true` and allocates `*out_bytes` (`*out_len` bytes, caller must `free()`)
/// only when at least one constant was modified; otherwise returns `false`.
__attribute__((visibility("hidden"))) bool pt_metallib_rewrite_constexpr_samplers_nearest(const uint8_t *in_bytes,
                                                                                          size_t in_len,
                                                                                          uint8_t **out_bytes,
                                                                                          size_t *out_len);

#ifdef __cplusplus
}
#endif

#endif /* PTMetalLibRewriter_h */
