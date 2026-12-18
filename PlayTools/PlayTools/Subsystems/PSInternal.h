//
//  PSInternal.h
//  PlayTools
//
//  Shared Objective-C swizzle infrastructure & subsystem installer prototypes
//  extracted from PlayShadow.m.
//

#ifndef PSInternal_h
#define PSInternal_h

#import "PTCommon.h"
#import "PTSystemSpooferInternal.h"
#import "PTFSInternal.h"
#import "PTDyldInternal.h"
#import "PTNetworkInternal.h"

//
//  PlayShadow.m
//  PlayTools
//
//  Created by Venti on 08/03/2023.
//

#import <Foundation/Foundation.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <UIKit/UIKit.h>
#include <CommonCrypto/CommonDigest.h>
#include <dlfcn.h>
#include <errno.h>
#include <execinfo.h>
#include <fcntl.h>
#include <fnmatch.h>
#include <os/lock.h>
#include <pthread.h>
#include <stdatomic.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <time.h>
#include <unistd.h>
#import "../PTCallerAddressMath.h"
#import <PlayTools/PlayTools-Swift.h>


#define PS_SWIZZLE_MAX_ACTIVE_FRAMES 32

typedef struct {
    const void *self_ptr;
    CFMutableDictionaryRef dict;
    Class dispatched_cls;
} ps_swizzle_active_frame_t;

#define PS_IMP_INLINE_CACHE_SLOTS 4U

typedef struct {
    _Atomic(uintptr_t) key_cls;
    _Atomic(uintptr_t) matched_cls;
    _Atomic(uintptr_t) orig_imp;
} ps_imp_inline_cache_slot_t;

typedef struct {
    _Atomic uint32_t seq;
    _Atomic uint32_t count;
    ps_imp_inline_cache_slot_t slots[PS_IMP_INLINE_CACHE_SLOTS];
} ps_imp_inline_cache_t;

__attribute__((visibility("hidden")))
@interface PlayShadowLoader : NSObject
@end

__attribute__((visibility("hidden")))
@interface PSSwizzleHooks : NSObject
@end

@interface PSSwizzleHooks (PlayShadowCatalog)
- (instancetype) pm_ps_initWithPath:(NSString *)path __attribute__((objc_method_family(init)));
- (instancetype) pm_ps_initWithURL:(NSURL *)url __attribute__((objc_method_family(init)));
- (instancetype) pm_wk_cfg_init __attribute__((objc_method_family(init)));
- (instancetype) pm_wk_cfg_initWithCoder:(NSCoder *)coder __attribute__((objc_method_family(init)));
- (instancetype) pm_ps_jsc_init __attribute__((objc_method_family(init)));
- (instancetype) pm_ps_jsc_initWithVirtualMachine:(id)virtualMachine __attribute__((objc_method_family(init)));
+ (id) pm_ps_jsc_contextWithJSGlobalContextRef:(void *)jsGlobalContextRef;
- (NSURL *) pm_wk_URL;
- (NSURLRequest *) pm_wk_nav_request;
- (NSURLRequest *) pm_wk_frame_request;
- (NSArray *) pm_wk_userScripts;
- (NSURL *) pm_dic_URL;
- (NSString *) pm_currentDirectoryPath;
- (NSString *) pm_ps_portName;
- (NSString *) pm_ps_UID;
- (NSURL *) pm_ps_homeDirectoryForCurrentUser;
- (NSURL *) pm_ps_homeDirectoryForUser:(NSString *)userName;
- (NSURL *) pm_URLByResolvingSymlinksInPath;
- (NSURL *) pm_URLByStandardizingPath;
- (BOOL) pm_checkResourceIsReachableAndReturnError:(NSError **)error;
- (NSDictionary<NSURLResourceKey, id> *) pm_resourceValuesForKeys:(NSArray<NSURLResourceKey> *)keys error:(NSError **)error;
- (BOOL) pm_getResourceValue:(out id *)value forKey:(NSURLResourceKey)key error:(out NSError **)error;
- (void) pm_wk_setCustomUserAgent:(NSString *)customUserAgent;
- (void) pm_ql_setDataSource:(id)dataSource;
- (id) pm_ql_dataSource;
- (instancetype) pm_dic_initWithURL:(NSURL *)url __attribute__((objc_method_family(init)));
- (void) pm_dic_setURL:(NSURL *)url;
- (instancetype) pm_initWithActivityItems:(NSArray *)activityItems
                    applicationActivities:(NSArray *)applicationActivities __attribute__((objc_method_family(init)));
- (id) pm_loadFileURL:(NSURL *)URL allowingReadAccessToURL:(NSURL *)readAccessURL;
- (id) pm_loadFileRequest:(NSURLRequest *)request allowingReadAccessToURL:(NSURL *)readAccessURL;
- (id) pm_wk_loadRequest:(NSURLRequest *)request;
- (id) pm_wk_loadHTMLString:(NSString *)string baseURL:(NSURL *)baseURL;
- (id) pm_wk_loadData:(NSData *)data
             MIMEType:(NSString *)MIMEType
characterEncodingName:(NSString *)characterEncodingName
              baseURL:(NSURL *)baseURL;
- (void) pm_wk_removeAllUserScripts;
- (instancetype) pm_wk_initWithFrame:(CGRect)frame configuration:(id)configuration __attribute__((objc_method_family(init)));
- (instancetype) pm_wk_initWithCoder:(NSCoder *)coder __attribute__((objc_method_family(init)));
- (NSString *) pm_wk_customUserAgent;
- (BOOL) pm_ptkb_becomeFirstResponder;
- (BOOL) pm_ptkb_resignFirstResponder;
- (void) pm_ptkb_reloadInputViews;
+ (void) pm_wk_registerSchemeForCustomProtocol:(NSString *)scheme;
+ (void) pm_wk_unregisterSchemeForCustomProtocol:(NSString *)scheme;
- (id) pm_wk_cfg_urlSchemeHandlerForURLScheme:(NSString *)urlScheme;
- (void) pm_wk_cfg_setURLSchemeHandler:(id)urlSchemeHandler forURLScheme:(NSString *)urlScheme;
- (void) pm_setProtocolClasses:(NSArray<Class> *)protocolClasses;
- (NSArray<Class> *) pm_ps_protocolClasses;
- (NSDictionary *) pm_ps_connectionProxyDictionary;
- (void) pm_ps_setConnectionProxyDictionary:(NSDictionary *)proxyDict;
- (BOOL) pm_return_no;
+ (BOOL) pm_clsm_return_no;
+ (UIImage *) pm_ps_uiimage_systemImageNamed:(NSString *)name;
+ (UIImage *) pm_ps_uiimage_systemImageNamed:(NSString *)name withConfiguration:(UIImageConfiguration *)configuration;
+ (UIImage *) pm_ps_uiimage_systemImageNamed:(NSString *)name compatibleWithTraitCollection:(UITraitCollection *)traitCollection;
+ (UIImage *) pm_ps_uiimage_systemImageNamed:(NSString *)name
                               variableValue:(double)value
                           withConfiguration:(UIImageConfiguration *)configuration;
+ (UIImage *) pm_ps_uiimage_priv_systemImageNamed:(NSString *)name;
+ (UIImage *) pm_ps_uiimage_priv_systemImageNamed:(NSString *)name withConfiguration:(UIImageConfiguration *)configuration;
- (BOOL) pm_fileExistsAtPath:(NSString *)path;
- (BOOL) pm_fileExistsAtPath:(NSString *)path isDirectory:(BOOL *)isDirectory;
- (BOOL) pm_isReadableFileAtPath:(NSString *)path;
- (BOOL) pm_isWritableFileAtPath:(NSString *)path;
- (BOOL) pm_isExecutableFileAtPath:(NSString *)path;
- (BOOL) pm_isDeletableFileAtPath:(NSString *)path;
- (NSDictionary<NSFileAttributeKey, id> *) pm_attributesOfItemAtPath:(NSString *)path error:(NSError **)error;
- (NSData *) pm_contentsAtPath:(NSString *)path;
- (NSString *) pm_destinationOfSymbolicLinkAtPath:(NSString *)path error:(NSError **)error;
- (BOOL) pm_setResourceValue:(id)value forKey:(NSURLResourceKey)key error:(NSError **)error;
- (BOOL) pm_setResourceValues:(NSDictionary<NSURLResourceKey, id> *)keyedValues error:(NSError **)error;
- (NSURL *) pm_fileReferenceURL;
- (NSArray<NSString *> *) pm_contentsOfDirectoryAtPath:(NSString *)path error:(NSError **)error;
- (NSArray<NSString *> *) pm_subpathsOfDirectoryAtPath:(NSString *)path error:(NSError **)error;
- (NSArray<NSString *> *) pm_subpathsAtPath:(NSString *)path;
- (NSArray<NSURL *> *) pm_contentsOfDirectoryAtURL:(NSURL *)url
                        includingPropertiesForKeys:(NSArray<NSURLResourceKey> *)keys
                                           options:(NSDirectoryEnumerationOptions)mask
                                             error:(NSError **)error;
- (NSDictionary<NSFileAttributeKey, id> *) pm_attributesOfFileSystemForPath:(NSString *)path error:(NSError **)error;
- (NSDirectoryEnumerator<NSString *> *) pm_enumeratorAtPath:(NSString *)path;
- (NSDirectoryEnumerator<NSURL *> *) pm_enumeratorAtURL:(NSURL *)url
                             includingPropertiesForKeys:(NSArray<NSURLResourceKey> *)keys
                                                options:(NSDirectoryEnumerationOptions)mask
                                           errorHandler:(BOOL (^)(NSURL *url, NSError *error))handler;
- (id) pm_urlDirEnumeratorNextObject;
- (NSArray<NSURL *> *) pm_URLsForDirectory:(NSSearchPathDirectory)directory inDomains:(NSSearchPathDomainMask)domainMask;
- (NSURL *) pm_URLForDirectory:(NSSearchPathDirectory)directory
                      inDomain:(NSSearchPathDomainMask)domain
             appropriateForURL:(NSURL *)url
                        create:(BOOL)shouldCreate
                         error:(NSError **)error;
- (NSURL *) pm_temporaryDirectory;
- (BOOL) pm_changeCurrentDirectoryPath:(NSString *)path;
- (BOOL) pm_createDirectoryAtPath:(NSString *)path
      withIntermediateDirectories:(BOOL)createIntermediates
                       attributes:(NSDictionary<NSFileAttributeKey, id> *)attributes
                            error:(NSError **)error;
- (BOOL) pm_createDirectoryAtURL:(NSURL *)url
     withIntermediateDirectories:(BOOL)createIntermediates
                      attributes:(NSDictionary<NSFileAttributeKey, id> *)attributes
                           error:(NSError **)error;
- (BOOL) pm_createFileAtPath:(NSString *)path
                    contents:(NSData *)data
                  attributes:(NSDictionary<NSFileAttributeKey, id> *)attr;
- (BOOL) pm_removeItemAtPath:(NSString *)path error:(NSError **)error;
- (BOOL) pm_removeItemAtURL:(NSURL *)URL error:(NSError **)error;
- (BOOL) pm_copyItemAtPath:(NSString *)srcPath toPath:(NSString *)dstPath error:(NSError **)error;
- (BOOL) pm_copyItemAtURL:(NSURL *)srcURL toURL:(NSURL *)dstURL error:(NSError **)error;
- (BOOL) pm_moveItemAtPath:(NSString *)srcPath toPath:(NSString *)dstPath error:(NSError **)error;
- (BOOL) pm_moveItemAtURL:(NSURL *)srcURL toURL:(NSURL *)dstURL error:(NSError **)error;
- (BOOL) pm_linkItemAtPath:(NSString *)srcPath toPath:(NSString *)dstPath error:(NSError **)error;
- (BOOL) pm_linkItemAtURL:(NSURL *)srcURL toURL:(NSURL *)dstURL error:(NSError **)error;
- (BOOL) pm_createSymbolicLinkAtPath:(NSString *)path
                 withDestinationPath:(NSString *)destPath
                               error:(NSError **)error;
- (BOOL) pm_createSymbolicLinkAtURL:(NSURL *)url
                 withDestinationURL:(NSURL *)destURL
                              error:(NSError **)error;
- (BOOL) pm_replaceItemAtURL:(NSURL *)originalItemURL
               withItemAtURL:(NSURL *)newItemURL
              backupItemName:(NSString *)backupItemName
                     options:(NSFileManagerItemReplacementOptions)options
            resultingItemURL:(NSURL **)resultingURL
                       error:(NSError **)error;
- (id) pm_ps_allDescendantNextObject;
- (BOOL) pm_setAttributes:(NSDictionary<NSFileAttributeKey, id> *)attributes
             ofItemAtPath:(NSString *)path
                    error:(NSError **)error;
- (NSURL *) pm_ps_containerURLForSecurityApplicationGroupIdentifier:(NSString *)groupIdentifier;
- (NSString *) pm_stringByExpandingTildeInPath;
- (NSString *) pm_stringByResolvingSymlinksInPath;
- (NSString *) pm_stringByStandardizingPath;
- (NSString *) pm_ps2_stringByExpandingTildeInPath;
- (NSString *) pm_ps2_stringByResolvingSymlinksInPath;
- (NSString *) pm_ps2_stringByStandardizingPath;
+ (NSData *) pm_dataWithContentsOfFile:(NSString *)path;
+ (NSData *) pm_dataWithContentsOfFile:(NSString *)path options:(NSDataReadingOptions)readOptionsMask error:(NSError **)errorPtr;
+ (NSData *) pm_dataWithContentsOfURL:(NSURL *)url options:(NSDataReadingOptions)readOptionsMask error:(NSError **)errorPtr;
- (BOOL) pm_data_writeToFile:(NSString *)path options:(NSDataWritingOptions)writeOptionsMask error:(NSError **)errorPtr;
- (BOOL) pm_data_writeToURL:(NSURL *)url options:(NSDataWritingOptions)writeOptionsMask error:(NSError **)errorPtr;
+ (NSArray *) pm_arrayWithContentsOfFile:(NSString *)path;
+ (NSArray *) pm_arrayWithContentsOfURL:(NSURL *)url;
+ (NSArray *) pm_arrayWithContentsOfURL:(NSURL *)url error:(NSError * __autoreleasing *)error;
- (instancetype) pm_arr_initWithContentsOfFile:(NSString *)path __attribute__((objc_method_family(init)));
- (instancetype) pm_arr_initWithContentsOfURL:(NSURL *)url __attribute__((objc_method_family(init)));
- (instancetype) pm_arr_initWithContentsOfURL:(NSURL *)url error:(NSError * __autoreleasing *)error __attribute__((objc_method_family(init)));
+ (NSDictionary *) pm_dictionaryWithContentsOfURL:(NSURL *)url error:(NSError * __autoreleasing *)error;
- (instancetype) pm_dict_initWithContentsOfFile:(NSString *)path __attribute__((objc_method_family(init)));
- (instancetype) pm_dict_initWithContentsOfURL:(NSURL *)url __attribute__((objc_method_family(init)));
- (instancetype) pm_dict_initWithContentsOfURL:(NSURL *)url error:(NSError * __autoreleasing *)error __attribute__((objc_method_family(init)));
+ (NSString *) pm_stringWithContentsOfFile:(NSString *)path encoding:(NSStringEncoding)enc error:(NSError **)error;
+ (NSString *) pm_stringWithContentsOfURL:(NSURL *)url encoding:(NSStringEncoding)enc error:(NSError **)error;
- (BOOL) pm_str_writeToFile:(NSString *)path atomically:(BOOL)useAuxiliaryFile encoding:(NSStringEncoding)enc error:(NSError **)error;
- (BOOL) pm_str_writeToURL:(NSURL *)url atomically:(BOOL)useAuxiliaryFile encoding:(NSStringEncoding)enc error:(NSError **)error;
- (NSDictionary<NSString *, id> *) pm_ps_persistentDomainForName:(NSString *)domainName;
- (NSDictionary<NSString *, id> *) pm_ps_volatileDomainForName:(NSString *)domainName;
- (void) pm_ps_setPersistentDomain:(NSDictionary<NSString *, id> *)domain forName:(NSString *)domainName;
- (void) pm_ps_removePersistentDomainForName:(NSString *)domainName;
@end

// Swizzle infrastructure (defined in PlayShadow.m)
enum {
    PS_HOOK_INSTANCE = 0,
    PS_HOOK_CLASS = 1 << 0,
    PS_HOOK_ONLY_IF_OWN_METHOD = 1 << 1
};

typedef struct {
    const char *origSelectorName;
    const char *hookSelectorName;
    uint8_t flags;
} ps_dynamic_hook_spec_t;

typedef struct {
    const char *className;
    const ps_dynamic_hook_spec_t *specs;
    size_t specCount;
    const char *const *hiddenClasses;
    size_t hiddenClassCount;
    _Atomic bool installed;
    dispatch_once_t onceToken;
} ps_dynamic_hook_group_t;

#define PS_ARRAY_COUNT(arr) (sizeof(arr) / sizeof((arr)[0]))
#define PS_HOOK_SPEC_INST(orig, hook) { (orig), (hook), PS_HOOK_INSTANCE }
#define PS_HOOK_SPEC_CLS(orig, hook) { (orig), (hook), PS_HOOK_CLASS }
#define PS_HOOK_SPEC_OWN_INST(orig, hook) { (orig), (hook), PS_HOOK_ONLY_IF_OWN_METHOD }
#define PS_HOOK_GROUP(cls, specArr) { (cls), (specArr), PS_ARRAY_COUNT(specArr), NULL, 0, false, 0 }
#define PS_HOOK_GROUP_HIDDEN(cls, specArr, hiddenArr) { (cls), (specArr), PS_ARRAY_COUNT(specArr), (hiddenArr), PS_ARRAY_COUNT(hiddenArr), false, 0 }

__attribute__((visibility("hidden"))) void ps_install_dynamic_hook_groups(
    ps_dynamic_hook_group_t *groups,
    size_t groupCount);
__attribute__((visibility("hidden"))) void ps_replace_imp_with_backup(
    Class cls,
    SEL origSel,
    IMP hookIMP,
    IMP *outOrigIMP,
    BOOL isClassMethod);
__attribute__((visibility("hidden"))) void ps_swizzle_instance_method(Class cls, SEL origSelector, SEL newSelector);
__attribute__((visibility("hidden"))) void ps_replace_instance_method(Class cls, SEL origSelector, SEL newSelector);
__attribute__((visibility("hidden"))) void ps_swizzle_class_method(Class cls, SEL origSelector, SEL newSelector);
__attribute__((visibility("hidden"))) void ps_replace_class_method(Class cls, SEL origSelector, SEL newSelector);

typedef struct {
    const char *origSel;
    const char *hookSel;
    BOOL isClassMethod;
} ps_swizzle_entry_t;

static inline BOOL ps_swizzle_class_entries(const char *clsName, const ps_swizzle_entry_t *entries, size_t count) {
    Class cls = objc_getClass(clsName);
    if (cls == Nil) {
        return NO;
    }
    for (size_t i = 0; i < count; i++) {
        SEL origSel = sel_registerName(entries[i].origSel);
        SEL hookSel = sel_registerName(entries[i].hookSel);
        if (entries[i].isClassMethod) {
            if (class_getClassMethod(cls, origSel) != NULL) {
                ps_swizzle_class_method(cls, origSel, hookSel);
            }
        } else {
            if (class_getInstanceMethod(cls, origSel) != NULL) {
                ps_swizzle_instance_method(cls, origSel, hookSel);
            }
        }
    }
    return YES;
}
__attribute__((visibility("hidden"))) void ps_install_nsobject_reflection_hooks(void);
__attribute__((visibility("hidden"))) IMP ps_lookup_orig_imp_and_push(os_unfair_lock *lock, CFMutableDictionaryRef dict, id self, BOOL *outPushed);
__attribute__((visibility("hidden"))) IMP ps_lookup_orig_imp_cached_and_push(os_unfair_lock *lock,
                                                                         CFMutableDictionaryRef dict,
                                                                         ps_imp_inline_cache_t *cache,
                                                                         id self,
                                                                         BOOL *outPushed);
__attribute__((visibility("hidden"))) void ps_pop_orig_imp_frame(BOOL pushed);
__attribute__((visibility("hidden"))) void ps_swizzle_class_sel_storing_imp(os_unfair_lock *lock, CFMutableDictionaryRef *dictPtr, Class cls, SEL origSel, SEL hookSel);
__attribute__((visibility("hidden"))) void ps_replace_class_sel_storing_imp_cached(os_unfair_lock *lock,
                                                                                     CFMutableDictionaryRef *dictPtr,
                                                                                     ps_imp_inline_cache_t *cache,
                                                                                     Class cls,
                                                                                     SEL origSel,
                                                                                     IMP hookIMP);
__attribute__((visibility("hidden"))) void ps_swizzle_class_sel_storing_imp_cached(os_unfair_lock *lock,
                                                                                  CFMutableDictionaryRef *dictPtr,
                                                                                  ps_imp_inline_cache_t *cache,
                                                                                  Class cls,
                                                                                  SEL origSel,
                                                                                  SEL hookSel);
__attribute__((visibility("hidden"))) BOOL ps_class_defines_instance_method(Class cls, SEL sel);

// PTFSVirtualizerObjC exports
__attribute__((visibility("hidden"))) NSString *ps_strip_iossupport_nsstring(NSString *p);
__attribute__((visibility("hidden"))) BOOL ps_is_virtual_ancestor_nsstring(NSString *path);
__attribute__((visibility("hidden"))) NSString *ps_normalize_virtual_ancestor_nsstring(NSString *path);
__attribute__((visibility("hidden"))) NSString *ps_resolve_virtual_nsstring_path(NSString *path);
__attribute__((visibility("hidden"))) NSURL *ps_rebuild_file_nsurl(NSURL *origURL, NSString *newPath);
__attribute__((visibility("hidden"))) NSURL *ps_resolve_virtual_nsurl(NSURL *url);
__attribute__((visibility("hidden"))) NSString *ps_virtualize_nsstring_path_for_app(NSString *path, BOOL usePrivatePrefix);
__attribute__((visibility("hidden"))) NSURL *ps_virtualize_nsurl_for_app(NSURL *url, BOOL usePrivatePrefix);
__attribute__((visibility("hidden"))) BOOL ps_is_effective_system_or_playtools_caller(const void *ret_addr);
__attribute__((visibility("hidden"))) BOOL ps_is_hidden_path(NSString *path, const void *caller);
__attribute__((visibility("hidden"))) BOOL ps_is_virtual_container_nsstring(NSString *path);
__attribute__((visibility("hidden"))) void ps_assign_virtualized_nserror(NSError * __autoreleasing *outError,
                                                                         NSError *rawError,
                                                                         BOOL usePrivatePrefix,
                                                                         BOOL forceVirtualize,
                                                                         const void *caller);
__attribute__((visibility("hidden"))) void ps_install_quicklook_hooks_if_loaded(void);

// PTWebKitVirtualizer & PTWebKitScripts exports
extern __attribute__((visibility("hidden"))) NSString * const kPSWKEnvScriptMarker;
extern __attribute__((visibility("hidden"))) NSString * const kPSWKVFileScriptMarker;
extern __attribute__((visibility("hidden"))) NSString * const kPSWKGeoScriptMarker;
__attribute__((visibility("hidden"))) void ps_install_webkit_hooks_if_loaded(void);
__attribute__((visibility("hidden"))) NSString *ps_build_wk_env_user_script_source_uncached(
    NSString *plat,
    NSString *uaToken,
    unsigned int cores,
    int ptWidth,
    int ptHeight,
    double dpr,
    BOOL compat13,
    int32_t maxAppleFam);
__attribute__((visibility("hidden"))) NSString *ps_build_wk_vfile_user_script_source(void);
__attribute__((visibility("hidden"))) NSString *ps_build_wk_geolocation_override_js(
    double lat,
    double lon,
    double alt,
    double acc,
    double vAcc,
    double speed,
    double course);

// PTLocationVirtualizer exports
__attribute__((visibility("hidden"))) void ps_install_corelocation_hooks_if_loaded(void);
__attribute__((visibility("hidden"))) BOOL pt_virtual_location_get_current(
    double *outLat,
    double *outLon,
    double *outAlt,
    double *outAcc,
    double *outSpeed,
    double *outCourse);
__attribute__((visibility("hidden"))) BOOL pt_virtual_location_get_current_with_vacc(
    double *outLat,
    double *outLon,
    double *outAlt,
    double *outHAcc,
    double *outVAcc,
    double *outSpeed,
    double *outCourse);
__attribute__((visibility("hidden"))) BOOL pt_virtual_location_get_anchor_generation(uint64_t *outGen);

// PTVirtualCameraFeed exports
__attribute__((visibility("hidden"))) BOOL pt_vcam_feed_is_enabled_for_position(NSInteger position);
__attribute__((visibility("hidden"))) id pt_vcam_create_virtual_device_input(id device);
__attribute__((visibility("hidden"))) void ps_install_vcam_feed_hooks_if_loaded(void);

// PTCoreMotionVirtualizer exports
__attribute__((visibility("hidden"))) void ps_install_coremotion_hooks_if_loaded(void);

static inline BOOL ps_is_iphone_device_model(void) {
    const char *m = pt_get_device_model_cstr();
    return (m != NULL && strncmp(m, "iPhone", 6) == 0);
}

// PTSystemSpooferObjC & PTMediaInputSpooferObjC exports
extern __attribute__((visibility("hidden"))) NSBundle * (*s_orig_bundleForClass)(id, SEL, Class);
extern __attribute__((visibility("hidden"))) NSUUID * (*s_orig_device_identifierForVendor)(id, SEL);
__attribute__((visibility("hidden"))) NSBundle *ps_hook_bundle_for_class(id self, SEL _cmd, Class aClass);
__attribute__((visibility("hidden"))) NSUUID *ps_hook_device_identifierForVendor(id self, SEL _cmd);
__attribute__((visibility("hidden"))) NSURL *ps_virtualize_bundle_url_for_caller(NSURL *url, const void *caller);
__attribute__((visibility("hidden"))) NSString *ps_app_settings_plist_path(void);

typedef struct {
    time_t lastCheck;
    time_t lastMtimeSec;
    long lastMtimeNsec;
    BOOL lastExists;
} ps_plist_mtime_state_t;

static inline BOOL ps_app_settings_plist_poll(os_unfair_lock *lock,
                                              ps_plist_mtime_state_t *state,
                                              const uint64_t *generationPtr,
                                              time_t now,
                                              struct stat *outSt,
                                              BOOL *outExists,
                                              NSDictionary * __autoreleasing *outDict) {
    NSString *plistPath = ps_app_settings_plist_path();
    if (plistPath.length == 0) {
        return NO;
    }
    struct stat st = {0};
    pt_enter_internal_scope();
    BOOL exists = (stat([plistPath fileSystemRepresentation], &st) == 0);
    pt_leave_internal_scope();

    os_unfair_lock_lock(lock);
    BOOL unchanged = (exists == state->lastExists &&
                      (!exists || (st.st_mtimespec.tv_sec == state->lastMtimeSec &&
                                   st.st_mtimespec.tv_nsec == state->lastMtimeNsec)));
    if (unchanged && *generationPtr > 0ULL) {
        state->lastCheck = now;
        os_unfair_lock_unlock(lock);
        return NO;
    }
    os_unfair_lock_unlock(lock);

    NSDictionary *dict = nil;
    if (exists) {
        pt_enter_internal_scope();
        dict = [NSDictionary dictionaryWithContentsOfFile:plistPath];
        pt_leave_internal_scope();
    }
    *outSt = st;
    *outExists = exists;
    *outDict = dict;
    return YES;
}

static inline void ps_app_settings_plist_commit_locked(ps_plist_mtime_state_t *state,
                                                       BOOL exists,
                                                       const struct stat *st,
                                                       time_t now) {
    state->lastExists = exists;
    state->lastMtimeSec = exists ? st->st_mtimespec.tv_sec : 0;
    state->lastMtimeNsec = exists ? st->st_mtimespec.tv_nsec : 0;
    state->lastCheck = now;
}
__attribute__((visibility("hidden"))) BOOL ps_get_cached_ios_sysver(NSOperatingSystemVersion *outVer, NSString * __autoreleasing *outVerString);
__attribute__((visibility("hidden"))) void ps_install_system_jailbreak_bypass_hooks(void);
__attribute__((visibility("hidden"))) void ps_install_notification_center_hooks(void);
__attribute__((visibility("hidden"))) void ps_install_bridged_scene_hooks(void);
__attribute__((visibility("hidden"))) void ps_load_environment_bypass_hooks(void);
__attribute__((visibility("hidden"))) void ps_enable_dynamic_feature_hooks(void);
__attribute__((visibility("hidden"))) void ps_install_dynamic_system_bundle_hooks(void);
__attribute__((visibility("hidden"))) void ps_install_uifont_hooks_if_loaded(void);
__attribute__((visibility("hidden"))) void ps_install_audio_session_port_hooks(void);
__attribute__((visibility("hidden"))) void ps_install_avfoundation_audio_unit_hooks_if_loaded(void);
__attribute__((visibility("hidden"))) void ps_install_corehaptics_hooks_if_loaded(void);
__attribute__((visibility("hidden"))) void ps_install_avcapture_hooks_if_loaded(void);
__attribute__((visibility("hidden"))) void ps_install_coretelephony_hooks_if_loaded(void);
__attribute__((visibility("hidden"))) void ps_install_app_attest_hooks_if_loaded(void);
__attribute__((visibility("hidden"))) void ps_install_local_auth_hooks_if_loaded(void);
__attribute__((visibility("hidden"))) void ps_install_game_controller_hooks_if_loaded(void);
__attribute__((visibility("hidden"))) void ps_install_jscontext_hooks_if_loaded(void);

// PTGraphicsVirtualizer exports
__attribute__((visibility("hidden"))) void pt_install_graphics_hooks_if_loaded(void);
__attribute__((visibility("hidden"))) void pt_install_frame_rate_hooks_if_loaded(void);

// PTNetworkVirtualizer exports
__attribute__((visibility("hidden"))) void ps_install_network_blocker_hooks(void);
__attribute__((visibility("hidden"))) void ps_install_webkit_network_hooks_if_loaded(void);
__attribute__((visibility("hidden"))) void ps_apply_proxy_to_wk_configuration(id cfg);
__attribute__((visibility("hidden"))) void ps_install_default_wk_trust_delegate(id webView);

// PTCustomInputViewHost exports
__attribute__((visibility("hidden"))) void ps_install_custom_input_view_host(void);

// PTFrameworkCompat exports
__attribute__((visibility("hidden"))) void ps_install_framework_compat_hooks_if_loaded(void);
__attribute__((visibility("hidden"))) void ps_notify_compat_image_loaded(void);
__attribute__((visibility("hidden"))) void pt_compat_mark_hooks_ready(void);

// PTCoreMotionVirtualizer exports
__attribute__((visibility("hidden"))) BOOL pt_cm_get_current_heading_and_mag(
    double *outMagHeadingDeg, double *outAccuracyDeg,
    double *outMagX, double *outMagY, double *outMagZ);

#endif /* PSInternal_h */
