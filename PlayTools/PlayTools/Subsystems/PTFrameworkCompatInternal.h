//
//  PTFrameworkCompatInternal.h
//  PlayTools
//
//  Entitlement-aware fallback and degradation compatibility shims for Apple
//  frameworks that trap, throw, or hard-fail when restricted entitlements are
//  unavailable under SIP / ad-hoc re-signing.
//

#ifndef PTFrameworkCompatInternal_h
#define PTFrameworkCompatInternal_h

#import "PSInternal.h"

__attribute__((visibility("hidden"))) BOOL pt_compat_is_enabled(void);
__attribute__((visibility("hidden"))) void pt_compat_mark_hooks_ready(void);
__attribute__((visibility("hidden"))) BOOL pt_compat_hooks_are_ready(void);
__attribute__((visibility("hidden"))) BOOL pt_compat_process_has_live_entitlement(CFStringRef key);
__attribute__((visibility("hidden"))) BOOL pt_compat_process_has_live_array_entitlement(CFStringRef key);
__attribute__((visibility("hidden"))) NSString *pt_compat_resolve_error_domain(const char *symbolName,
                                                                              NSString *fallback);
__attribute__((visibility("hidden"))) NSError *pt_compat_make_error(const char *domainSymbol,
                                                                    NSString *fallbackDomain,
                                                                    NSInteger code,
                                                                    NSString *description);
__attribute__((visibility("hidden")))
@interface PTCompatProxyBase : NSObject
+ (const char *)pt_compatTargetClassName;
+ (BOOL)pt_compatReturnsFallbackVoidSignature;
+ (NSError *)pt_compatFallbackError;
@end

__attribute__((visibility("hidden"))) void pt_compat_async_err(void (^completion)(NSError *error), NSError *error);
__attribute__((visibility("hidden"))) void pt_compat_async_obj(id completion, id value);
__attribute__((visibility("hidden"))) void pt_compat_async_obj_err(id completion, id value, NSError *error);
__attribute__((visibility("hidden"))) void pt_compat_async_bool_err(void (^completion)(BOOL ok, NSError *error),
                                                                    BOOL ok,
                                                                    NSError *error);
__attribute__((visibility("hidden"))) void pt_compat_async_int_err(void (^completion)(NSInteger value, NSError *error),
                                                                   NSInteger value,
                                                                   NSError *error);
__attribute__((visibility("hidden"))) void pt_compat_async_main_bool(void (^completion)(BOOL ok), BOOL ok);
__attribute__((visibility("hidden"))) const char *pt_compat_get_block_signature(id blockObj);
__attribute__((visibility("hidden"))) void pt_compat_invoke_block_with_error(id blockObj, NSError *error);

__attribute__((visibility("hidden"))) void ps_install_cloudkit_coredata_compat_if_loaded(void);
__attribute__((visibility("hidden"))) void ps_install_services_compat_if_loaded(void);

#endif /* PTFrameworkCompatInternal_h */
